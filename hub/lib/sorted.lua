-- A table's entries in the order of their keys. Any keys can be put in
-- order, so a table with numbers and strings both, or a table key, never
-- makes a walk over it raise.

local M = {}

-- numbers, then strings, then false and true, then the rest by type
local rank <const> = {number = 1, string = 2, boolean = 3}

--- The order of keys: numbers by value, then strings, then false and
--- true, then other values by type name and then tostring, which keeps
--- them apart but in no particular order.
---@param a any
---@param b any
---@return boolean
function M.before(a, b)
    local ta, tb = type(a), type(b)
    local ra, rb = rank[ta] or 4, rank[tb] or 4
    if ra ~= rb then return ra < rb end
    if ra == 3 then return not a and b end
    if ra == 4 then
        if ta ~= tb then return ta < tb end
        return tostring(a) < tostring(b)
    end
    return a < b
end

--- The keys of t, in the order of before.
---@generic K
---@param t table<K, any>
---@return K[]
function M.keys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys, M.before)
    return keys
end

--- Like pairs, in the order of the keys. The keys are taken when the walk
--- starts, so a key added during it isn't seen and one removed comes with a
--- nil value.
---@generic K, V
---@param t table<K, V>
---@return fun(): K, V
function M.pairs(t)
    local keys = M.keys(t)
    local i = 0
    return function()
        i = i + 1
        local k = keys[i]
        return k, t[k]
    end
end

return M
