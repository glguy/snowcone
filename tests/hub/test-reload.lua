-- Reload behavior of hub's runtime.
--
-- Run with:  snowcone tests/hub/test-reload.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')

-- A module whose route records which version of it handled a call
local function marker(version)
    return string.format([[
local M = {}
M.version = %q
M.routes = {
    ['test.fire'] = function(...)
        table.insert(HUB.test_fired, {M.version, ...})
    end,
}
function M.init_state(S)
    S.test = S.test or {loads = 0}
    S.test.loads = S.test.loads + 1
end
return M
]], version)
end

local function with_marker(version)
    return {
        modules = {'hub.test.marker'},
        overrides = {['hub.test.marker'] = marker(version)},
    }
end

T.case('boot makes generation 1 with state', function()
    T.boot()
    T.eq(HUB.generation, 1, 'generation')
    T.eq(HUB.current.id, 1, 'current id')
    T.ok(HUB.state.log, 'log in state')
    T.eq(T.log_lines 'app', {'started'}, 'app log')
end)

T.case('reload keeps state and swaps code', function()
    T.boot(with_marker 'v1')
    HUB.test_fired = {}
    local state = HUB.state
    T.require 'hub.runtime.log'.add('test', 'before reload')

    T.ok(T.reload(with_marker 'v2'), 'reload succeeded')
    T.eq(HUB.generation, 2, 'generation')
    T.ok(HUB.state == state, 'state table is the same object')
    T.eq(HUB.state.test.loads, 2, 'init_state ran once per load')
    T.eq(T.log_lines 'test', {'before reload'}, 'log survives')

    HUB.current.routes['test.fire']()
    T.eq(HUB.test_fired, {{'v2'}}, 'new route runs')
end)

