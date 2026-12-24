-- The commands' manuals (hub.CommandManual, app.lua): their form, that
-- every example does something, and the detail pane that shows them.
--
-- Run with:  snowcone tests/hub/test-command-manuals.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local V = dofile(here .. '/viewlib.lua')(T, here)

local dir = require 'pl.dir'
local file = require 'pl.file'
local path = require 'pl.path'
local pretty = require 'pl.pretty'
local tablex = require 'pl.tablex'

local config_file <const> = os.tmpname()
local config_text <const> = [=[
[mention]
patterns = ['hub']

[[networks]]
id = 'libera'
quit_message = 'bye'

[networks.socket]
type = 'tcp'
host = 'irc.example.net'
port = 6697

[networks.identity]
nick = 'me'
]=]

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
    T.require 'hub.ui.control'.set_filter(T.require 'hub.ui.control'.current_view().id, 'snow')
    -- a configuration file, with a change staged: made to be edited, not
    -- the one running
    file.write(config_file, config_text)
    T.cleanup(function() os.remove(config_file) end)
    HUB.state.config.file = config_file
    T.require 'hub.runtime.config_edit'.discard()
    T.require 'hub.runtime.config_edit'.set('networks.libera.autoconnect', true)
    T.require 'hub.ui.control'.close_detail()
    c:take()
    return c
end

-- What a command may change without sending or showing anything: the
-- K-Line settings, the watches, the buffers, the filter, and the
-- configuration file and what is staged for it
local function settings()
    return pretty.write {
        T.require 'hub.features.oper'.get('test').settings,
        T.require 'hub.features.snotice.stores'.get('test').watches,
        tablex.keys(T.require 'hub.features.chat.store'.get('test').buffers),
        T.require 'hub.ui.control'.filter(T.require 'hub.ui.control'.current_view().id) or false,
        T.require 'hub.runtime.config_edit'.changes(),
        file.read(config_file),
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

T.case('manuals are well formed, and name commands that exist', function()
    boot()
    local manual_problem = T.require 'hub.lib.command_manual'
    local problems = {}
    for _, name in ipairs(manuals()) do
        local manual = HUB.current.commands[name].manual
        local function problem(what) table.insert(problems, '/' .. name .. ': ' .. what) end
        local why = manual_problem(manual)
        if why then problem(why) end
        for _, row in ipairs(manual.examples or {}) do
            if row[1]:match '^/([^ @]+)' ~= name then problem('an example of another command: ' .. row[1]) end
        end
        for _, other in ipairs(manual.see or {}) do
            if not HUB.current.commands[other] or other == name then problem('see also /' .. other) end
        end
    end
    T.eq(problems, {}, 'problems')
end)

T.case('a malformed manual is told by what is wrong with it', function()
    boot()
    local manual_problem = T.require 'hub.lib.command_manual'
    T.eq(manual_problem {}, nil, 'nothing is needed')
    T.eq(manual_problem {text = {'a'}, examples = {{'/x', 'y'}}, sections = {{title = 'T', {'a', 'b'}}}, see = {'x'}},
        nil, 'each field')
    for _, case in ipairs {
        {{txt = {'a'}}, 'no such field: txt'},
        {{text = 'a'}, 'text is a list, not a string'},
        {{text = {}}, 'text is empty'},
        {{text = {'a', 3}}, 'text 2 is not text'},
        {{text = {'a', more = 'b'}}, 'text is a list, with no more'},
        {{examples = {'/x'}}, "examples 1 is not {'term', 'what it means'}"},
        {{examples = {{'/x', 'y', 'z'}}}, "examples 1 is not {'term', 'what it means'}"},
        {{sections = {{{'a', 'b'}}}}, 'sections 1 has no title'},
        {{sections = {{title = 'T'}}}, 'sections 1 is empty'},
        {{sections = {{title = 'T', {'a'}}}}, "sections 1 1 is not {'term', 'what it means'}"},
        {{sections = {'T'}}, 'sections 1 is a list, not a string'},
        {{see = {'/x'}}, "see 1 is not a command's name, without its slash"},
    } do
        T.eq(manual_problem(case[1]), case[2], case[2])
    end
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

T.case("a plugin's command shows its manual, as it was when added", function()
    local directory = os.tmpname()
    os.remove(directory)
    assert(path.mkdir(directory))
    T.cleanup(function() dir.rmtree(directory) end)
    assert(file.write(path.join(directory, 'events.lua'), [[
        return function(api)
            local manual = {
                text = {'Events are those\27 announced.'},
                examples = {{'/events snowcone', 'those of one project'}},
                sections = {{title = 'Kinds', {'push', 'commits'}}},
                see = {'plugins', 'unloaded'},
            }
            api.command{name = 'events', spec = '$g', usage = 'repo', fn = function() end, manual = manual}
            manual.text[1] = nil
            manual.sections = 3
        end
    ]]))
    T.boot_registered {ui = true, config = {plugins = {directory = directory, modules = {'events'}}}}
    T.command 'help events'
    local text = V.detail_text()
    for _, want in ipairs {'/events repo', 'from plugin events', 'Events are those\u{241b} announced.',
        '/events snowcone', 'those of one project', 'Kinds', 'push', 'commits', 'See also', '/plugins', '/unloaded'} do
        T.ok(text:find(want, 1, true), want)
    end
    -- one of a plugin that isn't loaded, say
    T.require 'hub.ui.control'.follow_detail('command', nil, {name = 'unloaded'})
    T.ok(V.detail_text():find('no command unloaded', 1, true), 'a related command that is not there says so')
    T.eq(T.log_lines 'error', {}, 'no errors')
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

T.case('/help searches manuals, and shows the line that matched', function()
    boot()
    local control = T.require 'hub.ui.control'
    T.require 'hub.ui.cmdline'.execute 'help'
    local function search(pattern)
        control.set_filter('help', pattern)
        HUB.current.routes['ui.draw']()
        local pad
        for _, win in ipairs(V.fake_ncurses.windows) do
            if win.kind == 'newpad' and win.h > 1 then pad = win end
        end
        local rows = V.rows_of(pad)
        return (table.concat(rows, ' ', 0, #rows):gsub('%s+', ' '))
    end
    local text = search 'permanent, d-lines'
    T.ok(text:find('/stats letter', 1, true), 'found by a row of a section')
    T.ok(text:find('… d, D temporary, or permanent, D-Lines', 1, true), 'which shows: ' .. text)
    T.ok(search 'd, d temporary, or':find('/stats letter', 1, true), 'by the row as it shows')
    T.ok(search 'smallest channels':find('/list ', 1, true), 'by its text')
    T.ok(search 'names with linux':find('… /list *linux* >10 names with linux', 1, true), 'by an example')
    T.ok(search 'letters on solanum':find('… Letters on Solanum', 1, true), 'by the title of a section')
    text = search 'STATS a letter'
    T.ok(text:find('/stats letter', 1, true) and not text:find('…', 1, true), 'nothing more when the list shows it')
    T.ok(search 'nothing says this':find('No command matches', 1, true), 'none')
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
