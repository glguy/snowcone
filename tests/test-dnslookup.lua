-- dnslookup returns a handle whose cancel() keeps the callback from ever
-- running; dropping the handle doesn't cancel the lookup.
-- Run with:  snowcone tests/test-dnslookup.lua

local results = {}

-- A lookup whose handle is discarded still completes
snowcone.dnslookup('localhost', function(err, ...)
    results.dropped = {err = err, n = select('#', ...)}
end)
collectgarbage()
collectgarbage()

-- A canceled lookup never calls back
local h = snowcone.dnslookup('localhost', function()
    error 'canceled lookup called back'
end)
assert(type(h) == 'userdata', 'dnslookup returned ' .. type(h))
assert(getmetatable(h) == false, 'metatable reachable')
---@cast h snowcone.Cancellable
h:cancel()
h:cancel() -- harmless twice

-- Canceling after completion is harmless
local done
done = snowcone.dnslookup('localhost', function(err, addr)
    results.done = {err = err, addr = addr}
    done:cancel()
end)

-- Failure is reported as a single message
snowcone.dnslookup('nonexistent.invalid', function(err, addr)
    results.failed = {err = err, addr = addr}
end)

-- Checked once everything has finished. A lookup that never does keeps this
-- waiting, past ctest's timeout.
local check_timer = snowcone.newtimer()
local function check()
    if not (results.dropped and results.done and results.failed) then
        check_timer:start(20, check)
        return
    end
    assert(results.dropped.err == nil and results.dropped.n > 0, tostring(results.dropped.err))
    assert(results.done.err == nil and results.done.addr, 'lookup failed')
    assert(type(results.failed.err) == 'string' and results.failed.addr == nil, 'failure not reported')
    print 'ok'
end
check()
