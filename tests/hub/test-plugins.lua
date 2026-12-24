-- Plugins: the api, failures that stay contained, and reloads.
--
-- Run with:  snowcone tests/hub/test-plugins.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local FakeTransport = dofile(here .. '/fake_transport.lua')
local fake_ncurses = dofile(here .. '/fake_ncurses.lua')
fake_ncurses.install()
local path = require 'pl.path'
local file = require 'pl.file'
local tablex = require 'pl.tablex'

-- What the plugins below leave on HUB for these tests to read
---@class hub.Root
---@field test_seen string[]
---@field test_timer integer
---@field test_task integer
---@field test_fired boolean|string[]
---@field test_saved integer
---@field test_bad_saves boolean[]
---@field test_path string
---@field test_canceled integer
---@field test_cancel fun(id: integer)
---@field test_open fun(kind: string, net: string|nil, data: any)
---@field test_drawn string|nil
---@field test_keys string[]
---@field test_calls integer
---@field test_events string[]
---@field test_secrets table<string, string>
---@field test_api table
---@field test_settings table
---@field test_words string[]
---@field test_earlier string[]
---@field test_exists_calls fun(): integer
---@field test_ctx_net string
---@field test_refused table

-- A directory of plugin files for these tests
local dir = os.tmpname()
os.remove(dir)
path.mkdir(dir)

local sources = {
    good = [[
return function(api)
    api.state.loads = (api.state.loads or 0) + 1
    api.on('irc.message', function(ev)
        table.insert(HUB.test_seen, ev.msg.command)
    end)
    api.command{name = 'greet', spec = '$g', fn = function(ctx, who)
        api.send(ctx.net, 'PRIVMSG', who, 'hello from ' .. api.name)
    end, help = 'say hello'}
    api.command{name = 'netgreet', fn = function(ctx)
        api.net_task(ctx.net, 'greeter', function(t) t:send('PRIVMSG', 'x', 'hi from a net task') end)
    end, help = 'say hello on a network', net = true}
    api.command{name = 'ask', spec = '$g $g', fn = function() end, help = 'a usage that does not fit', usage = 'nick [reason]'}
    api.view('goodview', {render = function() end})
    HUB.test_timer = api.timer(60000, function() end)
    HUB.test_task = api.task('waiter', function(t) t:sleep(60000) end).id
    api.timer(10, function() HUB.test_fired = true end)
end
]],
    broken = [[error 'broken at load']],
    tabular = [[return {name = 'tabular'}]],
    clash = [[return function(api) api.command{name = 'quit', fn = function() end} end]],
    boom = [[
return function(api)
    api.on('irc.message', function() error 'handler fails' end)
end
]],
}
for name, src in pairs(sources) do
    assert(file.write(path.join(dir, name .. '.lua'), src))
end

local order = {'boom', 'good', 'broken', 'tabular', 'clash', 'missing'}

local function config()
    return {
        plugins = {directory = dir, modules = order},
        networks = {{id = 'test', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'me'}}},
    }
end

local function boot()
    HUB = nil
    local c = T.boot_registered {config = {plugins = config().plugins}}
    return c, T.require 'hub.features.plugins'
end

local function errors_by_name(plugins)
    local result = {}
    for _, entry in ipairs(plugins.loaded) do
        result[entry.name] = entry.error and tostring(entry.error):match '^[^\n]*' or false
    end
    return result
end

T.case('a plugin usage that does not fit its spec gives way to the spec', function()
    boot()
    local cmd = HUB.current.commands.ask
    T.eq(cmd.usage, 'nick [reason]', '/help shows it as given')
    local labels = {}
    for i, slot in ipairs(cmd.slots) do labels[i] = (slot[1].optional and '?' or '') .. slot[1].label end
    T.eq(labels, {'word', 'word'}, 'the placeholders from the spec')
    T.ok(table.concat(T.log_lines 'commands', '\n'):find('the usage of /ask does not fit its spec', 1, true),
        'and the plugin told')
end)

T.case('plugins load, and failures stay with their plugin', function()
    local _, plugins = boot()
    local errors = errors_by_name(plugins)
    T.eq(errors.good, false, 'good loaded')
    T.eq(errors.boom, false, 'boom loaded')
    T.ok(errors.broken:find('broken at load', 1, true), errors.broken)
    T.eq(errors.tabular, 'returned table, not a function', 'tabular refused')
    T.ok(errors.missing, 'missing file reported')
    T.ok(HUB.current.commands.greet, 'command registered')
    T.eq({HUB.current.commands.greet.usage, HUB.current.commands.greet.group}, {'word', 'plugin good'},
        'a usage from its spec, and its plugin as group')
    T.ok(HUB.current.views.goodview, 'view registered')
    local logged = table.concat(T.log_lines 'error', '\n')
    T.ok(logged:find('clash command quit', 1, true), 'clashing command reported')
    T.eq(HUB.current.commands.quit.owner, 'hub.commands.core', 'the built-in kept')
end)

