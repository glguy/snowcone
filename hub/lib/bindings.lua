-- Key bindings as data. A key map is a list of bindings, in the order a
-- listing shows them:
--
--   {key = 'r', help = 'reply to the inspected message', run = f}
--   {key = {'f1', 'f2'}, label = 'F1..F2', help = '...', run = f}
--
-- `key` is a key name as on_key delivers it (docs/modules/ROOT/pages/plugins/writing-plugins.adoc), or a list
-- of them sharing the binding; `label`, optional, is how a listing shows
-- them, for a range such as F1..F12.
-- run(ctx, key) acts on the key; ctx is the view's or detail's context,
-- nil for the input and global maps. A binding with when(ctx) passes the
-- key on to the next layer while when returns false.
--
-- A view or detail kind that takes keys no list can name (a label per
-- buffer, say) has keypress(ctx, key) too, the escape hatch, asked after
-- its keys and true when it took the key. An entry with only `label` and
-- `help`, and no `run`, describes what keypress takes, for listings.
--
-- Each key appears once in a map.

local M = {}

-- The keys of each map checked so far, by key name
---@type table<table, table<string, hub.Binding>>
local indexes = setmetatable({}, {__mode = 'k'})

---@class hub.Binding
---@field key? string|string[]
---@field label? string
---@field help string
---@field run? fun(ctx: table|nil, key: string)
---@field when? fun(ctx: table|nil): boolean

-- The key names of a binding, as a list
local function names_of(binding)
    local key = binding.key
    if type(key) == 'string' then return {key} end
    return key
end

--- Check a key map, and return its bindings by key name; raises an error
--- naming the first problem.
---@param map hub.Binding[]
---@return table<string, hub.Binding>
function M.index(map)
    local index = indexes[map]
    if index then return index end
    if type(map) ~= 'table' then
        error('keys must be a list of bindings, not ' .. type(map), 0)
    end
    index = {}
    for i, binding in ipairs(map) do
        local where = 'key binding ' .. i
        if type(binding) ~= 'table' then
            error(where .. ' is not a table', 0)
        end
        if type(binding.help) ~= 'string' or binding.help == '' then
            error(where .. ' has no help', 0)
        end
        if binding.run == nil then
            if binding.key ~= nil or type(binding.label) ~= 'string' then
                error(where .. ' has no run: it describes keypress with a label and no key', 0)
            end
        else
            if type(binding.run) ~= 'function' then
                error(where .. ': run is not a function', 0)
            end
            local names = names_of(binding)
            if type(names) ~= 'table' or #names == 0 then
                error(where .. ' has no key', 0)
            end
            for _, name in ipairs(names) do
                if type(name) ~= 'string' then
                    error(where .. ': a key is not a string', 0)
                end
                if index[name] then
                    error(where .. ': ' .. name .. ' is bound twice', 0)
                end
                index[name] = binding
            end
        end
        if binding.label ~= nil and type(binding.label) ~= 'string' then
            error(where .. ': label is not a string', 0)
        end
        if binding.when ~= nil and type(binding.when) ~= 'function' then
            error(where .. ': when is not a function', 0)
        end
    end
    indexes[map] = index
    return index
end

--- The binding of `key` in `map` that acts on it now, or nil.
---@param map hub.Binding[]|nil
---@param ctx table|nil
---@param key string
---@return hub.Binding|nil
function M.find(map, ctx, key)
    if not map then return nil end
    local binding = M.index(map)[key]
    if binding and (not binding.when or binding.when(ctx)) then
        return binding
    end
end

--- Run the binding of `key` in `map`, if one acts on it now; true when
--- one did.
---@param map hub.Binding[]|nil
---@param ctx table|nil
---@param key string
---@return boolean
function M.press(map, ctx, key)
    local binding = M.find(map, ctx, key)
    if not binding then return false end
    binding.run(ctx, key)
    return true
end

--- Offer `key` to a view or detail kind: its keys, then its keypress.
--- True when it took the key.
---@param record {keys: hub.Binding[]|nil, keypress: fun(ctx: table|nil, key: string): boolean|nil}
---@param ctx table|nil
---@param key string
---@return boolean
function M.offer(record, ctx, key)
    if M.press(record.keys, ctx, key) then return true end
    if record.keypress and record.keypress(ctx, key) then return true end
    return false
end

return M
