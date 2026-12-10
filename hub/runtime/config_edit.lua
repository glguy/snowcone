-- Changes to the configuration file, staged until saved: what /set,
-- /unset and the config pane make (commands/config.lua, ui/details/
-- config.lua).
--
-- A change names its setting by KEY.PATH, as a command-line override
-- does (config.path_keys): a network by its id, an entry of a list by its
-- number. Each is checked against the schema as it is staged, and the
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

local config  <const> = require 'hub.runtime.config'
local file    <const> = require 'pl.file'
local cschema <const> = require 'hub.runtime.config_schema'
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

--- How a list's entry is named in a KEY.PATH: by its `by` field (a
--- network's id) when that reads back as the same key, else by its
--- number i
---@param entry any
---@param by string|nil
---@param i integer
---@return string|integer
function M.entry_key(entry, by, i)
    local name = by and type(entry) == 'table' and entry[by]
    if type(name) == 'string' and name ~= '' and not name:find('.', 1, true) and tonumber(name) == nil then
        return name
    end
    return i
end

-- Schemas ============================================================

--- What an unregulated table (plugins.custom) holds: anything
M.ANY = {any = true}

--- The one value a field fits, as a layer's `type` has: its pattern is
--- ^word$. Nil for any other field.
---@param field table
---@return string|nil
function M.only_value(field)
    local only = field.type == 'string' and field.pattern and field.pattern:match '^%^([%w_.%-]+)%$$'
    if only and not only:find '%%' then return only end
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

-- The form each table add_form staged was added as, by the table replay
-- made of it: until filled in, it may not show which it is
local added_as <const> = setmetatable({}, {__mode = 'k'})

--- Of a oneOf's alternatives, the one value was added as, or the one it
--- takes, or else the table it is on its way to being, as a list entry
--- just added is; the oneOf itself when value is nil or fits none. Any
--- other schema is itself.
---@param s table
---@param value any
---@return table
function M.choose(s, value)
    if not s.oneOf or value == nil then return s end
    local label = type(value) == 'table' and added_as[value]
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

--- The schema of the setting at keys, and its value in raw, which may
--- be nil: nil for a setting the schema doesn't have, and then, when it
--- is because a value on the way fits none of its kinds, the number of
--- keys to it. Under an unregulated table it is M.ANY.
---@param raw table|nil
---@param keys (string|integer)[]
---@return table|nil
---@return any
function M.at(raw, keys)
    local s, value = cschema.file, raw
    for i, key in ipairs(keys) do
        if s == M.ANY then
            value = type(value) == 'table' and value[key] or nil
        else
            s = M.choose(s, value)
            if s.oneOf and value ~= nil then return nil, i - 1 end
            local inside = type(value) == 'table' and value or nil
            if s.fields then
                s = s.fields[key]
                value = inside and inside[key]
            elseif s.elements then
                if s.name_by and type(key) == 'string' then
                    local found
                    for _, element in ipairs(inside or {}) do
                        if type(element) == 'table' and element[s.name_by] == key then found = element end
                    end
                    value = found
                elseif math.type(key) == 'integer' then
                    value = inside and inside[key]
                else
                    return nil
                end
                s = s.elements
            elseif s.assocs then
                s = s.assocs
                value = inside and inside[key]
            elseif s.type == 'table' then
                s = M.ANY
                value = inside and inside[key]
            else
                return nil
            end
            if s == nil then return nil end
        end
    end
    return s, value
end

-- Refuse an entry of a list that isn't there: past the end, but for one
-- more at the end when `extend`
local function check_entries(preview, keys, path, extend)
    local t = preview
    for i, key in ipairs(keys) do
        -- what isn't there yet is empty
        if t == nil then t = {} end
        if type(t) ~= 'table' then return end
        if i == 2 and keys[1] == 'networks' and type(key) == 'string' then
            local _, resolved = config.walk(preview, {keys[1], key}, path, false)
            key = resolved
        elseif math.type(key) == 'integer' then
            local limit = #t + ((extend and i == #keys) and 1 or 0)
            if key < 1 or key > limit then
                error(string.format('no entry %d in %s', key, path), 0)
            end
        end
        t = t[key]
    end
end

-- The schema at a KEY.PATH, refusing one the schema doesn't have, or
-- staging on changes the file no longer fits
local function schema_at(path, extend)
    local keys = config.path_keys(path, path)
    local v = M.view()
    if #state().changes > 0 and v.error then error(v.error, 0) end
    local preview = v.preview
    if preview then
        -- a network that isn't there, or a value in the way
        config.walk(preview, keys, path, false)
        check_entries(preview, keys, path, extend)
    end
    local s, unfit = M.at(preview, keys)
    if s == nil and unfit then
        local where = table.concat(table.move(keys, 1, unfit, 1, {}), '.')
        error(string.format('%s fits none of its kinds: set it whole, or remove it', where), 0)
    elseif s == nil then
        error('no setting ' .. path, 0)
    end
    return s, keys
end

-- Staging ============================================================

