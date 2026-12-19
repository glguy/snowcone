-- Draws the handbook's screenshots: each scene of docs/gen/scenes.lua,
-- played against snowcone with the tests' stand-ins for the terminal and
-- the network, and written as HTML to partials/generated/screens/NAME.adoc.
--
-- Run with:  snowcone docs/gen/screens.lua   (npm run gen, in docs/)
--
-- A picture is a block of rows of cells, each cell its character in its
-- colors, as the terminal would show them on direct color, and the cursor
-- where snowcone shows it. docs/ui/css/screen.css lays them out; it draws
-- the Powerline glyphs of the status bar itself, so the page needs no font
-- that has them. Times are shown in UTC, whatever the machine's zone (npm
-- run gen sets TZ).
--
-- A picture is the same on every run: the clock and the random numbers
-- start the same, and the servers answer every PING, so no connection
-- times out while a scene's clock runs.
--
-- The run fails on a scene that logs an error, leaves a network
-- unconnected, has no alt text, shares a name, or shows a character a
-- terminal draws wider or narrower than one cell; and on a scene no page
-- includes, or that one includes twice.

local here = arg[0]:match '^(.*)/[^/]*$' or '.'
local root = here .. '/../..'

local pl_dir = require 'pl.dir'
local file = require 'pl.file'
local path = require 'pl.path'

local module = path.abspath(here .. '/../modules/ROOT')
local pages = module .. '/pages'
local out = module .. '/partials/generated/screens'

