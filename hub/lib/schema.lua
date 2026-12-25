-- Validation of configuration tables against a schema. Any mismatch,
-- including a field the schema doesn't name, raises an error. Of the keys
-- that describe a field rather than check it (runtime/config_schema.lua),
-- only `label` and `default` are used here: `label` names an alternative
-- in errors, and fill_defaults fills in each `default`. An array
-- with `name_by` names each element in errors as a KEY.PATH names it
-- (M.entry_key), such as a network by its id, so an error's path can be
-- given to /set.

local tablex <const> = require 'pl.tablex'

local M = {}

-- Naming entries =====================================================
--
-- A KEY.PATH is keys joined by dots, a number indexing a list. A list
-- whose schema has `name_by` names its entries by that field, as
-- networks.libera names a network by its id: by its value when that
-- reads back as the same key and no other entry has it, else by the
-- entry's number.

--- Whether a key reads back as itself in a KEY.PATH: not empty, not all
--- digits, which index a list, not $ or +, a list's last entry and a new
--- one, and without a dot, which splits keys, or an = or space, which end
--- the path in an override and in /set.
---@param key string
---@return boolean
function M.nameable(key)
    return key ~= '' and key ~= '+' and key ~= '$' and not key:find '[.= \t\r\n]' and not key:find '^%d+$'
end

--- The position of the entry of list whose `by` field is name: nil when
--- none is, false when more than one is.
---@param list table
---@param by string
---@param name string
---@return integer|false|nil
function M.entry_position(list, by, name)
    local found
    for i, entry in ipairs(list) do
        if type(entry) == 'table' and entry[by] == name then
            if found then return false end
            found = i
        end
    end
    return found
end

--- How entry i of list is named in a KEY.PATH, when the list's schema
--- names its entries by the field `by`.
---@param list table
---@param by string|nil
---@param i integer
---@return string|integer
function M.entry_key(list, by, i)
    local entry = list[i]
    local name = by and type(entry) == 'table' and entry[by]
    -- name is a string only when by is given
    ---@diagnostic disable-next-line: param-type-mismatch
    if type(name) == 'string' and M.nameable(name) and M.entry_position(list, by, name) == i then
        return name
    end
    return i
end

-- Defaults ===========================================================

--- Fill in the defaults a schema gives where value leaves them out, in
--- place, and return value: a missing value becomes a copy of its
--- default, and a table value gets its fields', entries' and values'.
--- No table is made where value has none. Of a oneOf, the alternative
--- value fits gives them. For a value check has passed.
---@param schema table
---@param value any
---@return any
function M.fill_defaults(schema, value)
    if value == nil then
        if type(schema.default) == 'table' then return tablex.deepcopy(schema.default) end
        return schema.default
    end
    if schema.oneOf then
        for _, alternative in ipairs(schema.oneOf) do
            if pcall(M.check, alternative, value) then return M.fill_defaults(alternative, value) end
        end
        return value
    end
    if type(value) == 'table' then
        if schema.fields then
            for k, field in pairs(schema.fields) do
                value[k] = M.fill_defaults(field, value[k])
            end
        elseif schema.elements then
            for i, element in ipairs(value) do
                value[i] = M.fill_defaults(schema.elements, element)
            end
        elseif schema.assocs then
            for k, v in pairs(value) do
                value[k] = M.fill_defaults(schema.assocs, v)
            end
        end
    end
    return value
end

-- Checking ===========================================================

local function fail(fmt, ...)
    error(string.format(fmt, ...), 0)
end

---@param schema table
---@param value any
---@param path string[]|nil field names leading to value
---@param partial boolean|nil leave out what is required inside value, as
--- for a table being filled in a setting at a time; all else is checked
function M.check(schema, value, path, partial)
    path = path or {}

    if value == nil then
        if schema.required and not partial then
            fail('Missing field: %s', table.concat(path, '.'))
        else
            return
        end
    end

    if schema.oneOf then
        local msg = "No alternatives available: " .. table.concat(path, '.')
        for i, subschema in ipairs(schema.oneOf) do
            -- a copy: a failed alternative leaves its own fields on it
            local success, submsg = pcall(M.check, subschema, value, tablex.copy(path), partial)
            if success then
                return
            end
            -- each failure named by the alternative it is for
            if subschema.label then
                submsg = subschema.label .. ': ' .. submsg
            end
            if i > 1 then
                msg = msg .. "; " .. submsg
            else
                msg = "All alternatives failed in " .. table.concat(path, '.') .. ": " .. submsg
            end
        end
        error(msg, 0)

    elseif schema.type then
        if schema.type ~= type(value) then
            fail('Type mismatch in %s expected: %s got: %s',
                table.concat(path, '.'), schema.type, type(value))
        end

        if schema.type == 'table' then
            local validated = {}
            if schema.elements then
                local by = schema.name_by
                for i, elt in ipairs(value) do
                    validated[i] = true
                    -- named in errors as a KEY.PATH names it
                    table.insert(path, M.entry_key(value, by, i))
                    M.check(schema.elements, elt, path, partial)
                    table.remove(path)
                end
            elseif schema.fields then
                for k, v in pairs(schema.fields) do
                    validated[k] = true
                    table.insert(path, k)
                    M.check(v, value[k], path, partial)
                    table.remove(path)
                end
            elseif schema.assocs then
                for k, v in pairs(value) do
                    table.insert(path, k)
                    M.check(schema.assocs, v, path, partial)
                    table.remove(path)
                end
                -- all fields are implicitly validated, skip unexpected check
                return
            else
                -- unregulated tables don't need unexpected field checks
                return
            end

            for k, _ in pairs(value) do
                if not validated[k] then
                    table.insert(path, k)
                    fail('Unexpected field %s', table.concat(path, '.'))
                end
            end

        elseif schema.type == 'number' then
            local where = table.concat(path, '.')
            -- TOML has nan and inf, which pass every comparison
            if value ~= value or value == math.huge or value == -math.huge then
                fail('Expected a finite number in %s got: %s', where, tostring(value))
            end
            if schema.integer and math.tointeger(value) == nil then
                fail('Expected an integer in %s got: %s', where, tostring(value))
            end
            if schema.minimum and value < schema.minimum then
                fail('Value in %s is below the minimum %s: %s',
                    where, tostring(schema.minimum), tostring(value))
            end
            if schema.maximum and value > schema.maximum then
                fail('Value in %s is above the maximum %s: %s',
                    where, tostring(schema.maximum), tostring(value))
            end

        elseif schema.type == 'string' then
            if schema.values and not schema.values[value] then
                local names = {}
                for name in pairs(schema.values) do table.insert(names, name) end
                table.sort(names)
                fail('%s must be one of %s, not %s', table.concat(path, '.'), table.concat(names, ', '), value)
            end
            if schema.pattern and not value:find(schema.pattern) then
                -- `expected` says in words what the pattern requires
                if schema.expected then
                    fail('Pattern failure in %s: expected %s', table.concat(path, '.'), schema.expected)
                end
                fail('Pattern failure in %s', table.concat(path, '.'))
            end
        end
    end
end

return M
