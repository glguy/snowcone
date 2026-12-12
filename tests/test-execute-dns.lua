-- Starting a process doesn't wait for name lookups under way. A fork
-- launcher would: Asio's resolver joins its threads before a fork, so the
-- event loop would stall until every getaddrinfo returned, which with an
-- unreachable DNS server is a long time.
-- Run with:  snowcone tests/test-execute-dns.lua
--
-- A lookup of a missing .local name waits on multicast DNS for seconds on
-- macOS; elsewhere it may fail at once, and then there's nothing to check.

local start = snowcone.monotime()
local lookup_done, child_done

snowcone.dnslookup('snowcone-test-missing-name.local', function()
    lookup_done = snowcone.monotime()
end)

-- Report once both have finished
local t = snowcone.newtimer()
local function check()
    if not (lookup_done and child_done) then
        t:start(50, check)
        return
    end
    if lookup_done - start < 1 then
        print 'ok  (the lookup was quick here, so this checked little)'
    else
        assert(child_done < lookup_done, 'the child finished only after the lookup')
        print 'ok'
    end
end

-- Long enough for a resolver thread to be inside getaddrinfo; a fork
-- before then would find the thread idle and not wait
t:start(100, function()
    local before = snowcone.monotime()
    snowcone.execute('true', {}, function(code)
        assert(code == 0, 'true failed: ' .. tostring(code))
        child_done = snowcone.monotime()
    end, {input = ''})
    local took = snowcone.monotime() - before
    assert(took < 1, string.format('execute waited %.1fs for a name lookup', took))
    t:start(50, check)
end)