T.case('a reload that fails to load keeps the old generation', function()
    T.boot(with_marker 'v1')
    HUB.test_fired = {}
    local before = HUB.current

    local ok, err = T.reload {
        modules = {'hub.test.marker'},
        overrides = {['hub.test.marker'] = 'error "boom at load"'},
    }
    T.eq(ok, false, 'reload result')
    T.ok(err:find('boom at load', 1, true), 'error message')
    T.ok(HUB.current == before, 'old generation still current')
    T.eq(HUB.generation, 1, 'generation unchanged')

    local errors = T.log_lines 'error'
    T.ok(errors[#errors]:find('reload: ', 1, true), 'failure logged')

    HUB.current.routes['test.fire']()
    T.eq(HUB.test_fired, {{'v1'}}, 'old code still works')

    -- syntax errors too
    ok = T.reload {
        modules = {'hub.test.marker'},
        overrides = {['hub.test.marker'] = 'return {'},
    }
    T.eq(ok, false, 'syntax error reload result')
    T.ok(HUB.current == before, 'still the old generation')

    -- and the next good reload works
    T.ok(T.reload(with_marker 'v3'), 'good reload after failures')
    HUB.current.routes['test.fire']()
    T.eq(HUB.test_fired, {{'v1'}, {'v3'}}, 'new code after recovery')
end)

T.case('a module may not create globals', function()
    T.boot()
    local ok, err = T.reload {
        modules = {'hub.test.leak'},
        overrides = {['hub.test.leak'] = 'leaked = 1 return {}'},
    }
    T.eq(ok, false, 'reload result')
    T.ok(err:find('undeclared global: leaked', 1, true), 'error names the global')
    T.eq(rawget(_G, 'leaked'), nil, 'no global was made')
end)

-- Every case's state is checked as it shuts down (tests/hub/lib.lua);
-- this checks the check
T.case('state is plain data: no functions, coroutines or methods', function()
    T.boot()
    local S = HUB.state
    S.test_bad = {
        f = function() end,
        co = coroutine.create(function() end),
        [print] = 1,
        list = setmetatable({}, {__index = table}),
        weak = setmetatable({{1}}, {__mode = 'k'}),
    }
    local problems = T.state_problems()
    table.sort(problems)
    T.eq(problems, {
        'state.test_bad.co: a thread',
        'state.test_bad.f: a function',
        'state.test_bad.list: a metatable with __index',
        'state.test_bad[function] (key): a function',
    }, 'each named by its path; a weak table is data')
    S.test_bad = nil
    T.eq(T.state_problems(), {}, 'a booted client has none')
end)

T.case('a configuration error fails the reload without a traceback', function()
    T.boot()
    local ok, err = T.reload {config = {networks = {{id = 'x'}}}}
    T.eq(ok, false, 'reload result')
    T.ok(err:find('networks', 1, true), 'error names the setting')
    T.ok(not err:find('traceback', 1, true), 'no traceback in the error')
    T.eq(T.tracebacks(), {}, 'no traceback logged')
end)

T.case('conflicting routes fail the load', function()
    T.boot()
    local ok, err = T.reload {
        modules = {'hub.test.dup'},
        overrides = {['hub.test.dup'] = "return {routes = {['app.tick'] = function() end}}"},
    }
    T.eq(ok, false, 'reload result')
    T.ok(err:find('route app.tick is already defined', 1, true), err)
end)

T.case('a load that fails wiring leaves state alone', function()
    T.boot()
    local ok = T.reload {
        modules = {'hub.test.dup'},
        overrides = {['hub.test.dup'] = [[
return {
    routes = {['app.tick'] = function() end},
    init_state = function(S) S.test_touched = true end,
}
]]},
    }
    T.eq(ok, false, 'reload result')
    T.eq(HUB.state.test_touched, nil, 'its init_state never ran')
end)

T.case('a task canceled by a task it woke ends at its next wait', function()
    T.boot()
    local task = T.require 'hub.runtime.task'
    local bus = T.require 'hub.runtime.bus'
    local a_id
    local reached = {}
    task.spawn('b', {}, function(t)
        t:wait_event 'test.go'
        task.cancel(a_id)
    end)
    local a = task.spawn('a', {}, function(t)
        t:sleep(0)
        bus.emit('test.go', {})      -- wakes b, which cancels a
        table.insert(reached, 'after emit')
        t:execute('true')            -- would stop keyboard input for good
        table.insert(reached, 'after execute')
    end)
    a_id = a.id
    HUB.current.routes['task.wake'](a.id, a.seq)
    T.eq(reached, {'after emit'}, 'its step finished, its next wait ended it')
    T.eq(HUB.tasks[a.id], nil, 'gone')
    T.eq(HUB.tty_holder, nil, 'the terminal never taken')
    T.eq(T.tracebacks(), {}, 'quietly')
end)

T.case('a wait_event predicate that raises fails only its task', function()
    T.boot {strict = false}
    local task = T.require 'hub.runtime.task'
    local bus = T.require 'hub.runtime.bus'
    local woken = {}
    local bad = task.spawn('bad', {}, function(t)
        t:wait_event('test.go', function() error 'predicate fails' end)
    end)
    task.spawn('good', {}, function(t)
        t:wait_event 'test.go'
        table.insert(woken, 'good')
    end)
    bus.emit('test.go', {})
    T.eq(woken, {'good'}, 'later waiters woken')
    T.eq(HUB.tasks[bad.id], nil, 'the failing task canceled')
    local errors = T.log_lines 'error'
    T.ok(errors[#errors]:find('task bad: ', 1, true), errors[#errors])
end)

T.case('a timer started before reload fires into new code', function()
    T.boot(with_marker 'v1')
    HUB.test_fired = {}
    local timer = T.require 'hub.runtime.timer'
    timer.start('test', 20, 'test.fire', 'bound', 7)

    T.ok(T.reload(with_marker 'v2'), 'reload')
    T.wait_until(function() return HUB.test_fired[1] end, 'the timer fires')
    T.eq(HUB.test_fired, {{'v2', 'bound', 7}}, 'fired once into v2 with bound args')

    local resources = T.require 'hub.runtime.resources'
    for _, entry in resources.each() do
        T.ok(entry.kind ~= 'timer', 'fired timer released')
    end
end)

T.case('a canceled timer does not fire', function()
    T.boot(with_marker 'v1')
    HUB.test_fired = {}
    local timer = T.require 'hub.runtime.timer'
    local id = timer.start('test', 10, 'test.fire')
    timer.cancel(id)
    T.sleep(30)
    T.eq(HUB.test_fired, {}, 'nothing fired')
end)

T.case('trampolines pass bound and call arguments to the current route', function()
    T.boot(with_marker 'v1')
    HUB.test_fired = {}
    local dispatch = T.require 'hub.runtime.dispatch'
    local cb = dispatch.trampoline('test.fire', 'a', 'b')

    cb('c')
    T.ok(T.reload(with_marker 'v2'), 'reload')
    cb('d', 'e')
    cb()
    T.eq(HUB.test_fired, {
        {'v1', 'a', 'b', 'c'},
        {'v2', 'a', 'b', 'd', 'e'},
        {'v2', 'a', 'b'},
    }, 'calls')
end)

T.case('route errors are logged, and raised only in strict mode', function()
    T.boot {
        modules = {'hub.test.bad'},
        overrides = {['hub.test.bad'] = "return {routes = {['test.bad'] = function() error 'kaboom' end}}"},
    }
    local dispatch = T.require 'hub.runtime.dispatch'
    local cb = dispatch.trampoline 'test.bad'

    T.raises('kaboom', cb)
    HUB.boot.strict = false
    cb()
    local errors = T.log_lines 'error'
    T.ok(errors[#errors]:find('test.bad: ', 1, true), 'logged with route name')
    T.ok(#T.tracebacks() > 0, 'traceback logged')
end)

T.case('errors raised at level 0 are logged without a traceback', function()
    T.boot()
    HUB.boot.strict = false
    local bus = T.require 'hub.runtime.bus'
    local task = T.require 'hub.runtime.task'

    task.spawn('expected', {}, function() error('bad input', 0) end)
    bus.on(HUB.current.bus, 'test.expected', 'test', function() error('bad event', 0) end)
    bus.emit('test.expected', {})
    local errors = T.log_lines 'error'
    T.eq(errors[#errors - 1], 'task expected: bad input', 'task error logged')
    T.eq(errors[#errors], 'test.expected (test): bad event', 'subscriber error logged')
    T.eq(T.tracebacks(), {}, 'no traceback logged')

    task.spawn('bug', {}, function() error 'kaboom' end)
    T.ok(#T.tracebacks() > 0, 'traceback logged for an error from code')
end)

T.case('messages draw only at the end of a read', function()
    -- A stand-in for the UI and for the connection callback's MSG handling
    T.boot {
        modules = {'hub.test.screen'},
        overrides = {['hub.test.screen'] = [[
local dispatch = require 'hub.runtime.dispatch'
return {routes = {
    ['ui.draw'] = function() HUB.test_draws = HUB.test_draws + 1 end,
    ['test.msg'] = function(flush)
        dispatch.dirty()
        if not flush then dispatch.defer_draw() end
    end,
}}]]},
    }
    HUB.test_draws = 0
    local dispatch = T.require 'hub.runtime.dispatch'
    local cb = dispatch.trampoline 'test.msg'

    for _ = 1, 50 do cb(false) end
    T.eq(HUB.test_draws, 0, 'no draws mid-read')
    cb(true)
    T.eq(HUB.test_draws, 1, 'one draw at the end of the read')
    cb(true)
    T.eq(HUB.test_draws, 2, 'each read draws')

    -- a deferred change is drawn by the next callback that doesn't defer
    cb(false)
    dispatch.trampoline 'log.add' ('test', 'key pressed')
    T.eq(HUB.test_draws, 3, 'later callback draws the deferred change')
end)

T.case('reloads, errors and waits are tracked for /client', function()
    T.boot {
        modules = {'hub.test.bad'},
        overrides = {['hub.test.bad'] = "return {routes = {['test.bad'] = function() error 'kaboom' end}}"},
    }
    T.eq(HUB.last_reload.ok, true, 'first load ok')

    T.reload {overrides = {['hub.app'] = 'error "broken app"'}}
    T.eq(HUB.last_reload.ok, false, 'failed load recorded')
    T.ok(HUB.last_reload.error:find('broken app', 1, true), HUB.last_reload.error)

    HUB.boot.strict = false
    local cb = T.require 'hub.runtime.dispatch'.trampoline 'test.bad'
    cb()
    cb()
    T.eq(HUB.errors.by_origin['test.bad'], 2, 'errors by origin')
    T.eq(HUB.errors.total >= 3, true, 'the failed reload counts too')

    local task = T.require 'hub.runtime.task'
    local t = task.spawn('waiter', {}, function(t) t:sleep(60000) end)
    T.ok(t.wait_since, 'wait start recorded')
    task.cancel(t.id)
end)

-- Write a configuration file choosing ui.profile
local function write_config(filename, profile)
    local f = assert(io.open(filename, 'w'))
    f:write(string.format("[ui]\nprofile = '%s'\n", profile))
    f:close()
end

T.case('/reload with a file reads that file from then on', function()
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.path'.mkdir(dir))
    local chosen = dir .. '/chosen.toml'
    write_config(chosen, 'chat')

    T.boot()
    T.eq(HUB.current.config.file, '(provided)', 'the boot configuration')

    T.command('reload ' .. chosen)
    T.wait_until(function() return HUB.current.config.file == chosen end, 'the reload')
    T.eq({HUB.current.config.file, HUB.current.config.ui.profile}, {chosen, 'chat'}, 'the chosen file')
    T.eq(HUB.config_file, chosen, 'remembered')
    T.eq(T.require 'hub.runtime.config'.resolve_path 'servers.toml', dir .. '/servers.toml',
        'relative paths beside the file')

    write_config(chosen, 'dashboard')
    T.ok(T.reload(), 'a reload without a file')
    T.eq(HUB.current.config.ui.profile, 'dashboard', 'reads the chosen file again')

    T.command('reload ' .. dir .. '/missing.toml')
    T.wait_until(function() return not HUB.last_reload.ok end, 'the failed reload')
    T.eq(HUB.last_reload.ok, false, 'a missing file fails the reload')
    T.eq(HUB.config_file, chosen, 'and is not remembered')
    T.ok(T.reload(), 'a reload without a file')
    T.eq(HUB.current.config.file, chosen, 'still reads the chosen file')

    local broken = dir .. '/broken.toml'
    assert(require 'pl.file'.write(broken, "[ui\nprofile = 'x'\n"))
    local ok_broken, err_broken = T.reload {config_file = broken}
    T.ok(not ok_broken and tostring(err_broken):find(broken, 1, true)
        and not tostring(err_broken):find('traceback', 1, true), 'a TOML error names the file: ' .. tostring(err_broken))

    local lua = dir .. '/hub.lua'
    assert(require 'pl.file'.write(lua, 'return {}'))
    local ok, err = T.reload {config_file = lua}
    T.eq(ok, false, 'a Lua file is refused')
    T.ok(tostring(err):find('TOML', 1, true), err)
    os.remove(lua)

    require 'pl.dir'.rmtree(dir)
end)

T.case('tasks queued for the terminal keep their turns across reloads', function()
    T.boot()
    local task = T.require 'hub.runtime.task'
    local ran = {}
    local holder = task.spawn('holder', {}, function(t) t:execute('sleep', {'60'}) end)
    local function queued(name)
        return task.spawn(name, {}, function(t)
            table.insert(ran, {name, (t:execute('true', {}))})
        end)
    end
    local b, c = queued 'b', queued 'c'

    T.ok(T.reload {}, 'reload with both queued')
    T.eq(HUB.tty_queue, {b.id, c.id}, 'queue kept')
    -- the new generation's cancel and end_wait hand it on
    task = T.require 'hub.runtime.task'
    task.cancel(holder.id)
    T.eq(HUB.tty_holder, b.id, 'b given it')

    T.ok(T.reload {}, 'reload before b wakes')
    T.wait_until(function() return #ran == 2 end, 'both children')
    T.eq(ran, {{'b', 0}, {'c', 0}}, 'in turn, woken by the new generation')
    T.eq(HUB.tty_holder, nil, 'terminal returned')
    T.eq(T.tracebacks(), {}, 'quietly')
end)

-- Options for a load with one more module, hub.test.x, of this source
local function with_source(source)
    return {modules = {'hub.test.x'}, overrides = {['hub.test.x'] = source}}
end

T.case('an error as a module loads keeps the stack that led to it', function()
    T.boot()
    local ok, err = T.reload(with_source [[
local function inner() error 'deep' end
local function outer() inner() end
outer()
return {}]])
    T.eq(ok, false, 'reload result')
    T.ok(err:find('test/x.lua:1: in ', 1, true), err)
    T.ok(err:find('test/x.lua:2: in ', 1, true), err)
    T.eq(select(2, err:gsub('stack traceback:', '')), 1, 'one traceback')

    ok, err = T.reload(with_source "error('for the user', 0)")
    T.eq({ok, err}, {false, 'for the user'}, 'a level-0 message stays alone')
end)

T.case('a missing module names the files tried and who asked', function()
    T.boot()
    local ok, err = T.reload(with_source "\nlocal x = require 'hub.nope.thing'\nreturn {x}")
    T.eq(ok, false, 'reload result')
    T.ok(err:find('test/x.lua:2: module hub.nope.thing not found', 1, true), err)
    T.ok(err:find('/nope/thing.lua or ', 1, true), err)
    T.ok(err:find('/nope/thing/init.lua', 1, true), err)
end)

T.case('a circular require fails the load', function()
    T.boot()
    local ok, err = T.reload {
        modules = {'hub.test.a'},
        overrides = {
            ['hub.test.a'] = "local b = require 'hub.test.b' return {b}",
            ['hub.test.b'] = "local a = require 'hub.test.a' return {a}",
        },
    }
    T.eq(ok, false, 'reload result')
    T.ok(err:find('test/b.lua:1: circular require: hub.test.a', 1, true), err)
end)

T.case('an init_state that raises keeps the old generation', function()
    T.boot(with_marker 'v1')
    local before, state = HUB.current, HUB.state
    local ok, err = T.reload(with_source "return {init_state = function() error 'bad state' end}")
    T.eq(ok, false, 'reload result')
    T.ok(err:find('bad state', 1, true), err)
    T.ok(HUB.current == before and HUB.state == state, 'old generation and state')
    T.ok(T.reload(with_marker 'v2'), 'good reload after it')
end)

T.case('an activation that fails on a reload still runs the rest', function()
    T.boot()
    local modules = {'hub.test.a', 'hub.test.b', 'hub.test.c'}
    local ok, err = T.reload {modules = modules, overrides = {
        ['hub.test.a'] = "return {activate = function() error 'first fails' end}",
        ['hub.test.b'] = "return {activate = function() error 'second fails' end}",
        ['hub.test.c'] = "return {activate = function(first) HUB.state.test = {loads = first and 1 or 2} end}",
    }}
    T.eq(ok, false, 'reload result')
    T.ok(err:find('first fails', 1, true), err)
    T.eq(HUB.generation, 2, 'the new generation is current')
    T.eq(HUB.state.test, {loads = 2}, 'the module after them activated')
    T.eq(HUB.last_reload.ok, false, 'recorded as failed')
    T.ok(HUB.last_reload.error:find('first fails', 1, true), HUB.last_reload.error)
    local errors = table.concat(T.log_lines 'error', '\n')
    T.ok(errors:find('first fails', 1, true) and errors:find('second fails', 1, true), errors)

    T.ok(T.reload(), 'good reload after it')
    T.eq(HUB.last_reload.ok, true, 'recorded as ok')
end)

T.case('a broken lib/traceback fails the reload like any module', function()
    T.boot()
    local before = HUB.current
    local ok, err = T.reload {overrides = {['hub.lib.traceback'] = 'return {'}}
    T.eq(ok, false, 'reload result')
    T.ok(err:find('lib/traceback.lua:1:', 1, true), err)
    T.ok(HUB.current == before, 'old generation still current')
    T.eq(HUB.last_reload.ok, false, 'recorded')
    T.eq(#T.log_lines 'error', 1, 'logged')
end)

T.case('a loader that does not load is reported by the running generation', function()
    local root = os.tmpname()
    os.remove(root)
    T.cleanup(function() require 'pl.dir'.rmtree(root) end)
    assert(require 'pl.dir'.makepath(root .. '/runtime'))
    assert(require 'pl.file'.write(root .. '/runtime/loader.lua', 'return {'))

    T.boot()
    local before = HUB.current
    local ok, err = T.reload {root = root}
    T.eq(ok, false, 'reload result')
    T.ok(err:find('runtime/loader.lua:1:', 1, true), err)
    T.ok(HUB.current == before, 'old generation still current')
    T.eq(HUB.last_reload.ok, false, 'recorded')
    T.eq(#T.log_lines 'error', 1, 'logged')
end)

T.case('a failure that cannot be reported does not raise', function()
    T.boot()
    HUB.current.routes['app.reload_failed'] = function() error('cannot report', 0) end
    local written = {}
    local stderr = io.stderr
    T.cleanup(function() io.stderr = stderr end) -- luacheck: ignore 122
    ---@diagnostic disable-next-line: assign-type-mismatch
    io.stderr = {write = function(_, ...) table.insert(written, table.concat {...}) end} -- luacheck: ignore 122
    local ok = T.reload(with_source "error('the cause', 0)")
    io.stderr = stderr -- luacheck: ignore 122
    T.eq(ok, false, 'reload result')
    local text = table.concat(written)
    T.ok(text:find('the cause', 1, true) and text:find('cannot report', 1, true), text)
end)

T.case('a first load that fails as it activates ends the client', function()
    -- in a client of its own, which the timer would keep running
    local child = os.tmpname() .. '.lua'
    T.cleanup(function() os.remove(child) end)
    assert(require 'pl.file'.write(child, string.format([[
local init = %q
assert(loadfile(init))({init = init, ui = false, config = {}, modules = {'hub.test.x'}, overrides = {
    ['hub.test.x'] = "local timer = require 'hub.runtime.timer'\n"
        .. "return {activate = function() timer.start('test', 60000, 'app.tick') error 'cannot start' end}",
}})]], T.init)))
    local code, errors
    local process = snowcone.execute(arg[-1], {child}, function(c, _, err) code, errors = c, err end, {input = ''})
    T.cleanup(function() process:cancel() end)
    T.wait_until(function() return code ~= nil end, 'the client exits')
    T.eq(code, 1, 'exit status')
    T.ok(errors:find('cannot start', 1, true), errors)
end)

T.case('the tick runs only when asked for', function()
    T.boot()
    local resources = T.require 'hub.runtime.resources'
    T.eq(next(HUB.resources.items or {}), nil, 'no timers headless')
    T.boot {tick = true}
    local n = 0
    for _, entry in resources.each() do
        if entry.kind == 'timer' and entry.owner == 'app' then n = n + 1 end
    end
    T.eq(n, 1, 'one tick timer')
end)

T.run()
