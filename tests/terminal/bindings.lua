-- Calls every ncurses binding, with good arguments and bad, for
-- tests-terminal (sanitized builds catch what a wrong call does to memory),
-- and checks that tests/hub/fake_ncurses.lua has the real module's names.
-- Reports "fail <check>: <why>" on descriptor 3 for each check that fails,
-- then "done", and shuts down.

local here = arg[0]:match '^(.*)/[^/]*$' or '.'

local out = assert(io.open('/dev/fd/3', 'w'))
out:setvbuf 'line'

local current
local function fail(why)
    out:write('fail ', current, ': ', tostring(why):gsub('\n', ' '), '\n')
end

local function check(name, f)
    current = name
    local ok, err = pcall(f)
    if not ok then fail(err) end
end

local function raises(f, ...)
    local ok, err = pcall(f, ...)
    if ok then error('no error', 2) end
    return err
end

local function equal(a, b)
    if a ~= b then error(string.format('%s ~= %s', tostring(a), tostring(b)), 2) end
end

snowcone.start_ui()

check('the fake has the real names', function()
    local fake = dofile(here .. '/../hub/fake_ncurses.lua')
    local real = {functions = {}, constants = {}, methods = {}}
    for k, v in pairs(assert(ncurses)) do
        table.insert(type(v) == 'function' and real.functions or real.constants, k)
    end
    local win <close> = ncurses.newwin(1, 1, 0, 0)
    for k in pairs(getmetatable(win).__index) do table.insert(real.methods, k) end
    for _, kind in ipairs {'functions', 'constants', 'methods'} do
        table.sort(real[kind])
        local fakes = table.move(fake[kind], 1, #fake[kind], 1, {})
        table.sort(fakes)
        equal(table.concat(fakes, ' '), table.concat(real[kind], ' '))
    end
end)

check('the standard screen', function()
    ncurses.erase()
    ncurses.clear()
    ncurses.addstr('hello', ' ', 'world')
    equal(select(2, ncurses.getyx()), 11)
    local h, w = ncurses.getmaxyx()
    equal(h, tty_height)
    equal(w, tty_width)
    ncurses.move(1, 2)
    local y, x = ncurses.getyx()
    equal(y, 1)
    equal(x, 2)
    raises(ncurses.move, -1, 0)
    raises(ncurses.move, h, 0)
    ncurses.mvaddstr(2, 0, 'text')
    ncurses.mvaddstr(3, 0) -- moves only
    equal(ncurses.getyx(), 3)
    ncurses.noutrefresh()
    ncurses.doupdate()
    ncurses.refresh()
    ncurses.beep()
    ncurses.flash()
end)

check('mvaddstr outside the screen does nothing', function()
    ncurses.move(0, 0)
    ncurses.mvaddstr(-1, 0, 'x')
    ncurses.mvaddstr(0, tty_width, 'x')
    ncurses.mvaddstr(tty_height, 0, 'x')
    ncurses.mvaddstr(math.maxinteger, 0, 'x')
    ncurses.mvaddstr(1 << 32, 1 << 32, 'x') -- not 0, 0
    local y, x = ncurses.getyx()
    equal(y, 0)
    equal(x, 0)
    -- its arguments are checked all the same
    raises(ncurses.mvaddstr, -1, 0, {})
    raises(ncurses.mvaddstr, 0, 0, 'x', {})
    raises(function() ncurses.move(-1, 0) end)
end)

check('attributes and colors', function()
    ncurses.attron(ncurses.WA_BOLD)
    ncurses.attroff(ncurses.WA_BOLD)
    ncurses.attrset(ncurses.WA_REVERSE, 0)
    local attrs, pair = ncurses.attrget()
    equal(attrs & ncurses.WA_REVERSE, ncurses.WA_REVERSE)
    equal(pair, 0)
    equal(ncurses.COLORS, 256) -- TERM=xterm-256color
    local function pair_of(fore, back)
        ncurses.colorset(fore, back)
        return select(2, ncurses.attrget())
    end
    -- more combinations than pairs, with one kept in use throughout; in
    -- a scrambled order, as ncurses defines pairs in sorted order slowly
    -- on macOS, whose tsearch doesn't balance its tree
    local kept = pair_of(208, 17)
    local n = 257 * 257
    local recent = {}
    for i = 0, n - 1 do
        local k = i * 40503 % n -- a permutation, as 40503 is prime to 257
        local fore, back = k // 257 - 1, k % 257 - 1
        if (fore ~= 208 or back ~= 17) and (fore >= 0 or back >= 0) then
            local got = pair_of(fore, back)
            if got == 0 then
                error(string.format('no pair for %d,%d', fore, back))
            end
            if i >= n - 256 then table.insert(recent, {fore, back, got}) end
        end
        if i % 257 == 0 then equal(pair_of(208, 17), kept) end
    end
    local seen = {[kept] = true}
    for _, r in ipairs(recent) do
        local fore, back, got = table.unpack(r)
        if seen[got] then error('pair ' .. got .. ' twice') end
        seen[got] = true
        equal(pair_of(fore, back), got) -- still theirs
    end
    ncurses.colorset()
    raises(ncurses.colorset, 256)
    raises(ncurses.colorset, -2)
    raises(ncurses.colorset, 0, 256)
    raises(ncurses.colorset, math.mininteger)
    raises(ncurses.attrset, 0, 1 << 16) -- a color pair is a short
    ncurses.attrset(ncurses.WA_NORMAL, 0)

    -- WA_ITALIC is the top bit of attr_t: it round-trips, and values that
    -- don't fit attr_t raise rather than wrap
    ncurses.attrset(ncurses.WA_ITALIC | ncurses.WA_BOLD, 0)
    local italic = ncurses.attrget()
    equal(italic & (ncurses.WA_ITALIC | ncurses.WA_BOLD), ncurses.WA_ITALIC | ncurses.WA_BOLD)
    ncurses.attroff(ncurses.WA_ITALIC)
    equal(ncurses.attrget() & ncurses.WA_ITALIC, 0)
    ncurses.attron(ncurses.WA_ITALIC)
    equal(ncurses.attrget() & ncurses.WA_ITALIC, ncurses.WA_ITALIC)
    for _, f in ipairs {ncurses.attron, ncurses.attroff} do
        raises(f, -1)
        raises(f, 1 << 40)
    end
    raises(ncurses.attrset, -1, 0)
    raises(ncurses.attrset, 1 << 40, 0)
    ncurses.attrset(ncurses.WA_NORMAL, 0)
end)

check('cursor visibility', function()
    local before = ncurses.cursset(1)
    equal(ncurses.cursset(before), 1)
    raises(ncurses.cursset, 3)
    raises(ncurses.cursset, -1)
    raises(ncurses.cursset, (1 << 32) + 1) -- not 1
end)

check('windows', function()
    local win = ncurses.newwin(5, 10, 1, 1)
    win:waddstr('a long line that wraps and runs off the bottom of the window')
    win:waddstr('more', 'and more')
    win:wmove(4, 9)
    raises(win.wmove, win, 5, 0)
    raises(win.wmove, win, 0, -1)
    win:werase()
    win:wclear()
    win:wresize(3, 4)
    equal(select(1, ncurses.getmaxyx(win)), 3)
    ncurses.erase(win)
    ncurses.clear(win)
    ncurses.attron(ncurses.WA_BOLD, win)
    ncurses.colorset(1, -1, win)
    ncurses.noutrefresh(win)
    ncurses.refresh(win)
    ncurses.doupdate()
    win:delwin()
end)

check('pads', function()
    local pad = ncurses.newpad(100, 200)
    pad:waddstr(string.rep('x', 100 * 200 + 50))
    pad:pnoutrefresh(0, 0, 0, 0, 5, 5)
    pad:prefresh(90, 190, 0, 0, tty_height - 1, tty_width - 1)
    pad:pnoutrefresh(-1, -1, 0, 0, 5, 5) -- taken as 0, 0
    raises(pad.prefresh, pad, 0, 0, 0, 0, tty_height, tty_width + 1)
    raises(pad.prefresh, pad, 0, 0, 0, 0, 1 << 32, 1)
    pad:wresize(4096, 80)
    pad:delwin()
end)

check('bad sizes', function()
    raises(ncurses.newwin, -1, 10, 0, 0)
    raises(ncurses.newpad, 0, 0)
    raises(ncurses.newpad, -1, 10)
    raises(ncurses.newpad, (1 << 32) + 1, 10) -- not 1
    raises(ncurses.newwin, 1, 1, 1 << 32, 0) -- not 0
    local pad <close> = ncurses.newpad(1, 1)
    raises(pad.wresize, pad, 0, 0)
    raises(pad.wresize, pad, (1 << 32) + 1, 1)
    raises(pad.wmove, pad, 1 << 32, 0)
end)

check('a window after delwin', function()
    local win = ncurses.newwin(2, 2, 0, 0)
    win:delwin()
    win:delwin() -- again, harmlessly
    for _, call in ipairs {
        function() win:waddstr 'x' end,
        function() win:wmove(0, 0) end,
        function() win:werase() end,
        function() win:wclear() end,
        function() win:wresize(1, 1) end,
        function() win:pnoutrefresh(0, 0, 0, 0, 1, 1) end,
        function() win:prefresh(0, 0, 0, 0, 1, 1) end,
        function() ncurses.getyx(win) end,
        function() ncurses.getmaxyx(win) end,
        function() ncurses.erase(win) end,
        function() ncurses.refresh(win) end,
        function() ncurses.attron(0, win) end,
        function() ncurses.colorset(1, 1, win) end,
    } do
        local err = raises(call)
        if not tostring(err):find 'after delwin' then error(err) end
    end
end)

check('to-be-closed and collected windows', function()
    do
        local win <close> = ncurses.newwin(1, 1, 0, 0)
        win:waddstr 'x'
    end
    for _ = 1, 1000 do
        ncurses.newpad(10, 10)
    end
    collectgarbage()
    collectgarbage()
end)

check('wrong types', function()
    local win <close> = ncurses.newwin(1, 1, 0, 0)
    local methods = getmetatable(win).__index
    raises(ncurses.newwin, 'a', 1, 0, 0)
    raises(ncurses.newwin, 1.5, 1, 0, 0)
    raises(ncurses.getyx, 'stdscr')
    raises(ncurses.getyx, {})
    raises(ncurses.addstr, {})
    raises(ncurses.mvaddstr, 0, 0, {})
    raises(win.waddstr, win, {})
    raises(methods.waddstr, {}, 'x')
    raises(methods.waddstr, io.stdout, 'x')
    raises(methods.delwin, 'x')
    raises(ncurses.attron)
    raises(ncurses.cursset)
end)

check('width is what drawing takes', function()
    local pad <close> = ncurses.newpad(1, 200)
    local function same(text)
        pad:werase()
        pad:waddstr(text)
        local _, x = ncurses.getyx(pad)
        local cells, bytes = ncurses.width(text)
        if cells ~= x or bytes ~= #text then
            error(string.format('%q: width %d, %d bytes; drew %d', text, cells, bytes, x))
        end
    end
    -- a letter first, for a mark to combine with
    for c = 0xa0, 0x1ffff do
        if c < 0xd800 or 0xdfff < c then same('a' .. utf8.char(c)) end
    end
    for _, text in ipairs {
        '', 'plain', '日本語', 'e\u{301}te\u{301}', 'a\u{300}\u{301}\u{302}b', '漢\u{301}字',
        '❤\u{fe0f}', '❤\u{fe0e}', '👩\u{200d}💻', '👍\u{1f3fd}', '🇯🇵', '1\u{fe0f}\u{20e3}',
        -- not UTF-8; the last byte ends a character it leaves unfinished
        '\xff|', 'caf\xe9 au lait', '日\xe6\x97|', '\xc3\xc3\xa9|', '\x80\x80|', '\xf0\x9f\x98|',
    } do same(text) end

    local function start(text, max, cells, bytes)
        local c, b = ncurses.width(text, max)
        equal(c, cells)
        equal(b, bytes)
    end
    start('日本語', 6, 6, 9)
    start('日本語', 5, 4, 6)
    start('日本語', 1, 0, 0)
    start('ae\u{301}b', 2, 2, 4) -- the mark goes with its letter
    -- vowel signs beside their consonant have a column, as in terminals,
    -- and those above or below it none
    start('ক\u{9be}ক\u{9bf}ক\u{9c7}', nil, 6, 18)
    start('ক\u{9c1}ক\u{9cd}', nil, 2, 12)
    start('क\u{93e}', nil, 2, 6)
    start('க\u{bbe}', nil, 2, 6)
    start('abc', 0, 0, 0)
    start('abc', -1, 0, 0)
    raises(ncurses.width)
    raises(ncurses.width, {})
    raises(ncurses.width, 'a', 'b')
end)

check('strings with NUL', function()
    ncurses.addstr('a\0b')
    local win <close> = ncurses.newwin(1, 10, 0, 0)
    win:waddstr('a\0b')
end)

out:write 'done\n'
snowcone.shutdown()
