-- IRC case mappings, by the names ISUPPORT CASEMAPPING uses.
--
-- State refers to a mapping by name, never by function, so it survives a
-- reload.

local M = {}

-- Folds a-z to upper case, and each byte of from to the one at the same
-- place in to. A table and not string.upper, which follows the locale and
-- can change the bytes of UTF-8 text.
---@param from string bytes in the range {-~
---@param to string
---@return fun(s: string): string
local function mapping(from, to)
    local map = {}
    for b = string.byte 'a', string.byte 'z' do
        map[string.char(b)] = string.char(b - 32)
    end
    for i = 1, #from do
        map[from:sub(i, i)] = to:sub(i, i)
    end
    return function(s)
        return (string.gsub(s, '[a-~]', map))
    end
end

M.mappings = {
    ['ascii'] = mapping('', ''),
    ['rfc1459'] = mapping('{}|~', '[]\\^'),
    ['rfc1459-strict'] = mapping('{}|', '[]\\'),
}

--- Find a mapping by name. Unknown names fall back to rfc1459, the IRC default.
---@param name string|nil
---@return fun(s: string): string
function M.get(name)
    return M.mappings[name] or M.mappings.rfc1459
end

--- Normalize a string under the named mapping.
---@param name string|nil
---@param s string
---@return string
function M.fold(name, s)
    return M.get(name)(s)
end

return M
