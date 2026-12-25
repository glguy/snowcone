-- A key that orders IP addresses: IPv4 before IPv6, each by its value.
-- The key is in lowercase hex, 04 or 06 and then the address; nil for text
-- that isn't an address.

local hex <const> = require 'hub.lib.hex'

---@param text string
---@return string|nil
return function(text)
    local address = snowcone.pton(text)
    if address then
        return (#address == 4 and '04' or '06') .. hex.encode(address)
    end
end
