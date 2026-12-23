-- The commands' manuals (hub.CommandManual, app.lua): their form, that
-- every example does something, and the detail pane that shows them.
--
-- Run with:  snowcone tests/hub/test-command-manuals.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local V = dofile(here .. '/viewlib.lua')(T, here)

local pretty = require 'pl.pretty'
local tablex = require 'pl.tablex'

-- A network as the examples suppose it: we are an operator there, and in
-- #snowcone, shown, with alice and bob; alice has a conversation open,
-- cliconn a filter, and the network a watch
local function boot()
    local c = V.boot()
    c:recv ':srv 005 me ELIST=CMNTU STATUSMSG=@+ PREFIX=(ov)@+ CHANMODES=beIq,k,flj,imnprst MODES=4 WHOX :are supported'
    c:recv ':me!u@h JOIN #snowcone'
    c:recv ':srv 353 me = #snowcone :@me @alice bob'
    c:recv ':srv 366 me #snowcone :End of /NAMES list.'
    T.command('talk alice', 'test')
    T.command('talk #snowcone', 'test')
    T.command("addwatch 'spam'", 'test')
    T.require 'hub.ui.control'.set_filter('cliconn', 'badbot')
    T.require 'hub.ui.control'.close_detail()
    c:take()
    return c
end

-- What a command may change without sending or showing anything: the
-- K-Line settings, the watches and the buffers
local function settings()
    return pretty.write {
        T.require 'hub.features.oper'.get('test').settings,
        T.require 'hub.features.snotice.stores'.get('test').watches,
        tablex.keys(T.require 'hub.features.chat.store'.get('test').buffers),
    }
end

-- The commands with a manual, by name
local function manuals()
    local names = {}
    for name, cmd in pairs(HUB.current.commands) do
        if cmd.manual then table.insert(names, name) end
    end
    table.sort(names)
    T.ok(names[1], 'some command has a manual')
    return names
end

local manual_fields <const> = {text = true, sections = true, examples = true, see = true}

T.case('manuals are well formed, and name commands that exist', function()
    boot()
    local problems = {}
    for _, name in ipairs(manuals()) do
        local manual = HUB.current.commands[name].manual
        local function problem(what) table.insert(problems, '/' .. name .. ': ' .. what) end
        local function check_rows(what, rows)
            if not rows[1] then problem(what .. ' is empty') end
            for _, row in ipairs(rows) do
                if #row ~= 2 or type(row[1]) ~= 'string' or type(row[2]) ~= 'string' then
                    problem(what .. ' has a row that is not two strings')
                end
            end
        end
        for field in pairs(manual) do
            if not manual_fields[field] then problem('no such field: ' .. tostring(field)) end
        end
        for _, section in ipairs(manual.sections or {}) do
            if type(section.title) ~= 'string' then problem 'a section has no title' end
            check_rows(tostring(section.title), section)
        end
        if manual.examples then check_rows('examples', manual.examples) end
        for _, row in ipairs(manual.examples or {}) do
            if row[1]:match '^/([^ @]+)' ~= name then problem('an example of another command: ' .. row[1]) end
        end
        for _, other in ipairs(manual.see or {}) do
            if not HUB.current.commands[other] or other == name then problem('see also /' .. other) end
        end
    end
    T.eq(problems, {}, 'problems')
end)

T.case('every example runs, and sends, shows or changes something', function()
    boot()
    local examples = {}
    for _, name in ipairs(manuals()) do
        for _, row in ipairs(HUB.current.commands[name].manual.examples or {}) do table.insert(examples, row[1]) end
    end

    local problems = {}
    for _, example in ipairs(examples) do
        -- each on a network of its own, so none waits for another
        local c = boot()
        local before = settings()
        T.require 'hub.ui.cmdline'.execute(example:sub(2))
        local why = T.log_lines 'error'[1]
        if not why and not c:take()[1] and not T.require 'hub.ui.control'.detail() and settings() == before then
            why = 'does nothing'
        end
        if why then table.insert(problems, example .. ': ' .. why) end
    end
    T.eq(problems, {}, 'problems')
end)

T.case('/help NAME shows a command in the detail pane', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    cmdline.execute 'help list'
    T.eq(control.detail().data, {name = 'list'}, 'opened')
    local text = V.detail_text()
    for _, want in ipairs {'/list [filter...]', '/list@network', 'LIST the channels', 'Filters', '>n, <n',
        'Examples', '/list >100', 'See also', '/chaninfo'} do
        T.ok(text:find(want, 1, true), want)
    end
    T.ok(text:find('Examples', 1, true) < text:find('Filters', 1, true), 'examples first')

    -- a related command follows, and ← comes back
    local rows = V.rows_of(V.detail_pad())
    for y = 0, #rows do
        local x = rows[y]:find('/chaninfo', 1, true)
        if x and rows[y]:find '^  /' then
            local detail = control.detail() --[[@as hub.Detail]]
            detail.scroll = math.max(0, y - 2)
            HUB.current.routes['ui.draw']()
            HUB.current.routes['ui.entry']('on_mouse', y - detail.scroll, x, false)
            break
        end
    end
    T.eq(control.detail().data, {name = 'chaninfo'}, 'followed')
    T.ok(V.detail_text():find('needs the chat feature', 1, true), 'one without a manual shows what it has')
    control.back_detail()
    T.eq(control.detail().data, {name = 'list'}, 'back')

    cmdline.execute 'help /msg'
    T.eq(control.detail().data, {name = 'msg'}, 'a slash is fine')
    T.eq(T.log_lines 'error', {}, 'no errors')
    cmdline.execute 'help nonesuch'
    T.eq(#T.log_lines 'error', 1, 'an unknown one is a failure')
    T.eq(control.detail().data, {name = 'msg'}, 'and changes nothing')

    T.eq(T.complete_args('help ', 'lis', 'test'), {'list'}, 'Tab completes the name')
end)

T.case('every command draws in the pane, at any width', function()
    boot()
    local control = T.require 'hub.ui.control'
    local width = tty_width
    T.cleanup(function() tty_width = width end)
    for _, cols in ipairs {150, 40} do
        tty_width = cols
        for name in pairs(HUB.current.commands) do
            control.open_detail('command', nil, {name = name})
            T.ok(V.detail_text():find('/' .. name, 1, true), name)
        end
    end
    control.open_detail('command', nil, {name = 'gone'})
    T.ok(V.detail_text():find('no command gone', 1, true), 'one a reload took away')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('a click on a command in /help opens it', function()
    boot()
    local control = T.require 'hub.ui.control'
    T.require 'hub.ui.cmdline'.execute 'help'
    T.eq(HUB.state.ui.view, 'help', 'alone it is the list')
    control.set_filter('help', '^topic ')
    HUB.current.routes['ui.draw']()
    for y = 0, tty_height - 1 do
        HUB.current.routes['ui.entry']('on_mouse', y, 3, false)
        if control.detail() then break end
    end
    T.eq(control.detail() and control.detail().data, {name = 'topic'}, 'opened')
end)

T.run()
