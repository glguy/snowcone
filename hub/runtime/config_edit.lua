-- Changes to the configuration file, staged until saved: what /set,
-- /unset and the config pane make (commands/config.lua, ui/details/
-- config.lua).
--
-- A change names its setting by KEY.PATH, as a command-line override
-- does (config.path_keys, config.resolve): an entry of a list by its
-- number, or by the field its schema names entries by, as a network by
-- its id. Each is checked against the schema as it is staged, and the
-- whole only when saved: one setting may need another before it loads,
-- as a server's host needs its port. Saving replays the changes, in
-- order, on the file (config.save).
--
-- Changes hold for the file, and the text of it, they were staged on:
-- an entry's number means another entry once the file changes, so a file
-- changed since, or another one in use after /reload FILE, shows why in
-- view() and refuses staging more and saving, until /config discard.
--
-- The pane shows the file with the changes applied: view() reads the file
-- each time, and replays the changes once per change or new text.
--
-- The command line's overrides apply over the file at every load:
-- overrides() says which cover a setting, so what is staged there won't
-- load while snowcone runs with them.

local config  <const> = require 'hub.runtime.config'
local argv    <const> = require 'hub.runtime.argv'
local diff    <const> = require 'hub.lib.diff'
local fail    <const> = require 'hub.lib.fail'
local cschema <const> = require 'hub.runtime.config_schema'
local nav     <const> = require 'hub.runtime.config_nav'
local schema  <const> = require 'hub.lib.schema'
local tablex  <const> = require 'pl.tablex'
local toml_layout <const> = require 'hub.lib.toml_layout'

local M = {}

--- The staged changes, HUB.state.config_edit.
---@class hub.ConfigEdit
---@field changes hub.ConfigChange[] in the order they were made
---@field version integer counts changes to `changes`, for view()'s cache
---@field error string|nil why the last save failed
---@field file string|nil the file the changes were staged on
---@field text string|nil its text then

--- One staged change.
---@class hub.ConfigChange
---@field op 'set'|'unset'|'append'|'move'
---@field path string KEY.PATH
---@field value any for set, the value; for append, the new entry
---@field order string[]|nil for append, and set of a form added, the keys
--- the new table writes first
---@field from integer|nil for move, the entry's number in the list at path
---@field to integer|nil for move, its number after
---@field record boolean|nil for set, the value is a new TOML table, which
--- written empty would read as a list
---@field form string|nil the label of the form a table is, which it may
--- not show: for set, the new table; for unset, the one holding the setting

function M.init_state(S)
    S.config_edit = S.config_edit or {changes = {}, version = 0}
end

---@return hub.ConfigEdit
local function state()
    return HUB.state.config_edit
end

local function changed()
    local st = state()
    st.version = st.version + 1
    st.error = nil
    if #st.changes == 0 then st.file, st.text = nil, nil end
end

-- Add a change, the first one marking the file and text it is staged on
local function add(change)
    local st = state()
    if #st.changes == 0 then
        local v = M.view()
        st.file, st.text = v.file, v.text
    end
    table.insert(st.changes, change)
    changed()
    M.settle()
end

-- Where /set goes =====================================================

local ANY <const> = nav.ANY
local only_value <const> = nav.only_value

-- The keys of a path the user gave; one that doesn't read is a failure
local function path_keys(path)
    return fail.call(config.path_keys, path, path)
end

-- Raise why the file can't take the changes (view's error): a failure,
-- but for a fault in replaying them
---@param v hub.ConfigView
local function refuse(v)
    if v.fault then error(v.error, 0) end
    fail.raise(v.error or 'the changes cannot be applied')
end

--- The schema of the setting at keys, and its value in raw, which may
--- be nil: nil for a setting the schema doesn't have, and then, when it
--- is because a value on the way fits none of its kinds, the number of
--- keys to it. Under an unregulated table it is nav.ANY.
---@param raw table|nil
---@param keys (string|integer)[]
---@return table|nil
---@return any
function M.at(raw, keys)
    local s, value = cschema.file, raw
    for i, key in ipairs(keys) do
        local unfit
        ---@diagnostic disable-next-line: cast-local-type, param-type-mismatch s is nil only to leave the loop
        s, value, unfit = nav.descend(s, value, key)
        if s == nil then return nil, unfit and i - 1 or nil end
    end
    return s, value
end

