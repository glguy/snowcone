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
-- load while hub runs with them.

local config  <const> = require 'hub.runtime.config'
local cmdline <const> = require 'hub.runtime.cmdline'
local diff    <const> = require 'hub.lib.diff'
local file    <const> = require 'pl.file'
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
---@field form string|nil for set, the label of the form the new table is,
--- which an empty one can't show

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
        s, value, unfit = nav.descend(s, value, key)
        if s == nil then return nil, unfit and i - 1 or nil end
    end
    return s, value
end

--- Where a change to the setting at path goes in raw, the file with the
--- changes applied: its schema and value, and whether a secret is on the
--- way to it. Raises, saying why, for a setting the schema doesn't have,
--- one under a value that fits none of its kinds or isn't a table, and an
--- entry of a list that isn't there; with `extend`, the last key may be
--- one more entry at the end, to add. Tab offers what this takes.
---@param raw table|nil
---@param path string
---@param extend boolean|nil
---@return table schema
---@return any value
---@return boolean secret
function M.target(raw, path, extend)
    -- named as given, for errors; entries' names checked and turned to
    -- their numbers, to find them by
    local named = config.path_keys(path, path)
    local keys = raw and config.resolve(raw, named, path) or named
    local s, value, secret = cschema.file, raw, false
    for i, key in ipairs(keys) do
        if value ~= nil and type(value) ~= 'table' then
            error('a value that is not a table is in the way: ' .. path, 0)
        end
        -- an entry by its number: one that is there, or the next to add
        local container = s ~= ANY and nav.choose(s, value)
        if math.type(key) == 'integer' and (s == ANY or container.elements) then
            local limit = (value and #value or 0) + ((extend and i == #keys) and 1 or 0)
            if key < 1 or key > limit then
                error(string.format('no entry %d in %s', key, path), 0)
            end
        end
        local unfit
        s, value, unfit = nav.descend(s, value, key)
        if s == nil and unfit then
            local where = table.concat(table.move(named, 1, i - 1, 1, {}), '.')
            error(string.format('%s fits none of its kinds: set it whole, or remove it', where), 0)
        elseif s == nil then
            error('no setting ' .. path, 0)
        end
        secret = secret or s.secret == true
    end
    return s, value, secret
end

-- Where a change to path goes in the file with the changes applied, as
-- target says; none can be staged on changes the file no longer fits
local function schema_at(path, extend)
    local v = M.view()
    if not v.preview then error(v.error, 0) end
    return M.target(v.preview, path, extend)
end

-- Staging ============================================================

--- Stage setting path to value, which must fit its schema.
---@param path string
---@param value any
function M.set(path, value)
    local s = schema_at(path, true)
    if s ~= ANY then
        local ok, err = pcall(schema.check, s, value, {path})
        if not ok then error(err, 0) end
    end
    local record = type(value) == 'table' and next(value) == nil and s.fields ~= nil or nil
    add {op = 'set', path = path, value = value, record = record}
end

--- Stage removing the setting at path; an entry of a list is taken out,
--- and the ones after it move up. A required setting can go, to be given
--- again in another form before saving, but not a field that says what
--- kind of entry it is in (a layer's type): the entry goes instead.
---@param path string
function M.unset(path)
    local s = schema_at(path)
    if only_value(s) and s.required then
        error(path .. ' says what kind of entry it is in: remove the entry, and add one of another kind', 0)
    end
    add {op = 'unset', path = path}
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
        error(path .. ' has only one form', 0)
    end
    if select(2, schema_at(path, true)) ~= nil then
        error(path .. ' is set: remove it first', 0)
    end
    local form
    for _, alternative in ipairs(s.oneOf) do
        if alternative.label == label then form = alternative end
    end
    if not (form and form.fields) then
        error(string.format('%s has no form %s to add', path, label), 0)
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
        error(path .. ' is not a table of settings', 0)
    end
    if value ~= nil then
        error(path .. ' is set', 0)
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
    local s = schema_at(path)
    local labels = M.addable(s)
    if not tablex.find(labels, label) then
        error(string.format('%s can take %s', path,
            #labels == 0 and 'no new entries' or 'new entries of ' .. table.concat(labels, ', ')), 0)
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
        error(path .. ' is not a list', 0)
    end
    local n = type(list) == 'table' and #list or 0
    for _, i in ipairs {from, to} do
        if math.type(i) ~= 'integer' or i < 1 or i > n then
            error(string.format('no entry %s in %s', tostring(i), path), 0)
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

-- The tables on the way to keys that walking there would make, so a
-- later unset can take them away again
local function made_on_the_way(raw, keys, path, made)
    for i = 1, #keys - 1 do
        local parent, key = config.walk(raw, table.move(keys, 1, i, 1, {}), path, false)
        if parent == nil or parent[key] == nil then
            -- this and everything after it is made
            for j = i, #keys - 1 do made[table.concat(table.move(keys, 1, j, 1, {}), '\0')] = true end
            return
        end
    end
end

-- After an unset, take away the tables above it that it left empty, of
-- those a set made on its way: as if never made, so setting and unsetting
-- leaves no empty table behind
local function prune(raw, keys, path, made)
    for i = #keys - 1, 1, -1 do
        local prefix = table.move(keys, 1, i, 1, {})
        if not made[table.concat(prefix, '\0')] then return end
        local parent, key = config.walk(raw, prefix, path, false)
        local t = parent and parent[key]
        if not (type(t) == 'table' and next(t) == nil) then return end
        parent[key] = nil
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
    local made = {}
    for _, change in ipairs(state().changes) do
        local path = change.path
        local keys = config.path_keys(path, path)
        if change.op == 'set' then
            made_on_the_way(raw, keys, path, made)
            local parent, key = config.walk(raw, keys, path, true)
            ---@cast parent -nil made when missing
            local value = tablex.deepcopy(change.value)
            toml_layout.keep_comments(parent, key)
            parent[key] = change.record and toml_layout.table(value, change.order or {}) or value
            if change.form then nav.added_as(value, change.form) end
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
            end
            prune(raw, keys, path, made)
        else
            made_on_the_way(raw, keys, path, made)
            local parent, key = config.walk(raw, keys, path, true)
            ---@cast parent -nil made when missing
            if parent[key] == nil then
                -- the list too, so removing what it holds takes it away
                made[table.concat(keys, '\0')] = true
                parent[key] = {}
            end
            table.insert(parent[key], toml_layout.table(tablex.deepcopy(change.value), change.order))
        end
    end
end

--- The file, and with the changes applied, as view() gives them.
---@class hub.ConfigView
---@field file string|nil
---@field text string|nil
---@field base table|nil
---@field preview table|nil
---@field error string|nil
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
    local text = file.read(filename)
    if not text then
        return {file = filename, error = 'Failed to read configuration file: ' .. filename}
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
    local ok, replay_err = pcall(M.replay, preview)
    if ok then
        cache.preview = preview
    else
        cache.error = tostring(replay_err)
    end
    return cache
end

--- Save the changes into the file (config.save), and on success drop
--- them; the reload follows. A failure is kept for error() and raised.
function M.save()
    local st = state()
    if #st.changes == 0 then
        error('nothing to save', 0)
    end
    local v = M.view()
    if not v.preview then
        st.error = v.error
        error(v.error, 0)
    end
    local ok, err = pcall(config.save, M.replay, true)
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
local function differing(a, b, prefix, out, s)
    local one_side = (a == nil) ~= (b == nil)
    if one_side and (type(a) == 'table' or type(b) == 'table') then
        local t = a or b
        if next(t) == nil then
            out[#out + 1] = prefix or ''
            return out
        end
        a, b = a or {}, b or {}
    end
    if type(a) == 'table' and type(b) == 'table' then
        local keys = {}
        for k in pairs(a) do keys[k] = true end
        for k in pairs(b) do keys[k] = true end
        local list = s and s ~= ANY and nav.choose(s, b)
        local by = list and list.name_by
        for k in pairs(keys) do
            local name = k
            -- an entry by its name, as paths in the changed file name it
            if by and math.type(k) == 'integer' then
                name = schema.entry_key(b[k] ~= nil and b or a, by, k)
            end
            differing(a[k], b[k], prefix and prefix .. '.' .. tostring(name) or tostring(name), out,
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
        v.differences = differing(v.base, v.preview, nil, {}, cschema.file)
        table.sort(v.differences)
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
    for _, o in ipairs(cmdline.parse(HUB.boot and HUB.boot.args or {}).overrides) do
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

--- What the changes do to the file, as lines of the file written both
--- ways, so only what changed differs: each {mark, line}, mark '+' for
--- added, '-' for removed and ' ' for the lines around a change, with
--- {'…'} between runs. Nil and why when either can't be written. Kept
--- with the view.
---@return {[1]: string, [2]: string|nil}[]|nil
---@return string|nil
function M.diff()
    local v = M.view()
    if not (v.base and v.preview) then return nil, v.error end
    if v.diff then return v.diff end
    local before, err1 = mytoml.format_toml(v.base)
    local after, err2 = mytoml.format_toml(v.preview)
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
