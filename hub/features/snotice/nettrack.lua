-- Counting connected users per address range, as records.
--
-- A net tracker is a named group of ranges (lib/address_range.lua), from
-- the servers file's net_tracks. Each range keeps a count, set from
-- TESTMASK replies and moved by connect and exit notices. A connection
-- counts in every range it is in, as TESTMASK counts it, so ranges that
-- overlap each count it.

local address_range <const> = require 'hub.lib.address_range'

local M = {}

--- An address range with the users counted in it.
---@class hub.Range: hub.AddressRange
---@field count integer

--- An address range, counting none yet, from 'address' or
--- 'address/prefix'.
---@param label string
---@return hub.Range
function M.new_range(label)
    local range = address_range.parse(label)
    ---@cast range hub.Range
    range.count = 0
    return range
end

--- Add a range to the named tracker, creating it.
function M.add(net_trackers, name, label)
    local tracker = net_trackers[name]
    if not tracker then
        tracker = {}
        net_trackers[name] = tracker
    end
    tracker[label] = M.new_range(label)
end

--- Set a range's count wherever it is tracked (from TESTMASK).
function M.set(net_trackers, label, count)
    for _, tracker in pairs(net_trackers) do
        local range = tracker[label]
        if range then
            range.count = count
        end
    end
end

--- Move the count of every range an address is in.
function M.count_ip(net_trackers, ip, delta)
    if next(net_trackers) == nil then return end
    local address = snowcone.pton(ip)
    if not address then return end
    for _, tracker in pairs(net_trackers) do
        for _, range in pairs(tracker) do
            if address_range.match(range, address) then
                range.count = range.count + delta
            end
        end
    end
end

--- Total count of a tracker.
function M.total(tracker)
    local n = 0
    for _, range in pairs(tracker) do
        n = n + range.count
    end
    return n
end

return M