--- Where a change to the setting at path goes in raw, the file with the
--- changes applied: its schema and value. Under a setting of several
--- table forms that isn't given yet, a key goes by the one form that has
--- it (nav.form_with), as host makes a socket tcp. Raises, saying why, for a setting the schema doesn't have,
--- one under a value that fits none of its kinds or isn't a table, and an
--- entry of a list that isn't there; with `extend`, the last key may be
--- one more entry at the end, to add. Tab offers what this takes.
---@param raw table|nil
---@param path string
---@param extend boolean|nil
---@return table schema
---@return any value
function M.target(raw, path, extend)
    -- named as given, for errors; entries' names checked and turned to
    -- their numbers, to find them by. A path that doesn't read, or names
    -- an entry that isn't there, is the user's to fix.
    local named = path_keys(path)
    local keys = raw and fail.call(config.resolve, raw, named, path) or named
    local s, value = cschema.file, raw
    for i, key in ipairs(keys) do
        if value ~= nil and type(value) ~= 'table' then
            fail.raise('a value that is not a table is in the way: ' .. path)
        end
        -- an entry by its number: one that is there, or the next to add
        local container = s ~= ANY and nav.choose(s, value)
        ---@diagnostic disable-next-line: need-check-nil container is chosen when s isn't ANY
        if math.type(key) == 'integer' and (s == ANY or container.elements) then
            local limit = (value and #value or 0) + ((extend and i == #keys) and 1 or 0)
            if key < 1 or key > limit then
                fail.raise(string.format('no entry %d in %s', key, path))
            end
        end
        local up, up_value = s, value
        local unfit
        ---@diagnostic disable-next-line: cast-local-type, param-type-mismatch s is nil only to leave the loop
        s, value, unfit = nav.descend(s, value, key)
        local where = table.concat(table.move(named, 1, i - 1, 1, {}), '.')
        if s == nil and unfit then
            fail.raise(string.format('%s fits none of its kinds: set it whole, or remove it', where))
        elseif s == nil and up ~= ANY and up.oneOf then
            local chosen = nav.choose(up, up_value)
            local form, labels = nav.form_with(up, key)
            -- the forms that have this setting, by label
            local having = {}
            for _, alternative in ipairs(up.oneOf) do
                if alternative.fields and alternative.fields[key] then
                    table.insert(having, alternative.label or '?')
                end
            end
            if chosen.oneOf and form then
                -- not given yet: the form that has this setting
                ---@diagnostic disable-next-line: cast-local-type form_with's form has key
                s, value = nav.descend(form, up_value, key)
            elseif chosen.oneOf then
                fail.raise(string.format('%s has several forms, %s, and %s of them has %s', where,
                    table.concat(labels, ', '), #having == 0 and 'no one' or 'more than one', tostring(key)))
            elseif #having > 0 then
                fail.raise(string.format('%s is %s, which has no %s: remove it first to make it %s', where,
                    chosen.label or '?', tostring(key), table.concat(having, ' or ')))
            else
                fail.raise('no setting ' .. path)
            end
        elseif s == nil then
            fail.raise('no setting ' .. path)
        end
    end
    ---@diagnostic disable-next-line: return-type-mismatch the loop raises on nil
    return s, value
end

-- Where a change to path goes in the file with the changes applied, as
-- target says; none can be staged on changes the file no longer fits
local function schema_at(path, extend)
    local v = M.view()
    if not v.preview then refuse(v) end
    return M.target(v.preview, path, extend)
end

-- Staging ============================================================

-- The field of a list's kinds of entry that says which kind each is, as
-- a layer's type: one that only one value fits in each
local function kind_field(elements)
    for _, alternative in ipairs(elements.oneOf or {}) do
        for name, field in pairs(alternative.fields or {}) do
            if field.required and only_value(field) then return name end
        end
    end
end

-- When path is LIST.N.FIELD with N one past the list's last entry, the
-- new entry setting FIELD to value adds: the list's path, the label of
-- its kind for append ('' for a list of one kind), the schema of FIELD,
-- and whether value is all FIELD says, being the field that says the
-- kind. A list of several kinds goes by that field, or else by the one
-- kind with FIELD. Nil for any other path.
local function entry_by_field(path, value)
    local keys = path_keys(path)
    local n = keys[#keys - 1]
    if #keys < 3 or math.type(n) ~= 'integer' then return nil end
    local list_path = table.concat(table.move(keys, 1, #keys - 2, 1, {}), '.')
    local v = M.view()
    if not v.preview then return nil end
    local ok, s, list = pcall(M.target, v.preview, list_path)
    if not ok or s == ANY then return nil end
    s = nav.choose(s, list)
    local elements = s.elements
    if not (elements and n == (type(list) == 'table' and #list or 0) + 1) then return nil end
    local field = keys[#keys]
    if elements.fields then
        local f = elements.fields[field]
        if not f then fail.raise('no setting ' .. path) end
        return list_path, '', f, false
    end
    if not elements.oneOf then return nil end
    local by_kind = kind_field(elements)
    for _, alternative in ipairs(elements.oneOf) do
        local f = alternative.fields and alternative.fields[field]
        if field == by_kind and f and only_value(f) == value then
            return list_path, alternative.label, f, true
        end
    end
    local form, labels = nav.form_with(elements, field)
    if form and field ~= by_kind then return list_path, form.label, form.fields[field], false end
    local where = string.format('%s.%d', list_path, n)
    if by_kind == field then
        local kinds = {}
        for _, alternative in ipairs(elements.oneOf) do
            local f = alternative.fields and alternative.fields[field]
            kinds[#kinds + 1] = f and only_value(f) or nil
        end
        fail.raise(string.format("%s would be a new entry: its %s is one of %s", where, field,
            table.concat(kinds, ', ')))
    elseif by_kind then
        fail.raise(string.format('%s would be a new entry, of %s: give its %s first', where,
            table.concat(labels, ', '), by_kind))
    end
    fail.raise(string.format('%s would be a new entry, of %s, and no one of them has %s', where,
        table.concat(labels, ', '), tostring(field)))
end

-- When path is SETTING.FIELD with SETTING a setting of several table
-- forms that isn't given, the form setting FIELD to value adds, as
-- add_form does: SETTING's path, the form's label, the schema of FIELD,
-- and whether value is all FIELD says, being the field that says the
-- form, as a socket's type. That field goes by its value, any other by
-- the one form with it; a field several forms have raises, asking for
-- the one that says the form. Nil for any other path, and for a FIELD
-- that no form has, which target explains.
local function form_by_field(path, value)
    local keys = path_keys(path)
    if #keys < 2 then return nil end
    local setting_path = table.concat(table.move(keys, 1, #keys - 1, 1, {}), '.')
    local v = M.view()
    if not v.preview then return nil end
    local ok, s, current = pcall(M.target, v.preview, setting_path)
    if not ok or s == ANY or current ~= nil or not s.oneOf then return nil end
    local field = keys[#keys]
    local by_kind = kind_field(s)
    if field == by_kind then
        local kinds = {}
        for _, alternative in ipairs(s.oneOf) do
            local f = alternative.fields and alternative.fields[field]
            local only = f and only_value(f)
            if only == value then return setting_path, alternative.label, f, true end
            kinds[#kinds + 1] = only or nil
        end
        fail.raise(string.format('%s is not given: its %s is one of %s', setting_path, field,
            table.concat(kinds, ', ')))
    end
    local form, labels = nav.form_with(s, field)
    if form and form.fields then return setting_path, form.label, form.fields[field], false end
    if by_kind then
        for _, alternative in ipairs(s.oneOf) do
            if alternative.fields and alternative.fields[field] then
                -- several forms have it, so it can't say which: no guess
                fail.raise(string.format('%s is not given, and %s is in several of its forms, %s: give its %s first',
                    setting_path, field, table.concat(labels, ', '), by_kind))
            end
        end
    end
end

-- Check value against s, leaving out what it holds that is required: a
-- table is filled in a setting at a time, and the save checks the whole
local function check_value(s, path, value)
    if s == ANY then return end
    local only = only_value(s)
    if only and value ~= only then
        fail.raise(path .. ' says what kind of entry it is: remove the entry, and add one of another kind')
    end
    fail.call(schema.check, s, value, {path}, true)
end

--- Stage setting path to value, which must fit its schema, but for what
--- it holds that is required, which the save checks. A key of a setting
--- of several table forms, not given yet, adds the form the key says, as
--- add_form does: by its value for the field that says the form, as a
--- socket's type, else the one form that has the key (several having it
--- raises: the field that says the form goes first). A field of the
--- entry after a list's last adds that entry, of the kind the field
--- says, as append does.
---@param path string
---@param value any
function M.set(path, value)
    local list_path, label, field_s, is_kind = entry_by_field(path, value)
    if list_path then
        ---@cast label string given with list_path
        -- checked before anything is staged
        check_value(field_s, path, value)
        M.append(list_path, label)
        if not is_kind then M.set(path, value) end
        return
    end
    local setting_path, form_label, form_field_s, form_kind = form_by_field(path, value)
    if setting_path then
        ---@cast form_label string given with setting_path
        check_value(form_field_s, path, value)
        M.add_form(setting_path, form_label)
        if not form_kind then M.set(path, value) end
        return
    end
    local s = schema_at(path, true)
    check_value(s, path, value)
    local record = type(value) == 'table' and next(value) == nil and s.fields ~= nil or nil
    add {op = 'set', path = path, value = value, record = record}
end

--- Whether a setting with schema s can be removed: any can, a required
--- one to be given again before saving, but a field that says what kind
--- of entry it is in (a layer's type): the entry goes instead.
---@param s table
---@return boolean
function M.removable(s)
    return s == ANY or not (only_value(s) and s.required)
end

--- Stage removing the setting at path, as removable says it can be; an
--- entry of a list is taken out, and the ones after it move up.
---@param path string
function M.unset(path)
    local s = schema_at(path)
    if not M.removable(s) then
        fail.raise(path .. ' says what kind of entry it is in: remove the entry, and add one of another kind')
    end
    -- a table of several forms stays the one it is, as a UNIX socket does
    -- without its path
    local keys = path_keys(path)
    keys[#keys] = nil
    local holder, value = M.at(M.view().preview, keys)
    local form
    if holder and holder ~= ANY and holder.oneOf then
        local chosen = nav.choose(holder, value)
        form = chosen.fields and chosen.label
    end
    add {op = 'unset', path = path, form = form}
end

-- A new table of the form s: its required fields that only one value
-- fits, such as a layer's type, set to it, and the keys to write first
local function form_entry(s)
    local entry, order = {}, {}
    for name, field in pairs(s.fields or {}) do
        local only = only_value(field)
        if field.required and only then
            entry[name] = only
            table.insert(order, name)
        end
    end
    table.sort(order)
    return entry, order
end

--- Stage a setting, not set now, as the form named `label` of those it
--- can take, to be filled in: a table form with the fields that say
--- which form it is set, as a layer's type, and the rest to fill in, the
--- form kept with it until they show it; text needs its text, and goes
--- through set.
---@param path string
---@param label string
function M.add_form(path, label)
    local s = schema_at(path, true)
    if not s.oneOf then
        fail.raise(path .. ' has only one form')
    end
    if select(2, schema_at(path, true)) ~= nil then
        fail.raise(path .. ' is set: remove it first')
    end
    local form
    for _, alternative in ipairs(s.oneOf) do
        if alternative.label == label then form = alternative end
    end
    if not (form and form.fields) then
        fail.raise(string.format('%s has no form %s to add', path, label))
    end
    local entry, order = form_entry(form)
    add {op = 'set', path = path, value = entry, record = true, order = order, form = label}
end

--- Stage a table of settings, not set now, empty, to be filled in: what
--- it needs set is checked when saved, as a new entry's is.
---@param path string
function M.add_table(path)
    local s, value = schema_at(path, true)
    if not (s.type == 'table' and s.fields) then
        fail.raise(path .. ' is not a table of settings')
    end
    if value ~= nil then
        fail.raise(path .. ' is set')
    end
    add {op = 'set', path = path, value = {}, record = true}
end

--- The alternatives a list of tables at path can add, by label; {''}
--- for a list of one kind, and {} for a setting that isn't such a list.
---@param s table
---@return string[]
function M.addable(s)
    local elements = s.elements
    if not elements then return {} end
    if elements.fields then return {''} end
    local labels = {}
    for _, alternative in ipairs(elements.oneOf or {}) do
        if alternative.fields and alternative.label then table.insert(labels, alternative.label) end
    end
    return labels
end

-- A new entry of the alternative with this label
local function new_entry(elements, label)
    local s = elements
    for _, alternative in ipairs(elements.oneOf or {}) do
        if alternative.label == label then s = alternative end
    end
    return form_entry(s)
end

--- Stage a new entry at the end of the list of tables at path, of the
--- alternative named `label` ('' for a list of one kind).
---@param path string
---@param label string
function M.append(path, label)
    local s, list = schema_at(path)
    -- the file may have been given something else there since it loaded
    if list ~= nil and (type(list) ~= 'table' or next(list) ~= nil and #list == 0) then
        fail.raise(path .. ' is not a list')
    end
    local labels = M.addable(s)
    if not tablex.find(labels, label) then
        fail.raise(string.format('%s can take %s', path,
            #labels == 0 and 'no new entries' or 'new entries of ' .. table.concat(labels, ', ')))
    end
    local entry, order = new_entry(s.elements, label)
    add {op = 'append', path = path, value = entry, order = order}
end

--- Stage moving entry `from` of the list at path to be entry `to`, the
--- ones between moving over to make room.
---@param path string
---@param from integer
---@param to integer
function M.move(path, from, to)
    local s, list = schema_at(path)
    -- a setting that is a list in one of its forms, as a hide rule's nick
    if not nav.choose(s, list).elements then
        fail.raise(path .. ' is not a list')
    end
    local n = type(list) == 'table' and #list or 0
    for _, i in ipairs {from, to} do
        if math.type(i) ~= 'integer' or i < 1 or i > n then
            fail.raise(string.format('no entry %s in %s', tostring(i), path))
        end
    end
    if from == to then return end
    add {op = 'move', path = path, from = from, to = to}
end

--- Drop every staged change.
function M.discard()
    state().changes = {}
    changed()
end

---@return hub.ConfigChange[]
function M.changes()
    return state().changes
end

--- Why the last save failed, until the next change.
---@return string|nil
function M.error()
    return state().error
end

-- Replaying ===========================================================

-- Walk to the table holding the last of keys, as config.walk does,
-- making what is missing on the way and putting each table made in
-- `made`, so a later unset can take it away again. Keys go by position.
local function walk_making(raw, keys, path, made)
    local t = raw
    for i = 1, #keys - 1 do
        local key = keys[i]
        if t[key] == nil then
            t[key] = {}
            made[t[key]] = true
        elseif type(t[key]) ~= 'table' then
            fail.raise('a value that is not a table is in the way: ' .. path)
        end
        t = t[key]
    end
    return t, keys[#keys]
end

-- After an unset, take away the tables above it that it left empty, of
-- those a set made on its way: as if never made, so setting and unsetting
-- leaves no empty table behind, however each named the entries. Keys go
-- by position.
local function prune(raw, keys, made)
    local chain = {raw}
    for i = 1, #keys - 1 do
        local t = chain[i][keys[i]]
        if type(t) ~= 'table' then break end
        chain[i + 1] = t
    end
    for i = #chain, 2, -1 do
        local t = chain[i]
        if not (made[t] and next(t) == nil) then return end
        chain[i - 1][keys[i - 1]] = nil
    end
end

-- Do to a list's plain values' layouts, kept by place, what f does to
-- the list: f gets the layouts in a list, false where there is none
local function shift_items(list, f)
    local mt = getmetatable(list)
    local items = mt and mt.__toml and mt.__toml.items
    if not items then return end
    local n = 0
    for k in pairs(items) do if math.type(k) == 'integer' and k > n then n = k end end
    local places = {}
    for i = 1, math.max(n, #list + 1) do places[i] = items[i] or false end
    f(places)
    for k in pairs(items) do if math.type(k) == 'integer' then items[k] = nil end end
    for i, item in ipairs(places) do items[i] = item or nil end
end

--- Apply the staged changes, in order, to raw configuration.
---@param raw table
function M.replay(raw)
    -- the tables replay made, by identity
    local made = {}
    for _, change in ipairs(state().changes) do
        local path = change.path
        -- by position: a name means the entry it names now, before this change
        local keys = config.resolve(raw, config.path_keys(path, path), path)
        if change.op == 'set' then
            local parent, key = walk_making(raw, keys, path, made)
            local value = tablex.deepcopy(change.value)
            toml_layout.keep_comments(parent, key)
            parent[key] = change.record and toml_layout.table(value, change.order or {}) or value
            if change.form then nav.set_form(value, change.form) end
        elseif change.op == 'move' then
            local parent, key = config.walk(raw, keys, path, false)
            local list = parent and parent[key]
            if type(list) == 'table' and list[change.from] ~= nil and list[change.to] ~= nil then
                table.insert(list, change.to, table.remove(list, change.from))
                -- a plain value's comments and style go with it
                shift_items(list, function(places)
                    table.insert(places, change.to, table.remove(places, change.from))
                end)
            end
        elseif change.op == 'unset' then
            local parent, key = config.walk(raw, keys, path, false)
            if parent and math.type(key) == 'integer' and parent[key] ~= nil then
                table.remove(parent, key --[[@as integer]])
                shift_items(parent, function(places) table.remove(places, key --[[@as integer]]) end)
            elseif parent then
                toml_layout.keep_comments(parent, key)
                parent[key] = nil
                if change.form then nav.set_form(parent, change.form) end
            end
            prune(raw, keys, made)
        else
            local parent, key = walk_making(raw, keys, path, made)
            if parent[key] == nil then
                -- the list too, so removing what it holds takes it away
                parent[key] = {}
                made[parent[key]] = true
            end
            table.insert(parent[key], toml_layout.table(tablex.deepcopy(change.value), change.order))
        end
    end
end

-- Entries ===========================================================
--
-- An entry of a list keeps who it is as the changes move it, or take out
-- others before it: it is the table the file's entry was read as. So the
-- file and the changes are compared entry by entry, wherever each is.

-- The table of the file each table of the preview was read as
local origin <const> = setmetatable({}, {__mode = 'k'})

-- Pair each table of the preview, before replay, with the file's
-- table it was read as from the same text
local function read_as(base, preview)
    origin[preview] = base
    for k, v in pairs(preview) do
        if type(v) == 'table' and type(base[k]) == 'table' then read_as(base[k], v) end
    end
end

--- Which entry of the file's list a each entry of the changed list b is:
--- the one it was read as, else the one at its place when that is not
--- another's. match[j] is that entry's number in a; removed lists those
--- of a no entry of b is.
---@param a table|nil
---@param b table|nil
---@return table<integer, integer> match
---@return integer[] removed
function M.pair_entries(a, b)
    a, b = a or {}, b or {}
    local index = {}
    for i, entry in ipairs(a) do
        if type(entry) == 'table' then index[entry] = i end
    end
    local match, taken = {}, {}
    for j, entry in ipairs(b) do
        local i = type(entry) == 'table' and origin[entry] and index[origin[entry]]
        if i and not taken[i] then match[j], taken[i] = i, true end
    end
    -- set whole, an entry or the list it is in is read as nothing: it is
    -- the one at its place
    for j = 1, #b do
        if not match[j] and j <= #a and not taken[j] then match[j], taken[j] = j, true end
    end
    local removed = {}
    for i = 1, #a do
        if not taken[i] then removed[#removed + 1] = i end
    end
    return match, removed
end

--- The file, and with the changes applied, as view() gives them.
---@class hub.ConfigView
---@field file string|nil
---@field text string|nil
---@field base table|nil
---@field preview table|nil
---@field error string|nil why the changes can't be applied, or saved
---@field fault boolean|nil the error is a fault in the code, not the file's
---@field diff table|nil
---@field differences string[]|nil
---@field overrides {text: string, keys: (string|integer)[]}[]|nil

-- The file and the changes, read and replayed once per change
---@type hub.ConfigView|{key: string}
local cache = {}

--- Forget what view() read, so it reads the file again.
function M.refresh()
    cache = {}
end

--- The file as it is and with the changes applied, both read with their
--- layout, and why either couldn't be made: among the reasons, changes
--- staged on another file, or on this one before it changed. The file is
--- read each time; the rest is kept while the text, the changes and the
--- generation stay the same, or until refresh().
---@return hub.ConfigView
function M.view()
    local st = state()
    local cfg = HUB.state.config
    local filename = cfg and cfg.file
    if filename == nil or filename == '(provided)' then
        return {file = filename, error = 'the configuration was not read from a file'}
    end
    ---@cast cfg -nil it has the filename
    local text, read_err = config.loaded_text(cfg)
    if not text then
        return {file = filename, error = 'Failed to read configuration file: ' .. tostring(read_err)}
    end
    local key = string.format('%s|%d|%d', filename, st.version, HUB.current and HUB.current.id or 0)
    if cache.key == key and cache.text == text then return cache end
    cache = {key = key, file = filename, text = text}
    local base, err = mytoml.parse_toml(text, {layout = true})
    if not base then
        cache.error = filename .. ': ' .. tostring(err)
        return cache
    end
    cache.base = base
    if #st.changes > 0 and st.file ~= filename then
        cache.error = string.format('the staged changes are for %s, not %s: /config discard drops them',
            tostring(st.file), filename)
        return cache
    end
    if #st.changes > 0 and st.text ~= text then
        cache.error = filename .. ' changed since the changes were staged on it: /config discard drops them'
        return cache
    end
    local preview = assert(mytoml.parse_toml(text, {layout = true}))
    -- read from the same text, each table is the file's counterpart
    read_as(base, preview)
    -- each change fitted the file when it was staged, and the file is
    -- the same: a change that no longer fits is a fault in the code
    local ok, replay_err = pcall(M.replay, preview)
    if ok then
        cache.preview = preview
    else
        cache.error = tostring(replay_err)
        cache.fault = true
    end
    return cache
end

--- Save the changes into the file (config.save), and on success drop
--- them; the reload follows. A failure is kept for error() and raised.
function M.save()
    local st = state()
    if #st.changes == 0 then
        fail.raise('nothing to save')
    end
    local v = M.view()
    if not v.preview then
        st.error = v.error
        refuse(v)
    end
    -- config.save's refusals are failures, and the replay's faults errors
    local ok, err = pcall(config.save, M.replay, st.text)
    if not ok then
        st.error = tostring(err)
        error(err, 0)
    end
    st.changes = {}
    changed()
end

-- The schema of value[key] where s is value's, for differing: nil past
-- what the schema says
local function under(s, value, key)
    if s == nil then return nil end
    return (nav.descend(s, value, key))
end

-- The settings where a and b differ, as KEY.PATHs under prefix, where s
-- is their schema; a table that is only on one side differs in each of
-- its settings, or itself when it is empty, as a section or list entry
-- just added is
local differing

-- The settings where the lists a and b differ, entry by entry as
-- pair_entries pairs them, each named by its name or number in the list
-- it is in; and the list itself when the entries in both are in another
-- order
local function differing_entries(a, b, prefix, out, s, by)
    local function at(list, i) return prefix .. '.' .. tostring(schema.entry_key(list, by, i)) end
    local match, removed = M.pair_entries(a, b)
    local last, reordered = 0, false
    for j = 1, #b do
        local i = match[j]
        if i then
            if i < last then reordered = true end
            last = i
        end
        differing(i and a[i], b[j], at(b, j), out, under(s, b, j))
    end
    for _, i in ipairs(removed) do
        differing(a[i], nil, at(a, i), out, under(s, a, i))
    end
    if reordered then out[#out + 1] = prefix end
end

function differing(a, b, prefix, out, s)
    local one_side = (a == nil) ~= (b == nil)
    if one_side and (type(a) == 'table' or type(b) == 'table') then
        local t = a or b
        if next(t) == nil then
            out[#out + 1] = prefix or ''
            return out
        end
        a, b = a or {}, b or {}
    end
    local list = s and s ~= ANY and type(b) == 'table' and nav.choose(s, b)
    if prefix and list and list.elements and type(a) == 'table' then
        differing_entries(a, b, prefix, out, list, list.name_by)
    elseif type(a) == 'table' and type(b) == 'table' then
        local keys = {}
        for k in pairs(a) do keys[k] = true end
        for k in pairs(b) do keys[k] = true end
        for k in pairs(keys) do
            differing(a[k], b[k], prefix and prefix .. '.' .. tostring(k) or tostring(k), out,
                under(s, b[k] ~= nil and b or a, k))
        end
    elseif a ~= b then
        out[#out + 1] = prefix or ''
    end
    return out
end

--- The settings the staged changes make differ from the file, sorted:
--- changes that undo each other make none. Kept with the view.
---@return string[]
function M.differences()
    local v = M.view()
    if not (v.base and v.preview) then return {} end
    if not v.differences then
        local found, seen = {}, {}
        for _, path in ipairs(differing(v.base, v.preview, nil, {}, cschema.file)) do
            if not seen[path] then found[#found + 1], seen[path] = path, true end
        end
        table.sort(found)
        v.differences = found
    end
    return v.differences
end

-- Overrides ==========================================================
--
-- The command line's KEY.PATH=value overrides apply on top of the file at
-- every load, so a setting one covers loads as the override has it, not
-- as the file does. They are found in the file with the changes applied,
-- one after another as a load applies them, each by entry position: an
-- override names entries as they are once the ones before it apply.

-- Whether keys a start keys b, or are them
local function starts(a, b)
    if #a > #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

-- Each override with the keys it sets, by position in the preview with
-- the overrides before it applied; it and those after it left out at the
-- first that can't apply, which the save will refuse
local function override_keys(preview)
    local out = {}
    local raw = tablex.deepcopy(preview)
    for _, o in ipairs(argv.parse(HUB.boot and HUB.boot.args or {}).overrides) do
        local ok, keys = pcall(function()
            local keypath = o:match '^([^=]+)='
            local resolved = config.resolve(raw, config.path_keys(keypath, o), o)
            config.apply_override(raw, o)
            return resolved
        end)
        if not ok then break end
        out[#out + 1] = {text = o, keys = keys}
    end
    return out
end

--- The command-line overrides that cover the setting at path: `over`, one
--- that sets it or a table holding it, so what the file has there doesn't
--- load; and `under`, those that set something inside it. Empty when the
--- path can't be found in the file with the changes applied. `v` is
--- view(), when the caller has it.
---@param path string
---@param v hub.ConfigView|nil
---@return {over: string[], under: string[]}
function M.overrides(path, v)
    local result = {over = {}, under = {}}
    v = v or M.view()
    if not v.preview then return result end
    local ok, keys = pcall(function()
        return config.resolve(v.preview, config.path_keys(path, path), path)
    end)
    if not ok then return result end
    v.overrides = v.overrides or override_keys(v.preview)
    for _, o in ipairs(v.overrides) do
        if starts(o.keys, keys) then
            result.over[#result.over + 1] = o.text
        elseif starts(keys, o.keys) then
            result.under[#result.under + 1] = o.text
        end
    end
    return result
end

--- Drop the staged changes once together they change nothing, so there
--- is nothing to save or discard.
function M.settle()
    local st = state()
    local v = M.view()
    if #st.changes > 0 and v.base and v.preview and #M.differences() == 0 then
        st.changes = {}
        changed()
    end
end

-- Showing ============================================================

-- The lines of text
local function lines_of(text)
    local lines = {}
    for line in text:gmatch '([^\n]*)\n' do lines[#lines + 1] = line end
    return lines
end

-- What a secret's text is shown as: the same in both, or changed
local hidden_text <const> = '(hidden)'
local changed_text <const> = '(hidden, changed)'

-- A copy of t, with schema s, whose secrets' text is hidden: as
-- hidden_text where the file's counterpart of each table, file_of(t),
-- has the same text, else as changed_text. It keeps t's layout.
local function hiding(t, s, file_of)
    local out = setmetatable({}, getmetatable(t))
    local counterpart = file_of(t)
    for k, v in pairs(t) do
        local under_s = s and (nav.descend(s, t, k))
        if type(v) == 'table' then
            out[k] = hiding(v, under_s, file_of)
        elseif under_s and under_s.secret and type(v) == 'string' then
            out[k] = counterpart and counterpart[k] == v and hidden_text or changed_text
        else
            out[k] = v
        end
    end
    return out
end

--- What the changes do to the file, as lines of the file written both
--- ways, so only what changed differs: each {mark, line}, mark '+' for
--- added, '-' for removed and ' ' for the lines around a change, with
--- {'…'} between runs. A secret's text is hidden, saying whether the
--- changes change it. Nil and why when either can't be written. Kept with
--- the view.
---@return {[1]: string, [2]: string|nil}[]|nil
---@return string|nil
function M.diff()
    local v = M.view()
    if not (v.base and v.preview) then return nil, v.error end
    if v.diff then return v.diff end
    local before, err1 = mytoml.format_toml(hiding(v.base, cschema.file, function(t) return t end))
    local after, err2 = mytoml.format_toml(hiding(v.preview, cschema.file, function(t) return origin[t] end))
    if not (before and after) then return nil, err1 or err2 end
    local a, b = lines_of(before), lines_of(after)

    local all = diff.lines(a, b)

    -- the changes, with two lines around each
    local context <const> = 2
    local keep = {}
    for k, entry in ipairs(all) do
        if entry[1] ~= ' ' then
            for c = math.max(1, k - context), math.min(#all, k + context) do keep[c] = true end
        end
    end
    local out, gap = {}, false
    for k, entry in ipairs(all) do
        if keep[k] then
            if gap and #out > 0 then out[#out + 1] = {'…'} end
            out[#out + 1] = entry
            gap = false
        else
            gap = true
        end
    end
    v.diff = out
    return out
end

return M
