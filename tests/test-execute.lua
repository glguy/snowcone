-- execute returns a handle whose cancel() kills the child (its whole group
-- with group = true) and keeps the callback from running; output past
-- max_output kills the child and reports an error.
-- Run with:  snowcone tests/test-execute.lua

local finished <const> = dofile((arg[0]:match '^(.*)/[^/]*$' or '.') .. '/watchdog.lua')(25)
local noop = function() end

local function rejects(what, pattern, ...)
    local ok, err = pcall(snowcone.execute, ...)
    assert(not ok, what .. ' accepted')
    assert(tostring(err):find(pattern, 1, true), what .. ': ' .. tostring(err))
end

rejects('group without input', 'group needs input', 'true', {}, noop, {group = true})
rejects('unknown option', 'unknown option', 'true', {}, noop, {inputs = ''})
rejects('a known option with a NUL after it', 'unknown option', 'true', {}, noop, {['input\0x'] = ''})
rejects('input type', 'input must be a string', 'true', {}, noop, {input = 1})
rejects('group type', 'group must be a boolean', 'true', {}, noop, {input = '', group = 1})
rejects('max_output type', 'max_output must be an integer', 'true', {}, noop, {max_output = 1.5})
rejects('max_output range', 'max_output out of range', 'true', {}, noop, {max_output = -1})

-- Steps run one after another in a coroutine
local co
local function resume(...)
    local ok, err = coroutine.resume(co, ...)
    if not ok then error(debug.traceback(co, err), 0) end
end

local function run(command, args, opts)
    local h = snowcone.execute(command, args, resume, opts)
    return h, coroutine.yield()
end

-- Wait for pred() to be true, and return it; the watchdog limits it
local function wait_until(pred)
    while true do
        local v = pred()
        if v then return v end
        local t = snowcone.newtimer()
        t:start(10, resume)
        coroutine.yield()
    end
end

co = coroutine.create(function()
    -- a handle, with its metatable hidden
    local h, code, out = run('echo', {'hi'})
    assert(type(h) == 'userdata', 'execute returned ' .. type(h))
    assert(getmetatable(h) == false, 'metatable reachable')
    assert(code == 0 and out == 'hi\n', 'echo: ' .. tostring(out))
    ---@cast h snowcone.Cancellable
    h:cancel() -- harmless after completion

    -- a dropped handle doesn't stop the process
    snowcone.execute('echo', {'kept'}, resume)
    collectgarbage()
    collectgarbage()
    code, out = coroutine.yield()
    assert(code == 0 and out == 'kept\n', 'dropped handle stopped the process')

    -- cancel kills the child, and the callback never runs
    h = snowcone.execute('sleep', {'60'}, function() error 'canceled process called back' end, {input = ''})
    h:cancel()
    h:cancel()

    -- the terminal case: no input, only the child is signaled
    h = snowcone.execute('sleep', {'60'}, function() error 'canceled process called back' end)
    h:cancel()

    -- group: the shell's background child dies too
    local pidfile = os.tmpname()
    h = snowcone.execute('sh', {'-c', 'sleep 60 & echo $! > "$0"; wait', pidfile},
        function() error 'canceled process called back' end, {input = '', group = true})
    local pid = wait_until(function()
        local f = assert(io.open(pidfile))
        local line = f:read 'L'
        f:close()
        return line and line:match '^(%d+)\n'
    end)
    h:cancel()
    -- a background child that survived its group being killed never goes
    wait_until(function() return select(2, run('kill', {'-0', pid})) ~= 0 end)
    os.remove(pidfile)

    -- output up to max_output is accepted; one byte more kills the child
    local _, code2, out2 = run('head', {'-c', '1000', '/dev/zero'}, {max_output = 1000})
    assert(code2 == 0 and #out2 == 1000, 'output at the limit: ' .. tostring(out2))
    local _, fail, err = run('yes', {}, {input = '', max_output = 1000})
    assert(fail == nil and err == 'execute: output exceeded 1000 bytes', tostring(err))
    _, fail, err = run('sh', {'-c', 'head -c 2000 /dev/zero >&2'}, {max_output = 1000})
    assert(fail == nil and err == 'execute: output exceeded 1000 bytes', 'stderr: ' .. tostring(err))

    -- an exit code is the program's own, never a signal's number
    _, code = run('sh', {'-c', 'exit 9'})
    assert(code == 9, 'exit 9: ' .. tostring(code))
    _, fail, err = run('sh', {'-c', 'kill -SEGV $$'})
    assert(fail == nil and err == 'execute: sh: killed by SIGSEGV', 'signaled: ' .. tostring(err))

    -- a launch failure names the program
    _, fail, err = run('snowcone-no-such-program', {})
    assert(fail == nil and err:find('execute: snowcone-no-such-program: ', 1, true) == 1,
        'missing program: ' .. tostring(err))

    -- A canceled child left running would keep the script waiting past
    -- ctest's 30 second timeout
    finished()
    print 'ok'
end)
resume()