--- Stage setting path to value, which must fit its schema.
---@param path string
---@param value any
function M.set(path, value)
    local s = schema_at(path, true)
    if s ~= M.ANY then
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
    if select(2, M.at(M.view().preview, config.path_keys(path, path))) ~= nil then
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
    local s = schema_at(path, true)
    if not (s.type == 'table' and s.fields) then
        error(path .. ' is not a table of settings', 0)
    end
    if select(2, M.at(M.view().preview, config.path_keys(path, path))) ~= nil then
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
    local s = schema_at(path)
    local _, list = M.at(M.view().preview, config.path_keys(path, path))
    -- a setting that is a list in one of its forms, as a hide rule's nick
    if not M.choose(s, list).elements then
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
            if change.form then added_as[value] = change.form end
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
    local ok, err = pcall(config.save, M.replay)
    if not ok then
        st.error = tostring(err)
        error(err, 0)
    end
    st.changes = {}
    changed()
end

-- The settings where a and b differ, as KEY.PATHs under prefix; a table
-- that is only on one side differs in each of its settings, or itself
-- when it is empty, as a section or list entry just added is
local function differing(a, b, prefix, out)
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
        for k in pairs(keys) do
            local name = k
            -- a network by its id, as paths name it
            if prefix == 'networks' and math.type(k) == 'integer' then
                local net = type(a[k]) == 'table' and a[k] or b[k]
                name = M.entry_key(net, 'id', k)
            end
            differing(a[k], b[k], prefix and prefix .. '.' .. tostring(name) or tostring(name), out)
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
        v.differences = differing(v.base, v.preview, nil, {})
        table.sort(v.differences)
    end
    return v.differences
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

-- Past this many lines added and removed, the diff shows the changed
-- part whole: the search costs time and memory with the square of it
local MAX_EDITS <const> = 500

-- The fewest lines removed from a[lo..n] and added from b[lo..m] that
-- turn one into the other, by Myers' algorithm: each {mark, line} in
-- order, mark ' ' for a line kept. Nil past max edits.
local function shortest_edit(a, b, lo, n, m, max)
    local na, nb = n - lo + 1, m - lo + 1
    local trace = {}
    local V = {[1] = 0}
    local found
    for d = 0, math.min(max, na + nb) do
        local Vd = {}
        for k = -d, d, 2 do
            local x
            if k == -d or (k ~= d and V[k - 1] < V[k + 1]) then
                x = V[k + 1] -- down: a line of b added
            else
                x = V[k - 1] + 1 -- right: a line of a removed
            end
            local y = x - k
            while x < na and y < nb and a[lo + x] == b[lo + y] do x, y = x + 1, y + 1 end
            Vd[k] = x
            if x >= na and y >= nb then found = d break end
        end
        trace[d] = Vd
        V = Vd
        if found then break end
    end
    if not found then return nil end

    -- back from the end, along the path that got there
    local out = {}
    local x, y = na, nb
    for d = found, 1, -1 do
        local prev = trace[d - 1]
        local k = x - y
        local pk
        if k == -d or (k ~= d and prev[k - 1] < prev[k + 1]) then pk = k + 1 else pk = k - 1 end
        local px = prev[pk]
        local py = px - pk
        while x > px and y > py do
            out[#out + 1] = {' ', a[lo + x - 1]}
            x, y = x - 1, y - 1
        end
        if pk == k + 1 then
            out[#out + 1] = {'+', b[lo + y - 1]}
        else
            out[#out + 1] = {'-', a[lo + x - 1]}
        end
        x, y = px, py
    end
    while x > 0 do
        out[#out + 1] = {' ', a[lo + x - 1]}
        x = x - 1
    end
    -- reversed into order
    for i = 1, #out // 2 do out[i], out[#out + 1 - i] = out[#out + 1 - i], out[i] end
    return out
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

    -- the lines alike at the start and the end are alike: the search is
    -- only for what is between
    local first = 0
    while first < #a and first < #b and a[first + 1] == b[first + 1] do first = first + 1 end
    local last = 0
    while last < #a - first and last < #b - first and a[#a - last] == b[#b - last] do last = last + 1 end
    local n, m = #a - last, #b - last

    local all = {}
    for k = 1, first do all[k] = {' ', a[k]} end
    local between = shortest_edit(a, b, first + 1, n, m, MAX_EDITS)
    if between then
        -- in each run of changes, what goes before what comes in its place
        local k = 1
        while k <= #between do
            if between[k][1] == ' ' then
                all[#all + 1] = between[k]
                k = k + 1
            else
                local run_end = k
                while run_end + 1 <= #between and between[run_end + 1][1] ~= ' ' do run_end = run_end + 1 end
                for _, mark in ipairs {'-', '+'} do
                    for r = k, run_end do
                        if between[r][1] == mark then all[#all + 1] = between[r] end
                    end
                end
                k = run_end + 1
            end
        end
    else
        -- too changed to say line by line: all of it went, all of it came
        for k = first + 1, n do all[#all + 1] = {'-', a[k]} end
        for k = first + 1, m do all[#all + 1] = {'+', b[k]} end
    end
    for k = #a - last + 1, #a do all[#all + 1] = {' ', a[k]} end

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
