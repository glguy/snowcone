-- Finding the way down the configuration schema (runtime/config_schema.lua)
-- alongside a value: from a table's schema and value to those of one of
-- its keys. Loading (config.resolve), staging (config_edit), Tab
-- (commands/config.lua) and the config pane (ui/details/config.lua) all go
-- down by descend, so they agree on what is under what.
--
-- A setting with several forms (oneOf) goes by the form its value takes
-- (choose). A value being filled in may fit none yet, so it goes by the
-- form it was given (set_form), or the one it is on its way to being.

local schema <const> = require 'hub.lib.schema'

local M = {}

--- What an unregulated table (plugins.custom) holds: anything
M.ANY = {any = true}

--- The one value a field fits, as a layer's `type` has: its pattern is
--- ^word$, with nothing in it that a pattern reads as more than itself.
--- Nil for any other field.
---@param field table
---@return string|nil
function M.only_value(field)
    if field.type == 'string' and field.pattern then
        return field.pattern:match '^%^([%w_]+)%$$'
    end
end
local only_value <const> = M.only_value

-- Whether value, perhaps not yet complete, is on its way to being the
-- table alternative: it has only the alternative's keys, and the value
-- of each that only one value fits
local function fits(alternative, value)
    if not (alternative.fields and type(value) == 'table') then return false end
    for k in pairs(value) do
        if not alternative.fields[k] then return false end
    end
    for name, field in pairs(alternative.fields) do
        local only = only_value(field)
        if only and value[name] ~= only then return false end
    end
    return true
end

-- The form each table was given: one just added, or with a setting taken
-- out, may not show which it is
local form_of <const> = setmetatable({}, {__mode = 'k'})

--- Remember that the table value is the form named label, for choose,
--- whatever it has yet.
---@param value table
---@param label string
function M.set_form(value, label)
    form_of[value] = label
end

--- Of a oneOf's alternatives, the one value was given (set_form), or the
--- one it takes, or else the first table it is on its way to being, as a
--- list entry just added is; the oneOf itself when value is nil or fits
--- none. Any other schema is itself.
---@param s table
---@param value any
---@return table
function M.choose(s, value)
    if not s.oneOf or value == nil then return s end
    local label = type(value) == 'table' and form_of[value]
    if label then
        for _, alternative in ipairs(s.oneOf) do
            if alternative.label == label then return alternative end
        end
    end
    for _, alternative in ipairs(s.oneOf) do
        if pcall(schema.check, alternative, value) then return alternative end
    end
    for _, alternative in ipairs(s.oneOf) do
        if fits(alternative, value) then return alternative end
    end
    return s
end

--- Of the table forms of a oneOf, the one with a setting named key, to be
--- filled in a setting at a time: nil when none has it, or more than one
--- does. Second, the labels of the forms, for saying which there are.
---@param s table
---@param key string|integer
---@return table|nil
---@return string[]
function M.form_with(s, key)
    local found, count, labels = nil, 0, {}
    for _, alternative in ipairs(s.oneOf or {}) do
        labels[#labels + 1] = alternative.label or '?'
        if alternative.fields and alternative.fields[key] then
            found, count = alternative, count + 1
        end
    end
    return count == 1 and found or nil, labels
end

--- The schema and value of value[key], where s is value's schema; value
--- and what is under it may be nil. An entry of a list that names its
--- entries is found by name as well as by number. Under an unregulated
--- table the schema is M.ANY. Nil past what the schema can say, and then
--- true third when it is because value fits none of its forms.
---@param s table
---@param value any
---@param key string|integer
---@return table|nil schema
---@return any value
---@return boolean|nil unfit
function M.descend(s, value, key)
    local inside = type(value) == 'table' and value or nil
    local function under() if inside then return inside[key] end end
    if s == M.ANY then return M.ANY, under() end
    s = M.choose(s, value)
    if s.oneOf then
        return nil, nil, value ~= nil or nil
    elseif s.fields then
        return s.fields[key], under()
    elseif s.elements then
        if s.name_by and type(key) == 'string' then
            local at = inside and schema.entry_position(inside, s.name_by, key)
            return s.elements, at and inside[at] or nil
        elseif math.type(key) == 'integer' then
            return s.elements, under()
        end
    elseif s.assocs then
        return s.assocs, under()
    elseif s.type == 'table' then
        return M.ANY, under()
    end
end

return M
