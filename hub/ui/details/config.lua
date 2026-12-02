-- The configuration file in the detail pane (/config), as the schema
-- (runtime/config_schema.lua) reads it, with the changes staged by /set,
-- /unset and the pane's own controls (runtime/config_edit.lua) applied.
--
-- The header names the file and has [save], [discard], [tree|diff] and
-- [?]; save and discard are disabled while nothing is staged, and the
-- last save's error shows under them. A setting changed by what is staged
-- has its name in yellow.
--
-- Each table of settings is one row, ▸ before its name to open it (▾),
-- the marker hung in the indent so names line up; inside, the
-- file's settings in its order, then those the schema has that the file
-- doesn't, muted, with their default. A setting's controls:
--   true or false, or one of a few words   the choices, the one in effect lit
--   anything else                          [edit]: /set KEY.PATH=value in
--                                          the input line, to change and run
--   a secret                               not set, a +form for each form;
--                                          set, its form: text with [edit],
--                                          a table form with its own
--                                          settings under it. Another form
--                                          is x, then +form.
--   several forms that are tables          not set, a +form for each; set,
--                                          its form's settings, and x
--   a field only one value fits            its value, as a layer's type:
--                                          another kind is another entry
--   a list of values                       each on its row, with [edit],
--                                          ↑, ↓ and x, and [+add] for /set
--                                          of one more in the input line
--   a list of tables                       each entry, ↑ and ↓ to move it,
--                                          x to remove it, and a
--                                          [+kind] for each kind it takes
--   an optional setting that is set,       x, to unset it
--   or a required one with several forms
-- A required setting that isn't set reads `required`, in red.
-- What [add] or +kind adds starts open, to be filled in. [?] shows each
-- setting's doc under it. diff shows the lines of the file the staged
-- changes alter.

local cschema     <const> = require 'hub.runtime.config_schema'
local config_edit <const> = require 'hub.runtime.config_edit'
local control     <const> = require 'hub.ui.control'
local draw        <const> = require 'hub.ui.draw'
local editor      <const> = require 'hub.ui.editor'
local log         <const> = require 'hub.runtime.log'
local scrub       <const> = require 'hub.lib.scrub'
local tablex      <const> = require 'pl.tablex'

local M = {kind = 'config', wide = true}

-- Cells of a value shown before it is cut
local value_cells <const> = 60

local function width(text)
    return utf8.len(text) or #text
end

