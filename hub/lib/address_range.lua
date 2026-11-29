-- Address ranges: 'address' or 'address/prefix', IPv4 or IPv6, and
-- whether an address is in one. Addresses are compared in binary form
-- from snowcone.pton; the binary prefix is stored hex-encoded so a range
-- kept in state stays printable.

local M = {}

local function hex(s)
    return (s:gsub('.', function(c) return string.format('%02x', c:byte()) end))
end

local function unhex(s)
    return (s:gsub('..', function(h) return string.char(tonumber(h, 16)) end))
end

--- An address range. A prefix that isn't a whole number of bytes
--- compares the byte at tailix under tailmask.
---@class hub.AddressRange
---@field label string as given
---@field network string hex of the prefix's whole bytes
---@field addrlen integer 4 or 16
---@field tailix integer|nil
---@field tailmask integer|nil
---@field tailbyte integer|nil

--- A range, from 'address' or 'address/prefix'. Raises naming the
--- label when it isn't one.
---@param label string
---@return hub.AddressRange
function M.parse(label)
    local address, prefix = label:match '^([^/]*)/(%d+)$'
    local b
    if address then
        b = snowcone.pton(address)
        prefix = math.tointeger(prefix)
    else
        b = snowcone.pton(label)
        prefix = b and 8 * #b
    end
    if not b or not prefix then
        error('bad address range: ' .. label, 0)
    end
    if prefix > 8 * #b then
        error('prefix too long: ' .. label, 0)
    end

    local bytes = prefix // 8
    local range = {
        label = label,
        addrlen = #b,
        network = hex(b:sub(1, bytes)),
    }
    local bits = prefix % 8
    if bits > 0 then
        local mask = 0x100 - (0x100 >> bits)
        range.tailmask = mask
        range.tailbyte = b:byte(bytes + 1) & mask
        range.tailix = bytes + 1
    end
    return range
end

--- A binary address (from snowcone.pton) is in the range.
---@param range hub.AddressRange
---@param address string
---@return boolean
function M.match(range, address)
    local network = unhex(range.network)
    return range.addrlen == #address
       and address:sub(1, #network) == network
       and (not range.tailbyte
            or (address:byte(range.tailix) & range.tailmask) == range.tailbyte)
end

--- An address as text is in the range; false for text that isn't an
--- address.
---@param range hub.AddressRange
---@param text string
---@return boolean
function M.contains(range, text)
    local address = snowcone.pton(text)
    return address ~= nil and M.match(range, address)
end

--- Ranges in a stable order: IPv4 first, then by network and the bits
--- after it.
---@param a hub.AddressRange
---@param b hub.AddressRange
---@return boolean
function M.less(a, b)
    if a.addrlen ~= b.addrlen then return a.addrlen < b.addrlen end
    if a.network ~= b.network then return a.network < b.network end
    return (a.tailbyte or 0) < (b.tailbyte or 0)
end

return M
