-- How tables read by mytoml.parse_toml's layout mode are written, for
-- mytoml.format_toml: each such table's metatable has a __toml field
-- holding its layout (mytoml/parse_toml.hpp). These help with tables an
-- edit adds, which have none.

local M = {}

--- Make t a TOML table whose keys are written in this order, before any
--- others; it keeps no other layout. Returns t.
---@generic T: table
---@param t T
---@param order string[]
---@return T
function M.table(t, order)
    return setmetatable(t, {__toml = {kind = 'table', order = order}})
end

--- Before parent[key] goes or is replaced, keep the comments the table
--- there has for the key, so what takes its place, of whatever type, is
--- written under them: as a secret changing form keeps its comment. Does
--- nothing unless both are tables read with their layout, or when the
--- key already has comments of its own.
---@param parent table
---@param key string|integer
function M.keep_comments(parent, key)
    local value = parent[key]
    local mt, vmt = getmetatable(parent), type(value) == 'table' and getmetatable(value)
    local layout, own = mt and mt.__toml, vmt and vmt.__toml
    if not (layout and own and own.comments and own.comments[1]) then return end
    layout.items = layout.items or {}
    local item = layout.items[key]
    if item and item.comments and item.comments[1] then return end
    if item then
        item.comments = own.comments
    else
        -- no type: only the comments apply
        layout.items[key] = {comments = own.comments}
    end
end

return M
