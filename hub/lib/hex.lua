-- Bytes as text in hex, two digits each.

local M = {}

--- Bytes in lowercase hex.
---@param bytes string
---@return string
function M.encode(bytes)
    return (bytes:gsub('.', function(c) return string.format('%02x', c:byte()) end))
end

--- The bytes that hex, an even number of digits, stands for.
---@param text string
---@return string
function M.decode(text)
    return (text:gsub('..', function(h) return string.char(tonumber(h, 16)) end))
end

return M
