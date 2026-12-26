-- A small full-screen program for tests-terminal's screen tests. It draws
-- text, attributes, colors and wide characters, and its size on the last
-- row, and redraws on every resize. Keys:
--
--   s   stop input for 300 ms, as when a command has the terminal, and
--       try to set the window title meanwhile
--   e   stop input, turn echo off as a password prompt does, and fail
--   z   suspend, as hub's ^Z does
--   t   set the window title, with a control character to drop
--   p   show the top of a pad of more color pairs than a screen's worth
--   w   show 80 columns of a pad whose wide characters its edges cut
--   C-d shut down
--
-- Events on descriptor 3: ready, drawn <width> <height>, stopped, started,
-- titled, padded, cut, echo <on|off>

local out = assert(io.open('/dev/fd/3', 'w'))
out:setvbuf 'line'

local function emit(...)
    out:write(table.concat({...}, ' '), '\n')
end

local function draw()
    ncurses.erase()
    ncurses.mvaddstr(0, 0, 'hello')
    ncurses.attron(ncurses.WA_BOLD)
    ncurses.mvaddstr(1, 0, 'bold')
    ncurses.attroff(ncurses.WA_BOLD)
    ncurses.attron(ncurses.WA_REVERSE)
    ncurses.mvaddstr(1, 5, 'reverse')
    ncurses.attroff(ncurses.WA_REVERSE)
    ncurses.colorset(ncurses.COLOR_RED)
    ncurses.mvaddstr(1, 13, 'red')
    ncurses.colorset(208, 17)
    ncurses.mvaddstr(1, 17, 'orange')
    ncurses.colorset()
    ncurses.mvaddstr(2, 0, 'wide: é€😀漢字|')
    ncurses.mvaddstr(tty_height - 1, 0, string.format('bottom %dx%d', tty_width, tty_height))
    ncurses.refresh()
    emit('drawn', tty_width, tty_height)
end

local timer = snowcone.newtimer()

snowcone.setmodule(function(event, ...)
    if event == 'on_key' then
        local key = ...
        if key == 'C-d' then
            snowcone.shutdown()
        elseif key == 's' then
            snowcone.stop_input()
            snowcone.set_title 'while stopped'
            emit 'stopped'
            timer:start(300, function()
                snowcone.start_input()
                draw()
                emit 'started'
            end)
        elseif key == 'e' then
            snowcone.stop_input()
            os.execute 'stty -echo'
            timer:start(1, function()
                timer:start(100, function()
                    local stty = assert(io.popen 'stty -a')
                    emit('echo', stty:read 'a':find('-echo ', 1, true) and 'off' or 'on')
                    stty:close()
                    snowcone.start_input()
                    draw()
                end)
                error 'while stopped'
            end)
        elseif key == 'z' then
            snowcone.raise(snowcone.SIGTSTP)
        elseif key == 'p' then
            -- a pad of 30 rows by 200 columns, each cell its own pair: more
            -- than one frame of a 24-row screen is given (200 a row), shown
            -- from its top, which was drawn first
            local pad = ncurses.newpad(30, 200)
            for y = 0, 29 do
                for x = 0, 199 do
                    local k = y * 200 + x
                    ncurses.colorset(k % 256, k // 256, pad)
                    pad:waddstr('x')
                end
            end
            ncurses.erase()
            ncurses.refresh()
            pad:prefresh(0, 0, 0, 0, tty_height - 1, tty_width - 1)
            emit 'padded'
        elseif key == 'w' then
            local pad = ncurses.newpad(5, 200)
            for y, text in ipairs {
                'x' .. ('a'):rep(79) .. '漢字', -- cut on the right
                'x' .. ('b'):rep(78) .. '漢字', -- whole
                'x' .. ('漢'):rep(60), -- even, and whole
                '漢' .. ('漢'):rep(60), -- odd, and cut on both sides
            } do
                pad:wmove(y - 1, 0)
                pad:waddstr(text)
            end
            pad:wmove(4, 1)
            pad:waddstr 'next'
            ncurses.erase()
            ncurses.refresh()
            pad:prefresh(0, 1, 0, 0, 4, 79)
            local y, x = ncurses.getyx(pad)
            emit('cut', y, x)
        elseif key == 't' then
            snowcone.set_title 'screen\a test'
            emit 'titled'
        end
    elseif event == 'on_resize' then
        draw()
    end
end)

snowcone.start_ui()
-- every pair in use first, so the colors drawn come from recycled pairs;
-- in a scrambled order, as ncurses defines pairs in sorted order slowly on
-- macOS, whose tsearch doesn't balance its tree
for i = 0, 257 * 257 - 1 do
    local k = i * 40503 % (257 * 257) -- a permutation, as 40503 is prime to 257
    local fore, back = k // 257 - 1, k % 257 - 1
    if (fore ~= 1 or back ~= -1) and (fore ~= 208 or back ~= 17) then
        ncurses.colorset(fore, back)
    end
end
ncurses.colorset()
draw()
emit 'ready'