local errors = {}
local function fail(fmt, ...) errors[#errors + 1] = string.format(fmt, ...) end

local fake_ncurses = dofile(root .. '/tests/hub/fake_ncurses.lua')
local FakeTransport = dofile(root .. '/tests/hub/fake_transport.lua')
local scenes = dofile(here .. '/scenes.lua')
local init = path.abspath(root .. '/hub/init.lua')

local DIRECT <const> = 1 << 24

-- What to undo once the scene in hand is drawn, or fails: its file
local cleanups = {}
local function undo()
    for i = #cleanups, 1, -1 do table.remove(cleanups, i)() end
end

---------------------------------------------------------------------------
-- Playing a scene

-- 2026-01-01 09:00:00 UTC, when every scene starts
local start <const> = 1767258000

-- The scenes' clock, stopped but for s.at, in place of snowcone's own:
-- its monotonic clock, which runtime/clock.lua takes as it loads, so it
-- is the scene's from boot on, and the time of day snowcone formats
local now = 0.0 + start
---@diagnostic disable-next-line: duplicate-set-field
snowcone.monotime = function() return now end
local real_time <const>, real_date <const> = os.time, os.date
---@diagnostic disable-next-line: duplicate-set-field
os.time = function(t) return t and real_time(t) or math.floor(now) end
---@diagnostic disable-next-line: duplicate-set-field
os.date = function(fmt, t) return real_date(fmt, t or math.floor(now)) end

-- Close what the scene before left, as the tests do between cases
local function shutdown()
    if HUB and HUB.current then
        HUB.current.gen.require 'hub.runtime.task'.cancel_all()
        HUB.current.gen.require 'hub.runtime.resources'.close_all()
    end
    HUB = nil
end

-- A server's side of a connection: whatever the client sent, answered
-- where registration or liveness needs it
local function serve(c)
    for _, line in ipairs(c:take()) do
        local req = line:match '^CAP REQ :?(.*)$'
        local ping = line:match '^PING :?(.*)$'
        if req then
            c:recv(':srv CAP me ACK :' .. req)
        elseif ping then
            c:recv(':srv PONG srv :' .. ping)
        end
    end
end

local function boot(scene)
    fake_ncurses.install(scene.cols, scene.rows, DIRECT)
    fake_ncurses.windows = {}
    fake_ncurses.screen = {}
    fake_ncurses.cursor, fake_ncurses.cursor_shown = nil, false
    local transport = FakeTransport.new()
    local opts = {init = init, ui = true, strict = true, transport = transport}
    if scene.file then
        -- read from a file where snowcone looks for one, in a home of the
        -- scene's own, so /config shows it as ~/.config/snowcone/hub.toml;
        -- the scene's networks are the file's
        if scene.spell then error(scene.name .. ': a scene with a file has no spell checking', 0) end
        local home = os.tmpname()
        os.remove(home)
        assert(pl_dir.makepath(home .. '/.config/snowcone'))
        assert(file.write(home .. '/.config/snowcone/hub.toml', scene.file))
        local getenv = os.getenv
        ---@diagnostic disable-next-line: duplicate-set-field
        os.getenv = function(name)
            if name == 'HOME' then return home end
            if name == 'XDG_CONFIG_HOME' then return nil end
            return getenv(name)
        end
        cleanups[#cleanups + 1] = function()
            os.getenv = getenv
            pl_dir.rmtree(home)
        end
    end
    local networks = {}
    for _, id in ipairs(scene.networks) do
        networks[#networks + 1] = {
            id = id,
            socket = {type = 'tcp', host = id .. '.example', port = 6697},
            identity = {nick = 'me'},
        }
    end
    local config = {networks = networks}
    if scene.spell then
        if not myhunspell then
            io.stderr:write(scene.name .. ': spell checking needs snowcone built with hunspell\n')
            os.exit(1)
        end
        -- a personal list that is never there, so none of ours is read
        local personal = os.tmpname()
        os.remove(personal)
        config.spell = {dictionary = path.abspath(here .. '/spell/en'), personal = personal}
    end
    if not scene.file then opts.config = config end
    shutdown()
    now = 0.0 + start
    math.randomseed(1)
    assert(loadfile(init))(opts)
    if not (HUB and HUB.current) then
        io.stderr:write(scene.name .. ': snowcone failed to load; see the error above\n')
        os.exit(1)
    end
    local ids = {}
    for i, net in ipairs(HUB.state.config.networks) do ids[i] = net.id end
    if table.concat(ids, ' ') ~= table.concat(scene.networks, ' ') then
        error(string.format('%s: the networks are %s, but the file has %s', scene.name,
            table.concat(scene.networks, ', '), table.concat(ids, ', ')), 0)
    end
    -- the connections, registered, in the order of the networks
    local conns = {}
    for i, id in ipairs(scene.networks) do
        local c = transport.conns[i]
        conns[id] = c
        c:con()
        c:recv ':srv CAP * LS :server-time message-tags'
        serve(c)
        c:recv ':srv 001 me :Welcome'
        c:recv(':srv 005 me CHANTYPES=# PREFIX=(ov)@+ NETWORK=' .. id .. ' :are supported')
        c:recv ':srv 376 me :End of MOTD'
        serve(c)
    end
    return conns
end

local function play(scene)
    local conns = boot(scene)
    local gen = HUB.current.gen

    -- the servers answer what each step sent
    local function served(...)
        for _, id in ipairs(scene.networks) do serve(conns[id]) end
        return ...
    end

    -- the clock moves on to t, ticking each whole second on the way, as
    -- the app does (app.lua), so rates and ages keep up
    local bus = gen.require 'hub.runtime.bus'
    local function advance(to)
        while math.floor(now) + 1 <= to do
            now = math.floor(now) + 1.0
            served(bus.emit('clock.tick', {now = now}))
        end
        now = math.max(now, to)
    end

    local t = start
    local s = {}
    function s.at(seconds)
        t = seconds and start + seconds or t + 17
        advance(t)
        local whole = math.floor(t)
        return string.format('%s.%03dZ ', os.date('!@time=%Y-%m-%dT%H:%M:%S', whole), math.floor((t - whole) * 1000))
    end
    function s.recv(net, line)
        local c = conns[net] or error('no network ' .. tostring(net) .. ' in the scene', 2)
        served(c:recv(line))
    end
    function s.key(k) served(HUB.current.routes['ui.entry']('on_key', k)) end
    function s.type(text)
        for _, c in utf8.codes(text) do s.key(utf8.char(c)) end
    end
    -- as typed: on the current network, from the buffer shown
    function s.command(text) served(gen.require 'hub.ui.cmdline'.execute(text)) end
    scene.play(s)
    HUB.current.routes['ui.draw']()

    local OrderedMap = gen.require 'hub.lib.OrderedMap'
    for entry in OrderedMap.reveach(HUB.state.log) do
        if entry.category == 'error' then fail('%s: %s', scene.name, entry.text) end
    end
    for _, id in ipairs(scene.networks) do
        local rec = HUB.state.nets[id]
        if not (rec and rec.phase == 'connected') then
            fail('%s: %s is %s, not connected', scene.name, id, rec and rec.phase or 'gone')
        end
    end
end

---------------------------------------------------------------------------
-- The picture

-- The terminal's colors: Catppuccin Frappé, as the modern theme is
local default_fore <const>, default_back <const> = 0xc6d0f5, 0x292c3c
local ansi <const> = {
    [0] = 0x51576d, 0xe78284, 0xa6d189, 0xe5c890, 0x8caaee, 0xf4b8e4, 0x81c8be, 0xb5bfe2,
          0x626880, 0xe78284, 0xa6d189, 0xe5c890, 0x8caaee, 0xf4b8e4, 0x81c8be, 0xa5adce,
}

local function rgb(color, default)
    if color < 0 then return default end
    if color < 16 then return ansi[color] end
    return color
end

-- fore over back, by weight w of fore
local function mix(fore, back, w)
    local mixed = 0
    for shift = 0, 16, 8 do
        local f, b = fore >> shift & 0xff, back >> shift & 0xff
        mixed = mixed | math.floor(f * w + b * (1 - w) + 0.5) << shift
    end
    return mixed
end

local function hex(n) return string.format('#%06x', n) end

local function html(text)
    return (text:gsub('[&<>]', {['&'] = '&amp;', ['<'] = '&lt;', ['>'] = '&gt;'}))
end

-- Characters a terminal draws in no cell or in two, which the fake
-- terminal, like snowcone, gives one: combining marks, joiners and
-- variation selectors; and wide CJK and emoji
local odd_widths <const> = {
    {0x0300, 0x036F}, {0x200B, 0x200F}, {0xFE00, 0xFE0F},
    {0x1100, 0x115F}, {0x2E80, 0xA4CF}, {0xAC00, 0xD7A3}, {0xF900, 0xFAFF},
    {0xFE30, 0xFE4F}, {0xFF00, 0xFF60}, {0xFFE0, 0xFFE6}, {0x1F300, 0x1FAFF}, {0x20000, 0x3FFFD},
}
local function odd_width(cp)
    for _, r in ipairs(odd_widths) do
        if cp >= r[1] and cp <= r[2] then return true end
    end
    return false
end

-- The Powerline glyphs screen.css draws, by code point
local drawn <const> = {
    [0xE0B0] = 'e0b0', [0xE0B1] = 'e0b1', [0xE0B4] = 'e0b4',
    [0xE0B5] = 'e0b5', [0xE0B6] = 'e0b6', [0xE0BC] = 'e0bc',
}

-- A cell's style attribute and classes; the cursor is a block, the cell
-- in reverse video
local function look(cell, cursor)
    local fore, back, attrs = -1, -1, 0
    if cell then fore, back, attrs = cell[2], cell[3], cell[4] end
    local has = fake_ncurses.has
    fore, back = rgb(fore, default_fore), rgb(back, default_back)
    if has(attrs, 'reverse') ~= cursor then fore, back = back, fore end
    if has(attrs, 'dim') then fore = mix(fore, back, 0.6) end
    local style = {}
    if fore ~= default_fore then style[#style + 1] = 'color:' .. hex(fore) end
    if back ~= default_back then style[#style + 1] = 'background:' .. hex(back) end
    local classes = {}
    for _, a in ipairs {'bold', 'italic', 'underline'} do
        if has(attrs, a) then classes[#classes + 1] = a end
    end
    return table.concat(style, ';'), classes, fore
end

local function span(style, classes, text)
    local attrs = ''
    if classes[1] then attrs = ' class="' .. table.concat(classes, ' ') .. '"' end
    if style ~= '' then attrs = attrs .. ' style="' .. style .. '"' end
    if attrs == '' then return text end
    return '<span' .. attrs .. '>' .. text .. '</span>'
end

-- A row of the screen: runs of ASCII text in one look, and each other
-- character, and the cursor at column cursor_x, in a cell of its own, one
-- column wide whatever the font has
local function draw_row(scene, row, cols, cursor_x)
    local parts = {}
    local run, run_key, run_style, run_classes = {}, nil, nil, nil
    local function flush()
        if run[1] then parts[#parts + 1] = span(run_style, run_classes, html(table.concat(run))) end
        run, run_key = {}, nil
    end
    for x = 0, cols - 1 do
        local cell = row[x]
        local c = cell and cell[1] or ' '
        local style, classes, fore = look(cell, x == cursor_x)
        local cp = utf8.codepoint(c)
        if odd_width(cp) then
            fail('%s: U+%04X takes no cell or two in a terminal, but one here', scene.name, cp)
        end
        if cp < 0x80 and x ~= cursor_x then
            local key = style .. '|' .. table.concat(classes, ' ')
            if key ~= run_key then
                flush()
                run_key, run_style, run_classes = key, style, classes
            end
            run[#run + 1] = c
        else
            flush()
            table.insert(classes, 1, 'c')
            if drawn[cp] then
                -- the shape takes the character's color, and the
                -- character none
                table.insert(classes, 2, 'pl ' .. drawn[cp])
                style = style:gsub('^color:#%x+;?', '')
                style = (style ~= '' and style .. ';' or '') .. '--fg:' .. hex(fore)
            end
            parts[#parts + 1] = span(style, classes, html(c))
        end
    end
    flush()
    return '<div class="row">' .. table.concat(parts) .. '</div>'
end

local function picture(scene)
    local rows = {}
    local cursor = fake_ncurses.cursor_shown and fake_ncurses.cursor
    for y = 0, scene.rows - 1 do
        local cursor_x = cursor and cursor[1] == y and cursor[2] or nil
        rows[#rows + 1] = draw_row(scene, fake_ncurses.screen[y] or {}, scene.cols, cursor_x)
    end
    return string.format(
        '<div class="screen-frame"><div class="screen" style="--cols:%d" role="img" aria-label="%s">%s</div></div>',
        scene.cols, html(scene.alt or ''), table.concat(rows))
end

---------------------------------------------------------------------------
-- Writing them

local included = {} -- scene -> page path, relative to pages/
for _, page in ipairs(pl_dir.getallfiles(pages, '*.adoc')) do
    local text = assert(file.read(page))
    local at = path.relpath(page, pages)
    for line in text:gmatch '[^\n]+' do
        local name = line:match '^include::partial%$generated/screens/([^%[]+)%.adoc%['
        if name then
            if included[name] then
                fail('the screen %s is included twice: %s and %s', name, included[name], at)
            end
            included[name] = at
        end
    end
end

pl_dir.makepath(out)
for _, old in ipairs(pl_dir.getfiles(out, '*.adoc')) do os.remove(old) end

-- An error in a scene ends the run: left to itself, it would leave the
-- run waiting on the timers the scene's snowcone started
local names = {}
local ok, err = xpcall(function()
    for _, scene in ipairs(scenes) do
        if names[scene.name] then fail('two scenes are named %s', scene.name) end
        names[scene.name] = true
        if not scene.alt then fail('%s: no alt text', scene.name) end
        play(scene)
        assert(file.write(out .. '/' .. scene.name .. '.adoc', table.concat({
            '// Generated by docs/gen/screens.lua from its scene in docs/gen/scenes.lua; do not edit.',
            '++++',
            picture(scene),
            '++++',
        }, '\n') .. '\n'))
        undo()
        if not included[scene.name] then fail('no page includes the screen %s', scene.name) end
    end
end, debug.traceback)
if not ok then
    undo()
    io.stderr:write(tostring(err), '\n')
    os.exit(1)
end

print(string.format('%d screens drawn', #scenes))
if #errors > 0 then
    io.stderr:write(table.concat(errors, '\n'), '\n')
    os.exit(1)
end
os.exit(0)