T.case('handlers, commands, state and timers', function()
    local c = boot()
    HUB.test_seen = {}
    c:recv ':x!u@h PRIVMSG me :hi'
    T.eq(HUB.test_seen, {'PRIVMSG'}, 'good saw it although boom raised first')
    local errors = T.log_lines 'error'
    T.ok(errors[#errors]:find('handler fails', 1, true), 'boom logged')

    T.command 'greet friend'
    T.eq(c:take(), {'PRIVMSG friend :hello from good'}, 'command')
    T.command 'netgreet@test'
    T.eq(c:take(), {'PRIVMSG x :hi from a net task'}, 'a net command and a net task')

    T.sleep(50)
    T.ok(HUB.test_fired, 'timer fired')
    T.eq(HUB.state.features.plugins.good.loads, 1, 'state')
end)

T.case('a reload reloads plugins, keeps state and closes old timers and tasks', function()
    boot()
    local old_timer, old_task = HUB.test_timer, HUB.test_task
    local resources = T.require 'hub.runtime.resources'
    T.ok(resources.get(old_timer), 'timer held')
    T.ok(HUB.tasks[old_task], 'task running')

    T.ok(T.reload {config = config()}, 'reload')
    T.eq(HUB.state.features.plugins.good.loads, 2, 'loaded again with its state')
    T.eq(resources.get(old_timer), nil, "the old generation's timer is closed")
    T.ok(resources.get(HUB.test_timer), "the new generation's timer is held")
    T.eq(HUB.tasks[old_task], nil, "the old generation's task is canceled")
    T.ok(HUB.tasks[HUB.test_task], "the new generation's task runs")
end)

T.case('saved data and httpd replies reach their callers', function()
    assert(file.write(path.join(dir, 'saver.lua'), [[
return function(api)
    local saved = api.load() or {count = 0}
    saved.count = saved.count + 1
    api.save(saved)
    HUB.test_saved = saved.count
    HUB.test_bad_saves = {(pcall(api.save, 5)), (pcall(api.save, {x = 0/0})), (pcall(api.save, {f = print}))}
    HUB.test_path = api.path 'txt'
    api.httpd('::1', 0, function(method, target)
        if target == '/fail' then error 'handler fails' end
        return 200, method .. ' ' .. target, {['Content-Type'] = 'text/plain'}
    end)
end
]]))
    -- capture the callback hub gives the native httpd
    local real = snowcone.start_httpd
    local callback
    ---@diagnostic disable-next-line: duplicate-set-field
    snowcone.start_httpd = function(_, _, cb)
        callback = cb
        return {close = function() end}
    end
    local ok, err = pcall(function()
        local function start()
            HUB = nil
            T.boot {strict = false, config = {plugins = {directory = dir, modules = {'saver'}}, networks = {}}}
        end
        start()
        T.eq(HUB.test_saved, 1, 'nothing saved yet')
        T.eq(HUB.test_bad_saves, {false, false, false},
            'only tables of plain values save')
        T.eq(HUB.test_path, path.join(dir, 'saver.txt'), 'path')
        local dat = path.join(dir, 'saver.dat')
        T.eq(require 'lfs'.attributes(dat, 'permissions'), 'rw-------', 'only we can read it')
        assert(os.execute(string.format('chmod 644 %q', dat)))
        start()
        T.eq(HUB.test_saved, 2, 'loaded what the last start saved')
        T.eq(require 'lfs'.attributes(dat, 'permissions'), 'rw-------', 'a save makes a readable one private again')

        T.eq({callback('GET', '/x', '', {})}, {200, 'GET /x', {['Content-Type'] = 'text/plain'}}, 'reply')
        T.eq(select('#', callback('GET', '/fail', '', {})), 0, 'an error gives no reply')
        local logged = T.log_lines 'error'
        T.ok(logged[#logged]:find('saver httpd: ', 1, true), 'and is reported as the plugin\'s: ' .. logged[#logged])
    end)
    snowcone.start_httpd = real
    os.remove(path.join(dir, 'saver.dat'))
    os.remove(path.join(dir, 'saver.lua'))
    if not ok then error(err, 0) end
end)

T.case('a log subscriber that raises is reported once per line, not again and again', function()
    assert(file.write(path.join(dir, 'logboom.lua'), [[
return function(api)
    api.on('log', function() error 'log handler fails' end)
end
]]))
    local ok, err = pcall(function()
        HUB = nil
        T.boot {strict = false, config = {plugins = {directory = dir, modules = {'logboom'}}, networks = {}}}
        local before = #T.log_lines 'error'
        T.require 'hub.runtime.log'.add('test', 'one line')
        local errors = T.log_lines 'error'
        T.eq(#errors - before, 1, 'one error for one line')
        T.ok(errors[#errors]:find('log handler fails', 1, true), errors[#errors])
    end)
    os.remove(path.join(dir, 'logboom.lua'))
    if not ok then error(err, 0) end
end)

T.case('a plugin\'s view, timer and task errors carry its name, and a failed view is reported once', function()
    assert(file.write(path.join(dir, 'badview.lua'), [[
return function(api)
    api.view('broken', {render = function() error 'render fails' end})
    api.timer(0, function() error 'timer fails' end)
    api.task('t', function() error 'task fails' end)
end
]]))
    local ok, err = pcall(function()
        HUB = nil
        T.boot {strict = false, ui = true, config = {plugins = {directory = dir, modules = {'badview'}}, networks = {}}}
        T.require 'hub.ui.control'.set_view 'broken'
        for _ = 1, 3 do HUB.current.routes['ui.draw']() end
        T.sleep(10) -- the timer fires
        local logged = table.concat(T.log_lines 'error', '\n')
        local _, renders = logged:gsub('render fails', '')
        T.eq(renders, 1, 'the render failure once: ' .. logged)
        T.ok(logged:find('badview task t: ', 1, true), 'the task under the plugin')
        T.ok(logged:find('badview timer: ', 1, true), 'the timer too')
    end)
    os.remove(path.join(dir, 'badview.lua'))
    if not ok then error(err, 0) end
end)

T.case('a timer\'s callback goes when it fires or is canceled', function()
    assert(file.write(path.join(dir, 'timers.lua'), [[
return function(api)
    local fired = {}
    HUB.test_fired = fired
    api.timer(0, function() table.insert(fired, 'fires') end)
    HUB.test_canceled = api.timer(60000, function() table.insert(fired, 'canceled') end)
    api.cancel_timer(HUB.test_canceled)
    -- a timer that starts the next, as a repeating one does
    local function again(n)
        table.insert(fired, 'again ' .. n)
        if n < 2 then api.timer(0, function() again(n + 1) end) end
    end
    api.timer(0, function() again(1) end)
    HUB.test_cancel = api.cancel_timer
end
]]))
    local ok, err = pcall(function()
        T.boot {config = {plugins = {directory = dir, modules = {'timers'}}, networks = {}}}
        local resources = T.require 'hub.runtime.resources'
        T.eq(resources.get(HUB.test_canceled), nil, 'a canceled timer is closed')
        T.sleep(50)
        T.eq(HUB.test_fired, {'fires', 'again 1', 'again 2'}, 'each fired once, and none was canceled')

        -- callbacks 1 to 4 are the timers above: they are gone, so a late
        -- firing of any of them runs nothing
        for id = 1, 4 do HUB.current.routes['plugins.callback'](HUB.current.id, id) end
        T.eq(#HUB.test_fired, 3, 'no callback is left to run')
        HUB.test_cancel(HUB.test_canceled)
        T.eq(T.log_lines 'error', {}, 'canceling one that is done does nothing')
    end)
    os.remove(path.join(dir, 'timers.lua'))
    if not ok then error(err, 0) end
end)

T.case('api.load raises for a file that cannot be read', function()
    assert(file.write(path.join(dir, 'unread.lua'), 'return function(api) HUB.test_api = api end'))
    T.cleanup(function()
        os.remove(path.join(dir, 'unread.lua'))
        path.rmdir(path.join(dir, 'unread.dat'))
    end)
    T.boot {config = {plugins = {directory = dir, modules = {'unread'}}, networks = {}}}
    T.eq(HUB.test_api.load(), nil, 'nothing saved yet')
    -- a directory opens, and can't be read
    assert(path.mkdir(path.join(dir, 'unread.dat')))
    T.raises('unread.dat', HUB.test_api.load)
end)

T.case('what a plugin starts as the client shuts down does not delay the exit', function()
    assert(file.write(path.join(dir, 'late.lua'), [[
return function(api)
    api.on('net.closed', function()
        HUB.test_calls = HUB.test_calls + 1
        HUB.test_timer = api.timer(0, function() HUB.test_fired = true end)
        api.httpd('::1', 0, function() end)
        api.task('late', function(t)
            t:dnslookup 'localhost'
            HUB.test_fired = true
        end)
        api.cancel_timer(HUB.test_timer)
        api.timer(0, function() HUB.test_fired = true end)
    end)
end
]]))
    T.cleanup(function() os.remove(path.join(dir, 'late.lua')) end)
    local c = T.boot_registered {config = {plugins = {directory = dir, modules = {'late'}}}}
    HUB.test_calls = 0
    HUB.current.routes['app.quit']()
    c:finish()
    T.ok(HUB.shut_down, 'shut down')
    T.eq(HUB.test_calls, 1, 'the handler ran')
    T.eq(next(HUB.resources.items), nil, 'nothing held')
    T.eq(next(HUB.tasks), nil, 'no task waits')
    T.sleep(50)
    T.eq(HUB.test_fired, nil, 'nothing fired')
    T.eq(T.log_lines 'error', {}, 'without an error')
end)

T.case('a plugin view and kind take keys by binding, then keypress; a bad key map is not added', function()
    assert(file.write(path.join(dir, 'keyed.lua'), [[
return function(api)
    HUB.test_keys = {}
    local function note(what) return function(_, key) table.insert(HUB.test_keys, what .. ' ' .. key) end end
    api.view('keyed', {
        render = function() end,
        keys = {{key = 'x', help = 'x', run = note 'view'}},
        keypress = function(_, key)
            if key == 'y' then table.insert(HUB.test_keys, 'view keypress y') return true end
        end,
    })
    api.detail('keyed_kind', {
        render = function() end,
        keys = {{key = 'x', help = 'x', run = note 'kind'}},
    })
    api.view('badkeys', {render = function() end, keys = {{key = 'x', run = note 'bad'}}})
    api.detail('badkind', {render = function() end, keys = {{key = 'x', help = 'x', run = 1}}})
    api.command{name = 'openkind', fn = function() api.open_detail('keyed_kind', nil, {}) end}
end
]]))
    local ok, err = pcall(function()
        T.boot {strict = false, ui = true, config = {plugins = {directory = dir, modules = {'keyed'}}, networks = {}}}
        local control = T.require 'hub.ui.control'
        local function key(k) HUB.current.routes['ui.entry']('on_key', k) end
        local logged = table.concat(T.log_lines 'error', '\n')
        T.ok(logged:find('plugin keyed view badkeys: key binding 1 has no help', 1, true), logged)
        T.ok(logged:find('plugin keyed detail badkind: key binding 1: run is not a function', 1, true), logged)
        T.eq(HUB.current.views.badkeys, nil, 'the view is not added')
        T.eq(T.require 'hub.ui.details'.kinds.badkind, nil, 'nor the kind')

        control.set_view 'keyed'
        key 'x'
        key 'y'
        T.command 'openkind'
        key 'x'
        key 'y'
        T.eq(HUB.test_keys, {'view x', 'view keypress y', 'kind x', 'view keypress y'},
            'the kind before the view, which takes what the kind does not')
    end)
    os.remove(path.join(dir, 'keyed.lua'))
    if not ok then error(err, 0) end
end)

T.case("a key's failure is one line, not an error, as a click's or a global key's is", function()
    assert(file.write(path.join(dir, 'failkey.lua'), [[
return function(api)
    api.view('failkey', {
        render = function() end,
        keys = {{key = 'f', help = 'fails', run = function() api.fail('nothing to close') end}},
    })
end
]]))
    local ok, err = pcall(function()
        -- strict: an error raises, so a failure taken for one fails the case
        T.boot {ui = true, config = {plugins = {directory = dir, modules = {'failkey'}}, networks = {}}}
        local log = T.require 'hub.runtime.log'
        T.require 'hub.ui.control'.set_view 'failkey'
        HUB.current.routes['ui.entry']('on_key', 'f')
        local errors = T.log_lines 'error'
        T.eq(errors[#errors], 'nothing to close', 'the message alone')
        T.eq(log.errors().total, 0, 'not counted')

        -- a failure from code that runs by itself, as a handler sending
        -- after its connection dropped, is named for where it came from
        local fail = T.require 'hub.lib.fail'
        rawset(HUB.current.routes, 'test.fails', function(what) fail.raise(what) end)
        T.require 'hub.runtime.dispatch'.enter('test.fails', 'libera is not connected')
        errors = T.log_lines 'error'
        T.eq(errors[#errors], 'test.fails: libera is not connected', 'named for its route')
        T.eq(log.errors().total, 0, 'still none counted')
    end)
    os.remove(path.join(dir, 'failkey.lua'))
    if not ok then error(err, 0) end
end)

T.case('api.show_view shows a view, and refuses one that does not exist', function()
    assert(file.write(path.join(dir, 'shower.lua'), [[
return function(api)
    api.view('shown', {render = function() end})
    api.command{name = 'showit', spec = '$g', fn = function(_, id) api.show_view(id) end}
end
]]))
    local ok, err = pcall(function()
        T.boot {strict = false, ui = true, config = {plugins = {directory = dir, modules = {'shower'}}, networks = {}}}
        T.command 'showit shown'
        T.eq(HUB.state.ui.view, 'shown', "the plugin's view")
        T.command 'showit status'
        T.eq(HUB.state.ui.view, 'status', 'a built-in view')
        T.command 'showit nothing'
        T.eq(HUB.state.ui.view, 'status', 'an unknown view changes nothing')
        local logged = T.log_lines 'error'
        T.ok(logged[#logged]:find('no such view: nothing', 1, true), logged[#logged])

        -- without a UI there is nothing to show
        T.boot {config = {plugins = {directory = dir, modules = {'shower'}}, networks = {}}}
        T.command 'showit shown'
        T.eq(T.log_lines 'error', {}, 'headless, it does nothing')
    end)
    os.remove(path.join(dir, 'shower.lua'))
    if not ok then error(err, 0) end
end)

T.case('api.filter matches with the filter of the view or kind drawn, as it is typed', function()
    assert(file.write(path.join(dir, 'sieve.lua'), [[
return function(api)
    local function render(ctx)
        local match = api.filter(ctx)
        HUB.test_seen = {match and 'filter' or 'none'}
        for _, text in ipairs {'Apple', 'banana'} do
            if not match or match(text) then table.insert(HUB.test_seen, text) end
        end
    end
    api.view('sieve', {filter = true, render = render})
    api.view('plain', {render = function() end})
    api.detail('sieve', {filter = true, render = render})
    HUB.test_api = api
end
]]))
    local plugins = {directory = dir, modules = {'sieve'}}
    local ok, err = pcall(function()
        T.boot {strict = false, ui = true, config = {plugins = plugins, networks = {}}}
        local control = T.require 'hub.ui.control'
        local draw = HUB.current.routes['ui.draw']
        local function key(k) T.require 'hub.runtime.dispatch'.enter('ui.entry', 'on_key', k) end
        local function typed(text)
            for c in text:gmatch '.' do key(c) end
            draw()
        end
        control.set_view 'sieve'
        draw()
        T.eq(HUB.test_seen, {'none', 'Apple', 'banana'}, 'no filter')
        key 'C-s'
        typed 'app'
        T.eq(HUB.test_seen, {'filter', 'Apple'}, 'as typed, without regard to case')
        key 'enter'
        draw()
        T.eq(HUB.test_seen, {'filter', 'Apple'}, 'saved')

        -- the pane has its own; over a view without one, too
        control.set_view 'plain'
        key 'C-s'
        T.eq(HUB.state.ui.input.mode, nil, 'a view that declares none refuses')
        T.eq(T.log_lines()[#T.log_lines()], 'the plain view has no filter', 'and says so')
        HUB.test_api.open_detail('sieve', nil, {})
        draw()
        T.eq(HUB.test_seen, {'none', 'Apple', 'banana'}, "not the view's")
        T.command 'filter nan'
        draw()
        T.eq(HUB.test_seen, {'filter', 'banana'}, "the pane's")

        T.raises('takes a view', HUB.test_api.filter, 'sieve')

        T.boot {config = {plugins = plugins, networks = {}}}
        T.eq(HUB.test_api.filter {id = 'sieve'}, nil, 'none without a UI')
    end)
    os.remove(path.join(dir, 'sieve.lua'))
    if not ok then error(err, 0) end
end)

T.case('api.open_detail opens each documented kind, and a kind that cannot draw closes', function()
    assert(file.write(path.join(dir, 'opener.lua'), [[
return function(api) HUB.test_open = api.open_detail end
]]))
    local plugins = {directory = dir, modules = {'opener'}}
    local ok, err = pcall(function()
        T.boot {strict = false, ui = true, transport = FakeTransport.new(), config = {
            plugins = plugins,
            networks = {{id = 'test', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'me'}}},
        }}
        local open, control = HUB.test_open, T.require 'hub.ui.control'
        local draw = HUB.current.routes['ui.draw']

        for _, case in ipairs {
            {'value', nil, {code = 'seen', n = 2, {a = 1}, 'text'}},
            {'value', nil, {n = 0}},
            {'message', 'test', snowcone.parse_irc ':a!b@c PRIVMSG #x :hi'},
            {'channel', 'test', {name = '#x'}},
            {'error', nil, {where = 'somewhere', message = 'it failed'}},
            {'error', nil, {where = 'somewhere', message = 'it failed', traceback = 'stack traceback:\n\tframe'}},
        } do
            open(case[1], case[2], case[3])
            draw()
            T.eq(control.detail() and control.detail().kind, case[1], 'open and drawn: ' .. case[1])
            T.eq(T.log_lines 'error', {}, 'no errors from ' .. case[1])
        end

        control.close_detail()
        local refused, message = pcall(open, 'nonesuch', nil, {})
        T.eq({refused, message}, {false, 'no such detail kind: nonesuch'}, 'an unknown kind')
        T.eq(control.detail(), nil, 'and nothing opened')

        open('error', nil, 42)
        for _ = 1, 3 do draw() end
        local logged = T.log_lines 'error'
        T.eq(#logged, 1, 'data it cannot draw is reported once: ' .. table.concat(logged, ' | '))
        T.ok(logged[1]:find('detail error: ', 1, true), logged[1])
        T.eq(control.detail().kind, 'error', 'and the pane stays, saying so')

        -- without a UI there is nothing to show
        T.boot {config = {plugins = plugins, networks = {}}}
        HUB.test_open('nonesuch', nil, {})
        T.eq(T.log_lines 'error', {}, 'headless, it does nothing')
    end)
    os.remove(path.join(dir, 'opener.lua'))
    if not ok then error(err, 0) end
end)

T.case('api.detail adds a kind for a generation, and its failures are the plugin\'s', function()
    assert(file.write(path.join(dir, 'kinds.lua'), [[
return function(api)
    api.detail('card', {
        title = function(detail) return 'card ' .. detail.data.name end,
        modes = function() return {'mode'} end,
        render = function(ctx, win)
            if ctx.vs.data.bad then error 'card fails' end
            HUB.test_drawn = ctx.vs.data.name
            win:waddstr(ctx.vs.data.name .. '\n')
        end,
        keypress = function(ctx, key)
            if key == 'x' then ctx.vs.data.pressed = true return true end
        end,
    })
    api.detail('wider', {wide = true, render = function(_, win) win:waddstr(string.rep('x', 300)) end})
    api.detail('value', {render = function() end})
    api.detail('broken_title', {
        title = function() error 'title fails' end,
        render = function(_, win) win:waddstr 'content\n' end,
    })
    api.detail('broken_key', {
        render = function() end,
        keypress = function() error 'key fails' end,
    })
    api.detail('broken_click', {render = function(ctx, win)
        ctx.add_click(0, 0, 5, function() error 'click fails' end)
        win:waddstr 'content\n'
    end})
    HUB.test_open = api.open_detail
end
]]))
    local function with_modules(modules)
        return {plugins = {directory = dir, modules = modules}, networks = {}}
    end
    local ok, err = pcall(function()
        T.boot {strict = false, ui = true, config = with_modules {'kinds'}}
        local control = T.require 'hub.ui.control'
        local function draw() HUB.current.routes['ui.draw']() end
        local function plugin_log() return table.concat(T.log_lines 'error', '\n') end

        T.ok(plugin_log():find('plugin kinds detail value: ', 1, true), 'a name taken is reported: ' .. plugin_log())
        T.ok(T.require 'hub.ui.details'.kinds.value.wide, 'and the built-in stays')

        HUB.test_open('card', 'somenet', {name = 'first'})
        draw()
        T.eq(HUB.test_drawn, 'first', 'drawn')
        T.eq(control.detail().net, 'somenet', 'with its network')
        HUB.current.routes['ui.entry']('on_key', 'x')
        T.ok(control.detail().data.pressed, 'took a key')

        HUB.test_open('wider', nil, {})
        draw()
        T.eq(control.detail().kind, 'wider', 'a wide kind')

        -- a reload adds it again, without clashing with the last generation's
        HUB.test_open('card', nil, {name = 'kept'})
        local before = #T.log_lines 'error'
        T.ok(T.reload {config = with_modules {'kinds'}}, 'reload')
        draw()
        T.eq(control.detail().data.name, 'kept', 'an open pane stays open')
        local after = T.log_lines 'error'
        -- the same one clash, reported again by the new generation, and no other
        T.eq(#after, before + 1, 'only the deliberate clash: ' .. plugin_log())

        -- a failure disables the kind until a reload, once, by name
        HUB.test_drawn = nil
        HUB.test_open('card', nil, {name = 'x', bad = true})
        for _ = 1, 3 do draw() end
        local _, reports = plugin_log():gsub('plugin kinds detail card: [^\n]*card fails', '')
        T.eq(reports, 1, 'reported once, by name: ' .. plugin_log())
        T.eq(control.detail().kind, 'card', 'the pane stays, saying so')
        HUB.test_open('card', nil, {name = 'good'})
        draw()
        T.eq(HUB.test_drawn, nil, 'disabled, even with good data')
        T.ok(T.reload {config = with_modules {'kinds'}}, 'a reload')
        draw()
        T.eq(HUB.test_drawn, 'good', 'brings it back')

        HUB.test_open('broken_title', nil, {})
        for _ = 1, 3 do draw() end
        _, reports = plugin_log():gsub('plugin kinds detail broken_title: [^\n]*title fails', '')
        T.eq(reports, 1, 'a failed title disables it too: ' .. plugin_log())

        -- a key's failure is reported, and the kind stays
        HUB.test_open('broken_key', nil, {})
        HUB.current.routes['ui.entry']('on_key', 'x')
        T.ok(plugin_log():find('plugin kinds detail broken_key: ', 1, true), plugin_log())
        T.eq(T.require 'hub.ui.details'.kinds.broken_key.origin, 'plugin kinds detail broken_key', 'not disabled')

        -- so is a click's in the kind's content; the pane's own buttons,
        -- on the row under it, are not the kind's
        HUB.test_open('broken_click', nil, {})
        ---@diagnostic disable-next-line: duplicate-set-field
        T.require 'hub.ui.control'.close_detail = function() error 'close fails' end
        draw()
        HUB.current.routes['ui.entry']('on_mouse', 0, 2, false)
        T.ok(plugin_log():find 'plugin kinds detail broken_click: [^\n]*click fails', plugin_log())
        T.eq(T.require 'hub.ui.details'.kinds.broken_click.origin, 'plugin kinds detail broken_click', 'not disabled')
        for x = 0, 10 do
            T.require 'hub.runtime.dispatch'.enter('ui.entry', 'on_mouse', 1, x, false)
        end
        T.ok(plugin_log():find 'ui%.entry: [^\n]*close fails', plugin_log())
        T.eq(plugin_log():find 'broken_click: [^\n]*close fails', nil, 'not the kind\'s')

        -- a plugin no longer loaded takes its kind with it
        T.ok(T.reload {config = with_modules {}}, 'reload without it')
        draw()
        T.eq(control.detail(), nil, 'its pane closes')

        -- without a UI there is nothing to add to
        T.boot {config = with_modules {'kinds'}}
        T.eq(T.log_lines 'error', {}, 'headless, it does nothing')
    end)
    os.remove(path.join(dir, 'kinds.lua'))
    if not ok then error(err, 0) end
end)

local function break_help()
    HUB.current.views.help.render = function() error 'help fails' end
end

T.case('a view that fails to draw is disabled until a reload, built-in or not', function()
    assert(file.write(path.join(dir, 'badviews.lua'), [[
return function(api)
    for _, field in ipairs {'render', 'status', 'modes'} do
        local record = {render = function() end}
        record[field] = function() HUB.test_calls = HUB.test_calls + 1; error(field .. ' fails') end
        api.view('bad_' .. field, record)
    end
    api.view('badkey', {
        render = function() end,
        keypress = function() error 'key fails' end,
    })
    api.view('badclick', {
        render = function(ctx) ctx.add_click(0, 0, 5, function() error 'click fails' end) end,
        status = function(ctx, win) ctx.add_button(win, 'here', function() error 'status fails' end) end,
    })
end
]]))
    local cfg = {plugins = {directory = dir, modules = {'badviews'}}, networks = {}}
    local ok, err = pcall(function()
        T.boot {strict = false, ui = true, config = cfg}
        local control = T.require 'hub.ui.control'
        local function draw() HUB.current.routes['ui.draw']() end

        for _, field in ipairs {'render', 'status', 'modes'} do
            local id = 'bad_' .. field
            local before = #T.log_lines 'error'
            HUB.test_calls = 0
            control.set_view(id)
            for _ = 1, 3 do draw() end
            T.eq(HUB.test_calls, 1, id .. ' is not run again')
            local logged = T.log_lines 'error'
            T.eq(#logged, before + 1, id .. ' is reported once')
            T.ok(logged[#logged]:find('plugin badviews view ' .. id .. ': ', 1, true), logged[#logged])
            T.eq(HUB.state.ui.view, id, id .. ' stays selected, saying so')
        end

        -- a key's failure is reported, and the view stays
        control.set_view 'badkey'
        draw()
        local record = HUB.current.views.badkey
        HUB.current.routes['ui.entry']('on_key', 'x')
        local logged = T.log_lines 'error'
        T.ok(logged[#logged]:find('plugin badviews view badkey: ', 1, true), logged[#logged])
        T.eq(HUB.current.views.badkey, record, 'not disabled')

        -- and so is a click's, in the view or in its part of the status bar
        control.set_view 'badclick'
        draw()
        record = HUB.current.views.badclick
        HUB.current.routes['ui.entry']('on_mouse', 0, 2, false)
        logged = T.log_lines 'error'
        T.ok(logged[#logged]:find('plugin badviews view badclick: .*click fails'), logged[#logged])
        local before_status = #logged
        for x = 10, tty_width - 1 do
            HUB.current.routes['ui.entry']('on_mouse', tty_height - 1, x, false)
            logged = T.log_lines 'error'
            if #logged > before_status then break end
        end
        T.ok(logged[#logged]:find('plugin badviews view badclick: .*status fails'), logged[#logged])
        T.eq(HUB.current.views.badclick, record, 'not disabled')

        -- built-in views fail the same way
        local before = #T.log_lines 'error'
        break_help()
        control.set_view 'help'
        for _ = 1, 3 do draw() end
        logged = T.log_lines 'error'
        T.eq(#logged, before + 1, 'a built-in view is reported once')
        T.ok(logged[#logged]:find('view help: ', 1, true), logged[#logged])

        T.ok(T.reload {config = cfg}, 'reload')
        HUB.test_calls = 0
        control.set_view 'bad_render'
        draw()
        T.eq(HUB.test_calls, 1, 'a reload tries a disabled view again')
        control.set_view 'help'
        before = #T.log_lines 'error'
        draw()
        T.eq(#T.log_lines 'error', before, 'and a built-in one works again')

        -- strict mode still raises, so a test can't miss a view that fails
        T.boot {ui = true, config = {networks = {}}}
        break_help()
        T.require 'hub.ui.control'.set_view 'help'
        T.eq((pcall(HUB.current.routes['ui.draw'])), false, 'strict raises')
    end)
    os.remove(path.join(dir, 'badviews.lua'))
    if not ok then error(err, 0) end
end)

-- The rows of the document view as last drawn, trailing spaces dropped
local function page()
    HUB.current.routes['ui.draw']()
    local pad
    for i = #fake_ncurses.windows, 1, -1 do
        local win = fake_ncurses.windows[i]
        if win.kind == 'newpad' and win.w == tty_width then
            pad = win
            break
        end
    end
    local rows = {}
    for y = 0, pad.y do rows[y] = fake_ncurses.row(pad, y):match '^(.-)%s*$' end
    return rows
end

-- Click the first cell of a row holding text
local function click(rows, text)
    for y = 0, #rows do
        local at = rows[y]:find(text, 1, true)
        if at then
            HUB.current.routes['ui.entry']('on_mouse', y, utf8.len(rows[y]:sub(1, at - 1)), false)
            return
        end
    end
    error('no ' .. text .. ' on the page')
end

T.case('/plugins shows each plugin: its state, errors, file, config and what it added', function()
    local plugin_sources = {
        rich = [[
return function(api)
    api.view('richview', {render = function() end})
    api.command{name = 'richcmd', fn = function() end, help = 'a command'}
    api.detail('richkind', {render = function() end})
    api.on('test.fire', function() error 'handler fails' end)
    api.task('sleeper', function(t) t:sleep(60000) end)
    api.timer(60000, function() end)
    api.httpd('::1', 8080, function() end)
end
]],
        halfway = [[
return function(api)
    api.command{name = 'halfcmd', fn = function() end}
    error 'stops halfway'
end
]],
        nostart = [[error 'never starts']],
        tableerr = [[error {code = 1}]],
    }
    for name, src in pairs(plugin_sources) do
        assert(file.write(path.join(dir, name .. '.lua'), src))
    end
    local real = snowcone.start_httpd
    ---@diagnostic disable-next-line: duplicate-set-field
    snowcone.start_httpd = function() return {close = function() end} end
    local ok, err = pcall(function()
        T.boot {strict = false, ui = true, config = {plugins = {directory = dir, modules = {'rich', 'halfway', 'nostart', 'tableerr'},
            custom = {rich = {token = 'hunter2', port = 1}}}, networks = {}}}
        T.require 'hub.runtime.bus'.emit('test.fire', {})
        T.require 'hub.runtime.bus'.emit('test.fire', {})
        local control = T.require 'hub.ui.control'
        control.set_view 'plugins'
        local rows = page()
        local text = table.concat(rows, '\n', 0)

        T.ok(text:find('     state: running', 1, true), 'running')
        T.ok(text:find('    errors: 2  last plugin rich test.fire: ', 1, true), 'the errors since it started')
        T.ok(text:find('      file: ' .. path.join(dir, 'rich.lua'), 1, true), 'its file')
        T.ok(text:find('    config: port token', 1, true), 'the keys of its config')
        T.ok(not text:find('hunter2', 1, true), 'never their values')
        T.ok(text:find('     views: →richview', 1, true), 'its view')
        T.ok(text:find('  commands: /richcmd', 1, true), 'its command')
        T.ok(text:find('   details: richkind', 1, true), 'its detail kind')
        T.ok(text:find('    events: test.fire', 1, true), 'its events')
        T.ok(text:find('     tasks: sleeper', 1, true), 'its task')
        T.ok(text:find('    timers: 1', 1, true), 'its timer')
        T.ok(text:find('      http: ::1:8080', 1, true), 'its listener')

        -- a start that failed halfway keeps what it registered
        T.ok(text:find('state: failed  .-stops halfway'), 'failed')
        T.ok(text:find('  commands: /halfcmd', 1, true), 'what it registered first')
        T.ok(text:find('state: failed  .-never starts'), 'never started')
        T.ok(text:find('state: failed  table: '), 'an error that is not a string')

        -- the failure opens its traceback; a command its page
        click(rows, 'never starts')
        local detail = control.detail()
        T.eq({detail and detail.kind, detail and detail.data.where}, {'error', 'plugin nostart start'}, 'its error')
        control.close_detail()
        click(page(), '/richcmd')
        T.eq({control.detail().kind, control.detail().data.name}, {'command', 'richcmd'}, 'as /help richcmd')
        T.eq({HUB.state.ui.view, control.view_state('help').filter}, {'plugins'}, 'the view stays')
        control.close_detail()
        click(page(), '→richview')
        T.eq(HUB.state.ui.view, 'richview', 'a view is a jump')
    end)
    snowcone.start_httpd = real
    for name in pairs(plugin_sources) do os.remove(path.join(dir, name .. '.lua')) end
    if not ok then error(err, 0) end
end)

T.case("/plugins counts a plugin's errors since it was loaded: a reload that fixes it clears them", function()
    local file_path = path.join(dir, 'fixed.lua')
    assert(file.write(file_path, [[error 'broken for now']]))
    local ok, err = pcall(function()
        local cfg = {plugins = {directory = dir, modules = {'fixed'}}, networks = {}}
        T.boot {strict = false, ui = true, config = cfg}
        local control = T.require 'hub.ui.control'
        control.set_view 'plugins'
        local text = table.concat(page(), '\n', 0)
        T.ok(text:find('state: failed  plugin', 1, true) or text:find('broken for now', 1, true), 'failed')
        T.ok(not text:find('errors:', 1, true), 'the failure is its only error, shown once')

        assert(file.write(file_path, [[return function(api) api.command{name = 'fixedcmd', fn = function() end} end]]))
        T.ok(T.reload {config = cfg}, 'reloaded')
        control.set_view 'plugins'
        text = table.concat(page(), '\n', 0)
        T.ok(text:find('     state: running', 1, true), 'running')
        T.ok(not text:find('errors:', 1, true) and not text:find('broken for now', 1, true),
            "the last generation's error is gone")
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case("api.command's complete: Tab's candidates, those starting with what is typed; errors are the plugin's", function()
    local file_path = path.join(dir, 'completer.lua')
    assert(file.write(file_path, [[
return function(api)
    local function nothing() end
    api.command{name = 'pick', spec = '$g $g', fn = nothing, complete = function(_, before, _, words)
        HUB.test_words = words
        if before == '' then return {'beta', 'Alpha', 'alpine'} end
        if #words == 1 then return nil end
        return {}
    end, exists = function(_, i, word, earlier)
        HUB.test_earlier = earlier
        if i == 1 then return word == 'Alpha' or word == 'alpine' or word == 'beta' end
        return word ~= earlier[1]
    end}
    local calls = 0
    HUB.test_exists_calls = function() return calls end
    api.command{name = 'shaky', spec = '$g', fn = nothing, exists = function()
        calls = calls + 1
        error 'shaky'
    end}
    api.command{name = 'vague', spec = '$g', fn = nothing, exists = function() return 'yes' end}
    api.command{name = 'pickname', spec = '$g', fn = nothing, net = true, complete = function(ctx)
        HUB.test_ctx_net = ctx.net
        return {'Nick{}', 'other', 'nick[x'}, true
    end}
    api.command{name = 'bad', spec = '$g', fn = nothing, complete = function() return 3 end}
    api.command{name = 'mixed', spec = '$g', fn = nothing, complete = function() return {'a', 1} end}
    api.command{name = 'boom', spec = '$g', fn = nothing, complete = function() error 'boom' end}
    HUB.test_refused = {}
    for _, c in ipairs {
        {name = 'odd', spec = '$g', fn = nothing, complete = 'x'},
        {name = 'odder', spec = '$g', fn = nothing, exists = 'x'},
        {name = 'oddest', fn = nothing, compete = function() end},
        {spec = '$g', fn = nothing},
        {name = 'nofn'},
        {name = 'oddmanual', fn = nothing, manual = {text = 'x'}},
    } do
        local ok, err = pcall(api.command, c)
        table.insert(HUB.test_refused, ok and 'taken' or err)
    end
    HUB.test_refused.positional = select(2, pcall(api.command, 'old', '$g', nothing))
end
]]))
    local ok, err = pcall(function()
        T.boot_registered {
            features = {'chat'}, ui = true,
            config = {plugins = {directory = dir, modules = {'completer'}}},
        }
        T.eq(T.complete_args('pick ', ''), {'beta', 'Alpha', 'alpine'}, 'all, in the order given')
        T.eq(T.complete_args('pick ', 'al'), {'Alpha', 'alpine'}, 'those starting with it, in any case')
        T.eq(T.complete_args('pick x ', ''), nil, 'nil: the default')
        T.eq(T.complete_args('pick x y ', ''), {}, 'none')
        T.complete_args('pick  x   ', '')
        T.eq(HUB.test_words, {'x'}, 'the words before, as a list')

        -- the input line marks a word naming nothing red
        local cmdline = T.require 'hub.ui.cmdline'
        local function roles(text)
            local t = {}
            for _, span in ipairs(cmdline.decorate(text, -1).spans) do
                if span.role ~= 'sep' then table.insert(t, span.role) end
            end
            return t
        end
        T.eq(roles 'pick beta Alpha', {'good', 'plain', 'plain'}, 'both there')
        T.eq(roles 'pick gamma beta', {'good', 'bad', 'plain'}, 'the first not')
        T.eq(roles 'pick beta beta', {'good', 'plain', 'bad'}, 'the second not, by the first')
        T.eq(HUB.test_earlier, {'beta'}, 'exists has the words before')

        local t, names = T.complete_args('pickname ', 'NICK{', 'test')
        T.eq({t, names}, {{'Nick{}', 'nick[x'}, true}, "names, as the network folds them")
        T.eq(HUB.test_ctx_net, 'test', 'the context names the network')

        T.eq(HUB.test_refused, {
            'api.command: complete is a function, not a string',
            'api.command: exists is a function, not a string',
            'api.command: not an option: compete',
            'api.command: name and fn are required',
            'api.command: name and fn are required',
            'api.command: manual: text is a list, not a string',
            positional = 'api.command takes a table: api.command{name = ..., fn = ...}',
        }, 'options of the wrong type, unknown ones, and missing name or fn are refused, at the call')

        local before_shaky = #T.log_lines 'error'
        T.eq(roles 'shaky x', {'good', 'plain'}, 'an exists that fails: as if there')
        T.eq(roles 'shaky y', {'good', 'plain'}, 'still')
        T.eq({HUB.test_exists_calls(), #T.log_lines 'error' - before_shaky}, {1, 1}, 'reported once, then left off')
        T.eq(roles 'vague x', {'good', 'plain'}, 'a result that is no boolean: as if there')
        T.eq(#T.log_lines 'error' - before_shaky, 2, 'and an error')
        local errors_before = #T.log_lines 'error'
        for _, command in ipairs {'bad', 'mixed', 'boom'} do
            T.eq(T.complete_args(command .. ' ', ''), nil, command .. ': the default')
        end
        local errors = T.log_lines 'error'
        T.eq(#errors - errors_before, 3, 'each an error: ' .. table.concat(errors, ' | '))
        T.ok(table.concat(errors, '\n'):find('plugin completer command boom complete', 1, true), 'named for the command')
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case('commands reply by returning lines, and a failure is one line, not an error, from a task too', function()
    local file_path = path.join(dir, 'replies.lua')
    assert(file.write(file_path, [[
return function(api)
    local function find(name)
        if name ~= 'here' then api.fail('no such thing: ' .. name) end
        return name
    end
    api.command{name = 'rstr', spec = '$g', fn = function(_, name) return 'found ' .. find(name) end}
    api.command{name = 'rlist', fn = function() return {'one', 'two'} end}
    api.command{name = 'rnone', fn = function() end}
    api.command{name = 'rbad', fn = function() return 42 end}
    api.command{name = 'rerr', fn = function() error('a fault', 0) end}
    api.command{name = 'rtry', spec = '$g', fn = function(_, name)
        local ok, result = api.try(find, name)
        return tostring(ok) .. ' ' .. result
    end}
    api.command{name = 'rtrybug', fn = function()
        api.try(function() error 'a bug inside' end)
    end}
    api.command{name = 'ropt', spec = '$g? $i? $R', fn = function(_, ...)
        local n = select('#', ...)
        local word, number, rest = ...
        return string.format('%d: %s %s [%s]', n, tostring(word), tostring(number), rest)
    end}
    api.command{name = 'rtask', fn = function()
        api.task('quick', function() api.fail('at once') end)
        api.task('later', function(t) t:sleep(1) api.fail('after a wait') end)
    end}
    api.timer(1, function() api.fail('not in a command') end)
end
]]))
    local ok, err = pcall(function()
        T.boot {strict = false, config = {plugins = {directory = dir, modules = {'replies'}}, networks = {}}}
        local log = T.require 'hub.runtime.log'
        local function count(origin) return log.errors().by_origin[origin] or 0 end

        T.command 'rstr here'
        T.command 'rlist'
        T.command 'rnone'
        T.eq(T.log_lines 'replies', {'found here', 'one', 'two'}, 'replies logged under the plugin')

        for _, line in ipairs {'ropt', 'ropt a', 'ropt a 7 the rest'} do T.command(line) end
        local got = T.log_lines 'replies'
        T.eq({got[4], got[5], got[6]}, {'3: nil nil []', '3: a nil []', '3: a 7 [the rest]'},
            'optional words left out come as nil, and what follows still in its place')

        T.command 'rstr there'
        local errors = T.log_lines 'error'
        T.eq(errors[#errors], '/rstr: no such thing: there', 'a failure, from a helper, as one line')
        T.eq(count 'plugin replies command rstr', 0, 'not counted as an error')

        T.command 'rtry there'
        T.command 'rtry here'
        local replies = T.log_lines 'replies'
        T.eq({replies[#replies - 1], replies[#replies]}, {'false no such thing: there', 'true here'},
            'api.try returns a failure, or the results')

        T.command 'rerr'
        T.eq(count 'plugin replies command rerr', 1, 'an error at level 0 is a fault')
        T.command 'rbad'
        T.eq(count 'plugin replies command rbad', 1, 'so is a reply that is not text')
        errors = T.log_lines 'error'
        T.ok(errors[#errors]:find('not a number', 1, true), errors[#errors])
        T.command 'rtrybug'
        T.eq(count 'plugin replies command rtrybug', 1, 'api.try passes an error on')
        local traces = T.tracebacks()
        local _, n = traces[#traces]:gsub('stack traceback:', '')
        T.eq(n, 1, 'with its one traceback')

        T.command 'rtask'
        errors = T.log_lines 'error'
        T.eq(errors[#errors], 'plugin replies task quick: at once', "a task's failure, named for plugin and task")
        T.eq(count 'plugin replies task quick', 0, 'not counted as an error')

        T.sleep(20)
        errors = T.log_lines 'error'
        T.ok(tablex.find(errors, 'plugin replies task later: after a wait'), 'after a wait too')
        T.eq(count 'plugin replies task later', 0, 'nor is that one')
        T.eq(count 'plugin replies timer', 1, 'a failure outside a command or a task is an error')
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case('api.connect: a connection the plugin owns, closed by a reload without calling it', function()
    local file_path = path.join(dir, 'dialer.lua')
    assert(file.write(file_path, [[
return function(api)
    local events = {}
    HUB.test_events = events
    local conn
    api.command{name = 'dial', fn = function()
        conn = api.connect({type = 'tcp', host = 'server.test', port = 6697}, {{type = 'tls'}}, function(event, a)
            table.insert(events, event .. (type(a) == 'string' and ' ' .. a or ''))
            if event == 'CON' then
                conn:send('NICK', 'checker')
            elseif event == 'MSG' and a.command == 'PING' then
                conn:send('PONG', a[1])
            elseif event == 'MSG' and a.command == 'ERROR' then
                error 'handler fails'
            end
        end)
    end}
    api.command{name = 'say', fn = function()
        local ok, err = pcall(conn.send, conn, 'PRIVMSG', '#x', 'with spaces')
        table.insert(events, ok and 'sent' or 'refused ' .. err:match '[^:]*$')
    end}
    api.command{name = 'hang', fn = function() conn:close() conn:close() end}
end
]]))
    local ok, err = pcall(function()
        local fake = FakeTransport.new()
        local cfg = {plugins = {directory = dir, modules = {'dialer'}}, networks = {}}
        T.boot {strict = false, ui = true, transport = fake, config = cfg}
        local resources = T.require 'hub.runtime.resources'
        local log = T.require 'hub.runtime.log'
        local function connections()
            local n = 0
            for _, r in resources.each() do
                if r.owner == 'plugin:dialer' and r.kind == 'connection' then n = n + 1 end
            end
            return n
        end

        T.command 'dial'
        local c = fake.last()
        T.eq({c.socket, c.layers[1].type}, {{type = 'tcp', host = 'server.test', port = 6697}, 'tls'}, 'connected as asked')
        T.eq(connections(), 1, 'held as the plugin\'s')
        T.require 'hub.ui.control'.set_view 'plugins'
        HUB.current.routes['ui.draw']()
        local shown = false
        for _, win in ipairs(fake_ncurses.windows) do
            for y = 0, win.y or 0 do
                if fake_ncurses.row(win, y):find('connections', 1, true) then shown = true end
            end
        end
        T.ok(shown, '/plugins counts it')

        c:con()
        T.eq(c:take(), {'NICK checker'}, 'sends on CON')
        c:recv 'PING :abc def'
        T.eq(c:take(), {'PONG :abc def'}, 'built as api.send builds lines')
        T.command 'say'
        T.eq(c:take(), {'PRIVMSG #x :with spaces'}, 'a command sends on it')
        c:recv 'ERROR :closing'
        T.eq(log.errors().by_origin['plugin dialer connection'], 1, "the handler's error is the plugin's")

        c:finish 'reset by peer'
        T.eq(connections(), 0, 'an ended connection is let go')
        T.command 'say'
        T.eq(HUB.test_events[#HUB.test_events], 'refused the connection is closed', 'no sending after the end')
        T.eq(HUB.test_events[#HUB.test_events - 1], 'END reset by peer', 'the handler heard the end')

        T.command 'dial'
        c = fake.last()
        T.command 'hang'
        T.ok(c.closed, 'closed by the plugin, twice without harm')
        T.eq(connections(), 0, 'and let go')

        T.command 'dial' -- the third connection: callback id 3
        c = fake.last()
        T.ok(T.reload {config = cfg}, 'reloaded')
        T.ok(c.closed, 'a reload closes it')
        for _ = 1, 3 do T.command 'dial' end -- the new generation has an id 3 too
        local events = HUB.test_events
        c:finish(nil) -- the old connection's late end
        T.eq(events, {}, 'reaches no callback of the new generation')
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case("api.servers, api.secret and api.scrub: the servers file, a configured secret, safe text", function()
    local file_path = path.join(dir, 'reader.lua')
    local servers_path = path.join(dir, 'servers.toml')
    local secret_path = path.join(dir, 'secret.txt')
    assert(file.write(servers_path, [[
[regions]
EU = { hostname = 'irc.eu.example' }
[servers]
'a.example' = { alias = 'A', region = 'EU', ipv4 = '192.0.2.1' }
]]))
    assert(file.write(secret_path, 'from a file\n'))
    assert(file.write(file_path, [[
return function(api)
    HUB.test_events = {}
    HUB.test_secrets = {}
    local function note(text) table.insert(HUB.test_events, text) end
    api.command{name = 'servers', spec = '$g', fn = function(_, net)
        local servers = api.servers(net)
        if not servers then note 'none' return end
        note(servers.servers['a.example'].alias .. ' ' .. servers.regions.EU.hostname)
        servers.servers['a.example'].alias = 'changed'
    end}
    local settings = api.settings {
        text = {secret = true},
        file = {secret = true},
        missing = {secret = true},
        nested = {type = 'table', fields = {list = {type = 'table', elements = {secret = true}}}},
    }
    local values = {
        text = settings.text, file = settings.file, missing = settings.missing,
        first = settings.nested.list[1], second = settings.nested.list[2],
        loose = {command = 'false'},
    }
    api.command{name = 'secret', spec = '$g', fn = function(_, key)
        api.task('secret', function(t)
            local ok, value = api.try(api.secret, t, values[key])
            HUB.test_secrets[key] = ok and tostring(value) or 'failed ' .. value
        end)
    end}
    api.command{name = 'notsecret', fn = function()
        api.task('notsecret', function(t)
            for _, value in ipairs {3, {comand = 'echo'}} do
                local ok, err = pcall(api.try, api.secret, t, value)
                table.insert(HUB.test_secrets, ok and 'caught' or tostring(err))
            end
        end)
    end}
    api.command{name = 'scrub', fn = function() note(api.scrub 'a\rb\x1b[0m') end}
end
]]))
    local ok, err = pcall(function()
        local cfg = {
            plugins = {directory = dir, modules = {'reader'}, custom = {reader = {
                text = 'plain',
                file = {file = secret_path},
                nested = {list = {'first', {command = 'false'}}},
            }}},
            networks = {{id = 'test', servers_file = servers_path, autoconnect = false,
                         socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'me'}}},
        }
        T.boot {config = cfg}
        local events = HUB.test_events

        T.command 'servers test'
        T.command 'servers test'
        T.eq(events, {'A irc.eu.example', 'A irc.eu.example'}, 'the servers file, a copy each time')
        T.eq(T.require 'hub.net.manager'.servers('test').servers['a.example'].alias, 'A', 'the network keeps its own')
        T.command 'servers other'
        T.eq(events[3], 'none', 'nil for an unknown network')

        for _, key in ipairs {'text', 'file', 'missing', 'first', 'second', 'loose'} do
            T.command('secret ' .. key)
        end
        local got = HUB.test_secrets
        T.wait_until(function() return got.second ~= nil and got.loose ~= nil end, 'the command secrets', 5000)
        T.eq(got.text, 'plain', 'text is itself')
        T.eq(got.file, 'from a file', 'a file, without its final line break')
        T.eq(got.missing, 'nil', 'nil when not set')
        T.eq(got.first, 'first', 'a secret in a list')
        T.ok(got.second:find('^failed plugins%.custom%.reader%.nested%.list%.2: command failed %(1%)'), got.second)
        T.ok(got.loose:find('^failed command failed %(1%)'), 'a secret not from api.settings: unnamed, ' .. got.loose)

        T.command 'notsecret'
        T.eq(#got, 2, 'both tried')
        for i = 1, 2 do
            T.ok(got[i]:find('api.secret: not a secret: ', 1, true), 'not a secret is an error, not a failure: ' .. got[i])
        end

        T.command 'scrub'
        T.eq(events[4], 'a␍b␛[0m', 'controls made visible')
    end)
    os.remove(file_path)
    os.remove(servers_path)
    os.remove(secret_path)
    if not ok then error(err, 0) end
end)

T.case("api.net, api.fold, api.is_channel and api.split_target: a network's state, casemapping and channels", function()
    local file_path = path.join(dir, 'netinfo.lua')
    assert(file.write(file_path, [[
return function(api)
    HUB.test_api = api
end
]]))
    local ok, err = pcall(function()
        local c, _, fake = T.boot_registered {
            features = {'chat'},
            isupport = 'CHANTYPES=#+ CASEMAPPING=ascii STATUSMSG=@+ NETWORK=Example',
            config = {plugins = {directory = dir, modules = {'netinfo'}}},
        }
        local api = HUB.test_api
        local info = api.net 'test'
        T.eq({info.id, info.ircd, info.phase, info.registered, info.nick, info.oper, info.casemapping},
            {'test', 'solanum', 'connected', true, 'me', false, 'ascii'}, 'the registered state')
        T.eq(info.isupport.NETWORK, 'Example', 'ISUPPORT')
        T.eq(info.features, {chat = true}, 'the features enabled')
        T.eq(info.servers, nil, 'no servers file in the snapshot')
        T.eq(api.servers 'test'.servers, {}, 'no servers file: empty')
        info.isupport.NETWORK = 'changed'
        info.features.snotice = true
        T.eq(api.net 'test'.isupport.NETWORK, 'Example', 'a copy')
        T.eq(T.require 'hub.net.manager'.enabled('test', 'snotice'), false, 'a copy of the features too')
        T.eq(api.net 'other', nil, 'nil for an unknown network')

        c:recv ':srv 381 me :You are now an IRC operator'
        T.eq(api.net 'test'.oper, true, 'an operator')

        T.eq(api.fold('test', 'Nick{}'), 'NICK{}', 'ascii folds letters only')
        for name, want in pairs {
            ['#chan'] = true, ['+chan'] = true, ['+#chan'] = true,
            ['@#chan'] = false, ['nick'] = false, [''] = false, ['@'] = false,
        } do
            T.eq(api.is_channel('test', name), want, name)
        end
        for target, want in pairs {
            ['#chan'] = {nil, '#chan'}, ['@#chan'] = {'@', '#chan'}, ['@+chan'] = {'@', '+chan'},
            ['+#chan'] = {nil, '+#chan'}, ['@+#chan'] = {'@', '+#chan'}, ['@@#chan'] = {'@@', '#chan'},
            ['nick'] = {nil, 'nick'}, ['@nick'] = {nil, '@nick'}, [''] = {nil, ''}, ['@'] = {nil, '@'},
        } do
            T.eq({api.split_target('test', target)}, want, target)
        end
        T.ok(not pcall(api.fold, 'other', 'x'), 'an unknown network is an error')
        T.ok(not pcall(api.is_channel, 'other', '#x'), 'for is_channel too')
        T.ok(not pcall(api.split_target, 'other', '#x'), 'and split_target')

        c:finish 'reset by peer'
        info = api.net 'test'
        T.eq({info.registered, info.nick, info.oper, info.casemapping, next(info.isupport)},
            {false, nil, false, 'rfc1459', nil}, 'down: the defaults')
        T.eq(api.fold('test', 'Nick{}'), 'NICK[]', 'rfc1459 without a connection')
        T.eq({api.is_channel('test', '&chan'), api.is_channel('test', '+chan')}, {true, false}, 'the default CHANTYPES')
        T.eq({api.split_target('test', '+#chan')}, {'+', '#chan'}, 'and STATUSMSG')
        T.ok(fake, 'booted')
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case('api.settings: checked settings with defaults; what does not fit stops the plugin, as a failure', function()
    local files = {
        configured = [[
return function(api)
    HUB.test_settings = api.settings {
        network = {type = 'string', required = true, doc = 'The network'},
        port = {type = 'number', integer = true, minimum = 1, default = 8000},
        password = {secret = true, doc = 'A password'},
        auth = {type = 'table', fields = {user = {type = 'string', default = 'me'}}},
        modes = {type = 'table', elements = {type = 'string', values = {a = true, b = true}}},
    }
end
]],
        badschema = [[return function(api) api.settings {x = {type = 'strnig'}} end]],
        badkey = [[return function(api) api.settings {x = {type = 'string', requird = true}} end]],
        baddefault = [[return function(api) api.settings {x = {type = 'number', default = 'no'}} end]],
        twice = [[return function(api) api.settings {} api.settings {} end]],
    }
    for name, src in pairs(files) do
        assert(file.write(path.join(dir, name .. '.lua'), src))
    end
    local ok, err = pcall(function()
        local function boot_with(custom)
            T.boot {strict = false, config = {
                plugins = {directory = dir, modules = {'configured', 'badschema', 'badkey', 'baddefault', 'twice'},
                           custom = {configured = custom}},
                networks = {},
            }}
            local by_name = {}
            for _, entry in ipairs(T.require 'hub.features.plugins'.loaded) do by_name[entry.name] = entry end
            return by_name, T.require 'hub.runtime.log'.errors().by_origin
        end

        local custom = {network = 'x', password = {file = 'p'}}
        local entries, errors = boot_with(custom)
        T.eq(entries.configured.error, nil, 'it starts')
        T.eq(HUB.test_settings, {network = 'x', port = 8000, password = {file = 'p'}},
            'checked, with a default filled in, and no table made where there is none')
        T.eq(HUB.state.config.plugins.custom.configured.port, nil, 'the configuration is left as it was')

        boot_with {network = 'x', auth = {}, modes = {'a'}}
        T.eq(HUB.test_settings.auth, {user = 'me'}, 'defaults inside a table that is there')

        for _, case in ipairs {
            {{port = 1}, 'Missing field: plugins.custom.configured.network'},
            {{network = 'x', netwrok = 'y'}, 'Unexpected field plugins.custom.configured.netwrok'},
            {{network = 'x', port = 0}, 'Value in plugins.custom.configured.port is below the minimum 1: 0'},
            {{network = 'x', modes = {'c'}}, 'plugins.custom.configured.modes.1 must be one of a, b, not c'},
            {{network = 'x', password = {comand = 'pass'}}, 'All alternatives failed in plugins.custom.configured.password'},
        } do
            entries, errors = boot_with(case[1])
            local entry = entries.configured
            T.ok(entry.error and entry.error:find(case[2], 1, true), tostring(entry.error))
            T.eq(entry.failure, true, 'a failure: ' .. case[2])
            T.eq(errors['plugin configured start'], nil, 'not counted as an error')
            local lines = T.log_lines 'error'
            T.ok(tablex.find_if(lines, function(line)
                return line:find('plugin configured start: ' .. case[2], 1, true) ~= nil
            end), 'one line in the log')
        end

        T.ok(entries.badschema.error:find('api.settings.x: type is string, number, boolean or table, not strnig', 1, true),
            entries.badschema.error)
        T.ok(entries.badkey.error:find('api.settings.x: not a schema key: requird', 1, true), entries.badkey.error)
        T.ok(entries.baddefault.error:find('api.settings: a default does not fit', 1, true), entries.baddefault.error)
        T.ok(entries.twice.error:find('api.settings: called already', 1, true), entries.twice.error)
        for _, name in ipairs {'badschema', 'badkey', 'baddefault', 'twice'} do
            T.eq({entries[name].failure, errors['plugin ' .. name .. ' start']}, {nil, 1}, name .. ': an error of the plugin')
        end
    end)
    for name in pairs(files) do os.remove(path.join(dir, name .. '.lua')) end
    if not ok then error(err, 0) end
end)

T.case('api.matcher: parse text by a spec, as api.command does', function()
    local file_path = path.join(dir, 'matching.lua')
    assert(file.write(file_path, [[
return function(api)
    HUB.test_api = api
end
]]))
    local ok, err = pcall(function()
        T.boot {config = {plugins = {directory = dir, modules = {'matching'}}, networks = {}}}
        local api = HUB.test_api
        local pair = api.matcher '$g $i'
        T.eq(pair 'repo 3', {'repo', 3, n = 2}, 'a word and an integer, converted, and counted')
        T.eq(pair '  repo   3  ', {'repo', 3, n = 2}, 'spaces around them ignored')
        T.eq(pair 'repo x', nil, 'nil for a word that does not fit')
        T.eq(pair 'repo', nil, 'nil for one missing')
        T.eq(pair 'repo 3 more', nil, 'nil for one left over')

        local add = api.matcher 'add $g'
        T.eq(add 'add #chan', {'#chan', n = 1}, 'a literal is matched, not passed')
        T.eq(add 'del #chan', nil, 'nil for another literal')
        T.eq(api.matcher '$q $r' "'two words' the rest of it", {'two words', 'the rest of it', n = 2},
            'quoted, then the rest')
        T.eq(api.matcher '$R' '', {'', n = 1}, 'an empty rest of the line')
        T.eq(api.matcher '' '', {n = 0}, 'no arguments')
        T.eq(api.matcher '$g $i? $R' 'repo', {'repo', nil, '', n = 3}, 'an optional word left out: nil, counted')
        T.eq(api.matcher '' 'x', nil, 'none wanted')

        -- called and kept, as a plugin does: a tail call would leave no caller's line
        local bad, message = pcall(function() local match = api.matcher '$g $z' return match end)
        T.eq(bad, false, 'a spec that does not parse')
        T.ok(message:find('unknown spec type in $g $z: $z', 1, true), message)
        T.ok(message:find('^[^:]*test%-plugins%.lua:%d+: ') ~= nil, "raised at the caller's line: " .. message)
        T.ok(not pcall(api.matcher, '$r $g'), 'a rest of the line before the end')
        T.ok(not pcall(api.matcher, 3), 'a spec is a string')
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

-- A plugin supplying networks, for the api.add_network cases
local supplier_source = [[
return function(api)
    -- supplied again on every start, from what was supplied before
    api.state.nets = api.state.nets or {}
    for _, network in pairs(api.state.nets) do api.add_network(network) end
    HUB.test_events = HUB.test_events or {}
    api.on('net.configured', function(ev) table.insert(HUB.test_events, 'configured ' .. ev.net) end)
    local function entry(id, extra)
        local network = {id = id, socket = {type = 'tcp', host = id .. '.test', port = 6667}, identity = {nick = 'me'},
                         features = {snotice = false, oper = false, admin = false, topology = false, chat = false}}
        for k, v in pairs(extra or {}) do network[k] = v end
        return network
    end
    api.command{name = 'supply', spec = '$g', fn = function(_, id)
        local network = entry(id)
        api.add_network(network)
        api.state.nets[id] = network
    end}
    api.command{name = 'supplynick', spec = '$g $g', fn = function(_, id, nick)
        local network = entry(id, {identity = {nick = nick}})
        api.add_network(network)
        api.state.nets[id] = network
    end}
    api.command{name = 'supplywatch', spec = '$g $g', fn = function(_, id, pattern)
        api.add_network(entry(id, {autoconnect = false, watches = {{pattern = pattern}},
            features = {snotice = true, oper = false, admin = false, topology = false, chat = false}}))
    end}
    api.command{name = 'supplybad', fn = function() api.add_network {id = 'bad', socket = {type = 'tcp', host = 'h', port = 1}} end}
    api.command{name = 'supplyport', fn = function() api.add_network(entry('badport', {socket = {type = 'tcp', host = 'h', port = 0}})) end}
    api.command{name = 'supplyfrom', spec = '$g $g', fn = function(_, id, from)
        local network = api.network_entry(from)
        network.id, network.sasl, network.autoconnect = id, nil, false
        api.add_network(network)
    end}
    api.command{name = 'unsupply', spec = '$g', fn = function(_, id)
        api.remove_network(id)
        api.state.nets[id] = nil
    end}
    HUB.test_api = api
end
]]

T.case('api.add_network: a network a plugin supplies, kept connected across reloads while supplied', function()
    local file_path = path.join(dir, 'supplier.lua')
    assert(file.write(file_path, supplier_source))
    local ok, err = pcall(function()
        local fake = FakeTransport.new()
        local function cfg(modules, networks)
            return {plugins = {directory = dir, modules = modules}, networks = networks or {
                {id = 'conf', autoconnect = false, socket = {type = 'tcp', host = 'conf.test', port = 6667}, identity = {nick = 'me'}},
            }}
        end
        T.boot {strict = false, transport = fake, config = cfg {'supplier'}}
        local manager = T.require 'hub.net.manager'

        T.command 'supply d1'
        local c = fake.last()
        T.eq(c.socket, {type = 'tcp', host = 'd1.test', port = 6667}, 'connects as its entry says')
        T.register(c)
        local api = HUB.test_api
        local info = api.net 'd1'
        T.eq({info.registered, info.plugin}, {true, 'supplier'}, 'registered, and known as the plugin\'s')
        T.eq(api.net 'conf'.plugin, nil, 'a configured network is no plugin\'s')
        T.eq(manager.ids(), {'conf', 'd1'}, 'after the configured networks')
        T.eq(HUB.test_events, {'configured d1'}, 'net.configured for features')

        T.ok(T.reload {config = cfg {'supplier'}}, 'reloaded')
        T.eq({c.closed, c:take()}, {false, {}}, 'a reload keeps it: no QUIT, still open')
        T.eq(HUB.test_api.net 'd1'.registered, true, 'still registered')

        T.ok(T.reload {config = cfg({'supplier'}, {})}, 'reloaded without the configured network')
        T.eq(c.closed, false, "the configuration's changes leave it alone")
        T.eq(manager.ids(), {'d1'}, 'only the configured one went')

        T.command 'supplynick d1 other'
        T.eq(HUB.state.nets.d1.restart_pending, true, 'changing it marks a restart, as the configuration does')
        T.eq(c.closed, false, 'without dropping the connection')

        T.command 'supply conf2'
        local c2 = fake.last()
        T.eq(c2.socket.host, 'conf2.test', 'a second one')
        T.ok(T.reload {config = cfg({'supplier'}, {{id = 'conf2', socket = {type = 'tcp', host = 'other.test', port = 1},
            identity = {nick = 'me'}}})}, 'the configuration lists one of its ids')
        T.eq(HUB.test_api.net 'conf2'.plugin, nil, 'the configuration takes it')
        local plugins = T.require 'hub.features.plugins'
        T.eq(plugins.loaded[1].error, 'network conf2 is in the configuration', 'and the plugin supplying it again fails')
        T.eq(plugins.loaded[1].failure, true, 'as a failure')

        T.ok(T.reload {config = cfg({}, {})}, 'reloaded without the plugin')
        T.ok(table.concat(c:take(), ' '):find('QUIT', 1, true), 'its network quits')
        c:finish(nil)
        T.eq(HUB.state.nets.d1, nil, 'and goes once closed')
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case('api.add_network: entries checked as the configuration is; only its own removed', function()
    local file_path = path.join(dir, 'supplier.lua')
    assert(file.write(file_path, supplier_source))
    local ok, err = pcall(function()
        local fake = FakeTransport.new()
        HUB = nil
        T.boot {strict = false, transport = fake, config = {plugins = {directory = dir, modules = {'supplier'}},
            networks = {{id = 'conf', autoconnect = false, socket = {type = 'tcp', host = 'conf.test', port = 6667}, identity = {nick = 'me'}}}}}
        local log = T.require 'hub.runtime.log'

        T.command 'supplybad'
        local errors = T.log_lines 'error'
        T.eq(errors[#errors], '/supplybad: Missing field: networks.bad.identity', 'a failure, as loading would say it')
        T.command 'supplyport'
        errors = T.log_lines 'error'
        T.ok(errors[#errors]:find('Value in networks.badport.socket.port is below the minimum 1: 0', 1, true),
            errors[#errors])
        T.command 'supply conf'
        errors = T.log_lines 'error'
        T.eq(errors[#errors], '/supply: network conf is in the configuration', 'an id the configuration has')
        T.eq(log.errors().total, 0, 'all failures, none an error')

        T.command 'unsupply conf'
        T.eq(log.errors().by_origin['plugin supplier command unsupply'], 1, 'removing one not its own is an error')

        T.command 'supplywatch w1 first'
        local stores = T.require 'hub.features.snotice.stores'
        T.eq(stores.get('w1').watches[1].pattern, 'first', 'snotice sets up a network supplied after activation')
        T.command 'supplywatch w1 second'
        T.eq(#stores.get('w1').watches, 1, 'and again when it changes, replacing the configured watch')
        T.eq(stores.get('w1').watches[1].pattern, 'second', 'with the new one')

        T.command 'supply d2'
        local c = fake.last()
        T.register(c)
        T.command 'unsupply d2'
        T.ok(table.concat(c:take(), ' '):find('QUIT', 1, true), 'removed: it quits')
        c:finish(nil)
        T.eq(HUB.state.nets.d2, nil, 'and goes')
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case('api.network_entry: a copy of an entry, as api.add_network takes one', function()
    local file_path = path.join(dir, 'supplier.lua')
    assert(file.write(file_path, supplier_source))
    local ok, err = pcall(function()
        HUB = nil
        local servers = path.join(dir, 'entry-servers.toml')
        assert(file.write(servers, '[servers."a.test"]\nipv4 = "192.0.2.1"\n'))
        T.boot {strict = false, transport = FakeTransport.new(), config = {
            plugins = {directory = dir, modules = {'supplier'}},
            networks = {{id = 'conf', autoconnect = false, servers_file = servers,
                socket = {type = 'tcp', host = 'conf.test', port = 6697}, layers = {{type = 'tls', verify_host = 'irc.test'}},
                identity = {nick = 'me', user = 'u'},
                registration = {username = 'u', password = {command = 'echo', arguments = {'pw'}}},
                sasl = {automatic = {'PLAIN'}, credentials = {{mechanism = 'PLAIN', username = 'u', password = 'x'}}},
                oper = {credentials = {{mechanism = 'password', username = 'u', password = 'y'}}},
                features = {snotice = false, oper = false, admin = false, topology = false}}}}}
        local api = HUB.test_api
        local entry = api.network_entry 'conf'
        T.eq(entry.servers, nil, 'not the servers file read into it')
        T.eq({entry.features.chat, entry.features.snotice}, {true, false}, 'features as toggles, those off too')
        T.eq(entry.registration.password, {command = 'echo', arguments = {'pw'}}, 'secrets as configured')
        entry.identity.nick = 'changed'
        T.eq(HUB.state.nets.conf.cfg.identity.nick, 'me', 'a copy')
        T.eq(api.network_entry 'nope', nil, 'nil for a network that does not exist')

        T.command 'supplyfrom copy conf'
        T.eq(T.log_lines 'error', {}, 'taken as it is')
        local copy = HUB.state.nets.copy.cfg
        T.eq({copy.sasl, copy.socket, copy.oper, copy.layers, copy.features},
            {nil, {type = 'tcp', host = 'conf.test', port = 6697}, HUB.state.nets.conf.cfg.oper,
             HUB.state.nets.conf.cfg.layers, HUB.state.nets.conf.cfg.features},
            'the same, less what was changed')
        T.eq(api.servers 'copy'.servers, {['a.test'] = {ipv4 = '192.0.2.1'}}, 'its servers file read again')
        os.remove(servers)
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case('api.notify and api.dismiss: one notification a key until dismissed, kept while the plugin is', function()
    local file_path = path.join(dir, 'notifier.lua')
    assert(file.write(file_path, [[
return function(api)
    HUB.test_api = api
end
]]))
    local ok, err = pcall(function()
        local calls = {}
        local recorder = {
            notify = function(previous, n)
                table.insert(calls, {'notify', previous or false, n.id, n.title, n.text})
                return previous or n.id
            end,
            dismiss = function(handle) table.insert(calls, {'dismiss', handle}) end,
        }
        local overrides = {['hub.features.notify.bell'] = function() return recorder end}
        local function cfg(modules)
            return {plugins = {directory = dir, modules = modules}, notifications = {backend = 'bell'}, networks = {}}
        end
        T.boot {config = cfg {'notifier'}, overrides = overrides}
        local tty = T.require 'hub.runtime.tty'
        local api = HUB.test_api

        T.eq(api.notify('down', 'a.example is down'), false, 'focused: nothing')
        T.eq(calls, {}, 'the backend not asked')

        tty.set_focus(false)
        T.eq(api.notify('down', 'a.example is down'), true, 'unfocused: posted')
        T.eq(api.notify('down', 'still down'), true, 'and standing')
        api.notify('late', 'b.example is late')
        T.eq(calls, {
            {'notify', false, 'plugin:notifier.down', 'notifier', 'a.example is down'},
            {'notify', 'plugin:notifier.down', 'plugin:notifier.down', 'notifier', 'still down'},
            {'notify', false, 'plugin:notifier.late', 'notifier', 'b.example is late'},
        }, 'one a key, the backend knowing the first')
        tty.set_focus(true)
        T.eq(api.notify('down', 'x'), true, 'focused, one still stands')

        api.dismiss 'down'
        T.eq(calls[4], {'dismiss', 'plugin:notifier.down'}, 'dismissed by key')
        api.dismiss 'down'
        T.eq(#calls, 4, 'once')

        T.ok(not pcall(api.notify, 1, 'x'), 'a key is text')
        T.ok(not pcall(api.notify, 'k', nil), 'and so is the text')
        T.ok(not pcall(api.dismiss, 1), 'for dismiss too')

        T.ok(T.reload {config = cfg {'notifier'}, overrides = overrides}, 'reloaded')
        T.eq(#calls, 4, 'a reload keeps it')
        api = HUB.test_api
        tty.set_focus(false)
        api.notify('late', 'again')
        T.eq(calls[5], {'notify', 'plugin:notifier.late', 'plugin:notifier.late', 'notifier', 'again'},
            'the new generation sees it standing')
        api.notify('other', 'more')
        api.dismiss()
        local dismissed = {calls[7][2], calls[8][2]}
        table.sort(dismissed)
        T.eq({calls[7][1], calls[8][1], dismissed}, {'dismiss', 'dismiss', {'plugin:notifier.late', 'plugin:notifier.other'}},
            'all of them without a key')

        api.notify('gone', 'with the plugin')
        T.ok(T.reload {config = cfg {}, overrides = overrides}, 'reloaded without it')
        T.eq(calls[#calls], {'dismiss', 'plugin:notifier.gone'}, 'a plugin no longer loaded: dismissed')
    end)
    os.remove(file_path)
    if not ok then error(err, 0) end
end)

T.case('/plugins without plugins says where they load from', function()
    T.boot {ui = true, config = {plugins = {directory = dir}, networks = {}}}
    T.require 'hub.ui.control'.set_view 'plugins'
    local text = table.concat(page(), '\n', 0)
    T.ok(text:find('      none: list them in [plugins] modules', 1, true), 'how to list them')
    T.ok(text:find(' directory: ' .. dir, 1, true), 'and where from')
end)

-- a case of its own: T.run returns at the first sleep, before later cases
T.case('remove the plugin directory', function()
    for name in pairs(sources) do os.remove(path.join(dir, name .. '.lua')) end
    path.rmdir(dir)
    T.ok(not path.exists(dir), 'removed')
end)

T.run()