local function cut(text, n)
    if width(text) <= n then return text end
    return text:sub(1, (utf8.offset(text, n) or #text + 1) - 1) .. '…'
end

-- A key as TOML writes it: bare when it can be
local function key_literal(k)
    if type(k) == 'string' and k:match '^[%w_-]+$' then return k end
    local out = mytoml.format_toml {[tostring(k)] = true}
    return out and out:match '^(.-) = true\n$' or tostring(k)
end

--- A value as TOML writes it on one line, for /set: a table inline
---@param v any
---@return string
local function literal(v)
    if type(v) ~= 'table' then
        local out = mytoml.format_toml {v = v}
        return out and out:match '^v = (.-)\n$' or tostring(v)
    end
    if next(v) == nil or #v > 0 then
        local parts = {}
        for i = 1, #v do parts[i] = literal(v[i]) end
        return '[' .. table.concat(parts, ', ') .. ']'
    end
    local keys = tablex.keys(v)
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for i, k in ipairs(keys) do parts[i] = key_literal(k) .. ' = ' .. literal(v[k]) end
    return '{' .. table.concat(parts, ', ') .. '}'
end

local function path_text(keys)
    local parts = {}
    for i, k in ipairs(keys) do parts[i] = tostring(k) end
    return table.concat(parts, '.')
end

local function append(keys, key)
    local copy = tablex.copy(keys)
    copy[#copy + 1] = key
    return copy
end

-- Put /set path=text in the input line, to change and run; not while a
-- prompt holds the line
local function prefill(path, text)
    if control.current_prompt() then return end
    local ed = control.editor()
    editor.reset(ed)
    editor.insert(ed, 'set ' .. path .. '=' .. text)
    control.set_input_mode 'command'
end

-- Keep what is open under the list at path with its entries as they
-- move: renumber(i) is the number entry i has after, nil for one gone
local function renumber_open(vs, path, renumber)
    local prefix = path .. '.'
    local moved = {}
    for key, on in pairs(vs.open) do
        if key:sub(1, #prefix) == prefix then
            local n, rest = key:sub(#prefix + 1):match '^(%d+)(.*)$'
            if n and (rest == '' or rest:sub(1, 1) == '.') then
                vs.open[key] = nil
                local to = renumber(tonumber(n))
                if to then moved[prefix .. to .. rest] = on end
            end
        end
    end
    for key, on in pairs(moved) do vs.open[key] = on end
end

-- The numbers entries have after entry `from` moves to `to`
local function moving(from, to)
    return function(k)
        if k == from then return to end
        if from < to and k > from and k <= to then return k - 1 end
        if from > to and k >= to and k < from then return k + 1 end
        return k
    end
end

-- The numbers entries have after entry i goes
local function removing(i)
    return function(k)
        if k == i then return nil end
        return k > i and k - 1 or k
    end
end

-- Run a staging function, logging what it refuses; whether it staged
local function stage(f, ...)
    local ok, err = pcall(f, ...)
    if not ok then log.add('error', 'config: %s', err) end
    return ok
end

local function changed(v, base)
    if type(v) == 'table' and type(base) == 'table' then
        return not tablex.deepcompare(v, base, true)
    end
    return v ~= base
end

-- The keys of a table of settings to show: the file's, in its order,
-- then the schema's others, sorted
local function field_names(s, value)
    local names, seen = {}, {}
    local mt = type(value) == 'table' and getmetatable(value)
    local layout = mt and mt.__toml
    for _, k in ipairs(layout and layout.order or {}) do
        if s.fields[k] and value[k] ~= nil and not seen[k] then
            names[#names + 1], seen[k] = k, true
        end
    end
    local rest = {}
    for k in pairs(s.fields) do
        if not seen[k] then rest[#rest + 1] = k end
    end
    table.sort(rest, function(a, b)
        -- what is set before what isn't
        local sa, sb = type(value) == 'table' and value[a] ~= nil, type(value) == 'table' and value[b] ~= nil
        if sa ~= sb then return sa end
        return a < b
    end)
    table.move(rest, 1, #rest, #names + 1, names)
    return names
end

-- What names an entry of a list in its row
local function entry_title(entry, s)
    if type(entry) ~= 'table' then return literal(entry) end
    for _, k in ipairs {'id', 'name', 'pattern', 'type', 'mechanism', 'nick', 'buffer'} do
        local v = entry[k]
        if type(v) == 'string' then
            return (s and s.label and s.label ~= v and s.label .. ' ' or '') .. v
        elseif type(v) == 'table' and k ~= 'type' then
            return literal(v)
        end
    end
    return s and s.label or ''
end

local render_record

-- Whether a setting can be text, so an empty one starts as ''
local function takes_text(s)
    if s.type == 'string' then return true end
    for _, alternative in ipairs(s.oneOf or {}) do
        if alternative.type == 'string' then return true end
    end
    return false
end

-- A setting's name at its indent, in yellow when changed, cyan when set
-- and muted when not; one that folds what is under it has its ▸ or ▾ in
-- the two columns before the name
local function name_cell(ctx, win, name, is_changed, indent, set, fold)
    if is_changed then draw.yellow(win) elseif set then draw.cyan(win) else draw.muted(win) end
    if fold then
        win:waddstr(string.rep(' ', indent - 2))
        ctx.add_disclosure(win, fold.open, scrub(tostring(name)), fold.action)
    else
        win:waddstr(string.rep(' ', indent), scrub(tostring(name)))
    end
    draw.normal(win)
    win:waddstr ' '
end

-- A list whose values are each on a row, to edit, move and remove
local function value_list(s)
    return s.type == 'table' and s.elements and not s.elements.fields
        and not s.elements.oneOf and s.elements.type ~= 'table'
end

local function muted(win, text)
    draw.muted(win)
    win:waddstr(text)
    draw.normal(win)
end

local function doc_line(ctx, win, s, indent)
    if ctx.vs.docs and s and s.doc then
        muted(win, string.rep(' ', indent + 4) .. s.doc .. '\n')
    end
end

local function gap(ctx, win)
    ctx.chip_gap(win)
end

-- One setting's row, and when it is an open table, the rows inside it
local function setting(ctx, win, s, name, v, base, keys, indent, required)
    local vs = ctx.vs
    local path = path_text(keys)
    local chosen = config_edit.choose(s, v)
    local is_changed = changed(v, base)
    local open = vs.open[path]
    -- a table there is opens and folds its rows under it
    local fold
    if v ~= nil and not s.secret and chosen.type == 'table'
        and (chosen.fields or #config_edit.addable(chosen) > 0 or value_list(chosen)) then
        fold = {open = open, action = function() vs.open[path] = not open or nil end}
    end
    name_cell(ctx, win, name, is_changed, indent, v ~= nil, fold)

    -- x for what may go: a required setting with several forms too, to
    -- be added again in another before the file loads; after a gap unless
    -- it is first after the name
    local function unset_chip(first)
        if v ~= nil and (not required or s.oneOf) then
            if not first then gap(ctx, win) end
            ctx.add_chip(win, 'x', function() stage(config_edit.unset, path) end, 'danger')
        end
    end

    if s.secret then
        local form = config_edit.choose(s, v)
        if v == nil then
            -- its form chosen as it is added; another form is x, then add
            if required then
                draw.red(win)
                win:waddstr 'required '
                draw.normal(win)
            end
            for j, label in ipairs(config_edit.forms(s)) do
                if j > 1 then gap(ctx, win) end
                ctx.add_chip(win, '+' .. label, function()
                    if label == 'text' then
                        prefill(path, "''")
                    else
                        stage(config_edit.add_form, path, label)
                    end
                end, 'accent')
            end
        else
            draw.blue(win)
            win:waddstr(form.label or '?')
            draw.normal(win)
            if type(v) == 'string' then
                win:waddstr ' '
                draw.green(win)
                win:waddstr(scrub(cut(literal(v), value_cells)))
                draw.normal(win)
                win:waddstr ' '
                ctx.add_chip(win, 'edit', function() prefill(path, literal(v)) end)
            end
            unset_chip()
        end
        win:waddstr '\n'
        doc_line(ctx, win, s, indent)
        -- a form that is a table shows its own settings
        if type(v) == 'table' and form.fields then
            render_record(ctx, win, form, v, type(base) == 'table' and base or nil, keys, indent + 2)
        end
        return
    end

    -- not set, with forms that are tables, as a socket: a +form for each,
    -- the one chosen added open, to fill in
    if v == nil and s.oneOf then
        local labels = {}
        for _, alternative in ipairs(s.oneOf) do
            if alternative.fields and alternative.label then labels[#labels + 1] = alternative.label end
        end
        if #labels > 0 then
            if required then
                draw.red(win)
                win:waddstr 'required '
                draw.normal(win)
            end
            for j, label in ipairs(labels) do
                if j > 1 then gap(ctx, win) end
                ctx.add_chip(win, '+' .. label, function()
                    if stage(config_edit.add_form, path, label) then vs.open[path] = true end
                end, 'accent')
            end
            win:waddstr '\n'
            doc_line(ctx, win, s, indent)
            return
        end
    end

    -- a choice only when every value it can take is one of them: of a
    -- setting with several forms, as a buffer's label, not all would load
    if not s.oneOf and (chosen.type == 'boolean' or (chosen.type == 'string' and chosen.values)) then
        local choices = chosen.type == 'boolean' and {true, false} or tablex.keys(chosen.values)
        if chosen.type ~= 'boolean' then table.sort(choices) end
        local effective = v
        if effective == nil then effective = s.default end
        local segments = {}
        for _, c in ipairs(choices) do
            segments[#segments + 1] = {
                label = tostring(c), on = effective == c,
                action = function() if v ~= c then stage(config_edit.set, path, c) end end,
            }
        end
        ctx.add_segments(win, segments)
        if v == nil and s.default ~= nil then muted(win, ' default') end
        unset_chip()
        win:waddstr '\n'
        doc_line(ctx, win, s, indent)
        return
    end

    if chosen.type == 'table' and chosen.fields then
        if v == nil then
            if required then
                draw.red(win)
                win:waddstr 'required '
                draw.normal(win)
            else
                muted(win, '- ')
            end
            -- open, as it is there to fill in
            ctx.add_chip(win, 'add', function()
                if stage(config_edit.add_table, path) then vs.open[path] = true end
            end)
        elseif s.oneOf then
            -- which of its forms it is, as a socket's
            draw.blue(win)
            win:waddstr(chosen.label or '?')
            draw.normal(win)
        end
        unset_chip(v ~= nil and not s.oneOf)
        win:waddstr '\n'
        doc_line(ctx, win, s, indent)
        if open and type(v) == 'table' then
            render_record(ctx, win, chosen, v, base, keys, indent + 2)
        end
        return
    end

    local addable = config_edit.addable(chosen)

    -- each kind it takes, to add the first entry
    local function add_chips(at_indent, n)
        win:waddstr(string.rep(' ', at_indent))
        for j, label in ipairs(addable) do
            if j > 1 then gap(ctx, win) end
            ctx.add_chip(win, label == '' and '+add' or '+' .. label, function()
                -- the list and the new entry open, to fill it in
                if stage(config_edit.append, path, label) then
                    vs.open[path] = true
                    vs.open[path_text(append(keys, n + 1))] = true
                end
            end, 'accent')
        end
        win:waddstr '\n'
    end

    if chosen.type == 'table' and #addable > 0 and v == nil then
        -- not there is not the same as empty
        muted(win, 'not set')
        add_chips(1, 0)
        doc_line(ctx, win, s, indent)
        return
    end
    if chosen.type == 'table' and #addable > 0 then
        local list = type(v) == 'table' and v or {}
        draw.blue(win)
        win:waddstr(string.format('%d %s', #list, #list == 1 and 'entry' or 'entries'))
        draw.normal(win)
        unset_chip()
        win:waddstr '\n'
        doc_line(ctx, win, s, indent)
        if not open then return end
        local elements = chosen.elements
        local by = chosen.name_by
        for i, entry in ipairs(list) do
            local key = config_edit.entry_key(entry, by, i)
            local entry_keys = append(keys, key)
            local entry_path = path_text(entry_keys)
            local alternative = config_edit.choose(elements, entry)
            local base_entry = type(base) == 'table' and base[i] or nil
            -- open by its name, or by its number, which a new entry has
            -- before it is named
            local number_path = path_text(append(keys, i))
            local entry_open = vs.open[entry_path] or vs.open[number_path]
            -- its marker hung before it, as a setting's is
            win:waddstr(string.rep(' ', indent))
            if changed(entry, base_entry) then draw.yellow(win) end
            ctx.add_disclosure(win, entry_open, scrub(cut(i .. ' ' .. entry_title(entry, alternative), value_cells)),
                function()
                    -- a named one is kept open by name from now on
                    if number_path ~= entry_path then vs.open[number_path] = nil end
                    vs.open[entry_path] = not entry_open or nil
                end)
            draw.normal(win)
            win:waddstr ' '
            -- by number: after one is removed the rest move up
            -- up and down a place, its open state going with it
            local function move(to)
                if stage(config_edit.move, path, i, to) then renumber_open(vs, path, moving(i, to)) end
            end
            ctx.add_chip(win, '↑', function() move(i - 1) end, i > 1 and 'neutral' or 'disabled')
            gap(ctx, win)
            ctx.add_chip(win, '↓', function() move(i + 1) end, i < #list and 'neutral' or 'disabled')
            gap(ctx, win)
            ctx.add_chip(win, 'x', function()
                if stage(config_edit.unset, path_text(append(keys, i))) then renumber_open(vs, path, removing(i)) end
            end, 'danger')
            win:waddstr '\n'
            if entry_open and alternative.fields then
                render_record(ctx, win, alternative, entry, base_entry, entry_keys, indent + 4)
            end
        end
        add_chips(indent + 2, #list)
        return
    end

    -- a list of values, each on its row, to change, move and remove,
    -- and one more added through the input line
    if value_list(chosen) then
        local function add_chip()
            ctx.add_chip(win, '+add', function()
                vs.open[path] = true
                prefill(path_text(append(keys, type(v) == 'table' and #v + 1 or 1)),
                    takes_text(chosen.elements) and "''" or '')
            end, 'accent')
        end
        if v == nil then
            -- not there is not the same as empty: features left out are all
            muted(win, 'not set ')
            add_chip()
            win:waddstr '\n'
            doc_line(ctx, win, s, indent)
            return
        end
        local list = v
        draw.blue(win)
        win:waddstr(string.format('%d %s', #list, #list == 1 and 'entry' or 'entries'))
        draw.normal(win)
        unset_chip()
        win:waddstr '\n'
        doc_line(ctx, win, s, indent)
        if not open then return end
        for i, item in ipairs(list) do
            local item_path = path_text(append(keys, i))
            win:waddstr(string.rep(' ', indent + 2))
            if changed(item, type(base) == 'table' and base[i] or nil) then draw.yellow(win) else draw.green(win) end
            win:waddstr(scrub(cut(i .. ' ' .. literal(item), value_cells)))
            draw.normal(win)
            win:waddstr ' '
            ctx.add_chip(win, 'edit', function() prefill(item_path, literal(item)) end)
            gap(ctx, win)
            ctx.add_chip(win, '↑', function() stage(config_edit.move, path, i, i - 1) end,
                i > 1 and 'neutral' or 'disabled')
            gap(ctx, win)
            ctx.add_chip(win, '↓', function() stage(config_edit.move, path, i, i + 1) end,
                i < #list and 'neutral' or 'disabled')
            gap(ctx, win)
            ctx.add_chip(win, 'x', function() stage(config_edit.unset, item_path) end, 'danger')
            win:waddstr '\n'
        end
        win:waddstr(string.rep(' ', indent + 2))
        add_chip()
        win:waddstr '\n'
        return
    end

    -- a field only one value fits says what kind its entry is, chosen as
    -- the entry was added: nothing to change
    if config_edit.only_value(s) and v ~= nil then
        draw.blue(win)
        win:waddstr(scrub(literal(v)))
        draw.normal(win)
        win:waddstr '\n'
        doc_line(ctx, win, s, indent)
        return
    end

    -- a value to type: shown as TOML writes it
    if v ~= nil then
        draw.green(win)
        win:waddstr(scrub(cut(literal(v), value_cells)))
        draw.normal(win)
    elseif s.default ~= nil then
        muted(win, scrub(literal(s.default)) .. ' default')
    elseif required then
        draw.red(win)
        win:waddstr 'required'
        draw.normal(win)
    else
        muted(win, '-')
    end
    win:waddstr ' '
    ctx.add_chip(win, 'edit', function()
        local current = v
        if current == nil then current = s.default end
        prefill(path, current == nil and (takes_text(s) and "''" or '') or literal(current))
    end)
    unset_chip()
    win:waddstr '\n'
    doc_line(ctx, win, s, indent)
end

-- The settings of a table, by its schema
function render_record(ctx, win, s, value, base, keys, indent)
    for _, name in ipairs(field_names(s, value)) do
        local field = s.fields[name]
        setting(ctx, win, field, name, value and value[name], type(base) == 'table' and base[name] or nil,
            append(keys, name), indent, field.required)
    end
end

local function header(ctx, win, v)
    local vs = ctx.vs
    local n = #config_edit.changes()
    local differences = #config_edit.differences()
    draw.bold(win)
    win:waddstr 'config '
    draw.bold_(win)
    win:waddstr(scrub(v.file or '-'))
    win:waddstr '  '
    ctx.add_chip(win, 'save', function()
        local ok = pcall(config_edit.save)
        if ok then log.add('config', 'saved into %s; reloading', v.file) end
    end, n > 0 and 'ok' or 'disabled')
    gap(ctx, win)
    ctx.add_chip(win, 'discard', function() config_edit.discard() end, n > 0 and 'danger' or 'disabled')
    gap(ctx, win)
    ctx.add_segments(win, {
        {label = 'tree', on = not vs.diff, action = function() vs.diff = nil end},
        {label = 'diff', on = vs.diff == true, action = function() vs.diff = true end},
    })
    gap(ctx, win)
    ctx.add_chip(win, '?', function() vs.docs = not vs.docs or nil end, vs.docs and 'accent' or 'neutral')
    win:waddstr '\n'
    draw.blue(win)
    -- what the changes come to, however many steps they took
    win:waddstr(differences == 0 and 'nothing changed'
        or string.format('%d %s changed', differences, differences == 1 and 'setting' or 'settings'))
    draw.normal(win)
    win:waddstr '\n'
    local err = config_edit.error() or v.error
    if err then
        draw.red(win)
        win:waddstr(scrub(err), '\n')
        draw.normal(win)
    end
end

local function render_diff(win)
    local lines, err = config_edit.diff()
    if not lines then
        draw.red(win)
        win:waddstr(scrub(tostring(err)), '\n')
        draw.normal(win)
        return
    end
    if #lines == 0 then
        muted(win, 'no differences\n')
    end
    for _, entry in ipairs(lines) do
        local mark, line = entry[1], entry[2]
        if mark == '+' then draw.green(win)
        elseif mark == '-' then draw.red(win)
        else draw.muted(win) end
        win:waddstr(mark, line and ' ' .. scrub(line) or '', '\n')
        draw.normal(win)
    end
end

function M.title()
    return 'config'
end

function M.render(ctx, win)
    local vs = ctx.vs
    vs.open = vs.open or {ui = true, networks = true}
    local v = config_edit.view()
    header(ctx, win, v)
    if not v.preview then return end
    win:waddstr '\n'
    if vs.diff then
        render_diff(win)
        return
    end
    -- in from the edge, for the markers hung before the names
    render_record(ctx, win, cschema.file, v.preview, v.base, {}, 2)
end

return M
