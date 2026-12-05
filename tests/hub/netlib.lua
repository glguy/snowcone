-- Helpers for the network layer's tests: a fake connection to boot on,
-- and ways to drive timers and events by hand.
--
--   local N = dofile(here .. '/netlib.lua')(T)

return function(T)
    -- the network configuration and boot of lib.lua
    local network = T.network
    local boot = T.boot_networks

    local function rec(id)
        return HUB.state.nets[id or 'test']
    end

    local function manager()
        return T.require 'hub.net.manager'
    end

    -- Events of one topic, recorded from now on
    local function record(topic)
        local seen = {}
        local bus = T.require 'hub.runtime.bus'
        bus.on(HUB.current.bus, topic, 'test', function(ev) table.insert(seen, ev) end)
        return seen
    end

    -- Fire a scheduled reconnect now instead of waiting for its timer
    local function fire_reconnect(id)
        local r = rec(id)
        T.ok(r.reconnect_timer, 'reconnect scheduled for ' .. id)
        T.require 'hub.runtime.timer'.cancel(r.reconnect_timer)
        HUB.current.routes['net.reconnect'](id, r.attempt)
    end

    -- Start a request task that collects the commands it iterates over
    local function requester(commands, timeout_ms, ...)
        local task = T.require 'hub.runtime.task'
        local result = {}
        local args = table.pack(...)
        task.spawn('requester', {net = 'test'}, function(t)
            for msg in t:request(commands, timeout_ms, table.unpack(args, 1, args.n)) do
                table.insert(result, msg.command .. ' ' .. msg[2])
                if msg.command == 318 then break end -- needed without labels
            end
            result.done = true
        end)
        return result
    end

    return {
        network = network,
        boot = boot,
        rec = rec,
        manager = manager,
        record = record,
        fire_reconnect = fire_reconnect,
        requester = requester,
    }
end
