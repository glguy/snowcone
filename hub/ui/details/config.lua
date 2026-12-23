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
--   anything else                          [edit]: /set KEY.PATH value in
--                                          the input line, to change and run
--   a secret, or several forms that are    not set, a +form for each form;
--   tables, as a socket                    set, its form: text with [edit],
--                                          a secret's text shown `hidden`
--                                          until [edit] puts it in the
--                                          input line; a table form with
--                                          its own settings under it.
--                                          Another form is x, then +form.
--   a field only one value fits            its value, as a layer's type:
--                                          another kind is another entry
--   a list of values                       each on its row, with [edit],
--                                          ↑, ↓ and x, and [+add] for /set
--                                          of one more in the input line
--   a list of tables                       each entry, ↑ and ↓ to move it,
--                                          x to remove it, and a
--                                          [+kind] for each kind it takes
--   a setting that is set                  x, to unset it, as /unset
--                                          takes (config_edit.removable)
-- A required setting that isn't set reads `required`, in red. One a
-- command-line override covers, which loads in place of the file's, has
-- `override` after its name, in magenta, and [?] shows the override.
-- What [add] or +kind adds starts open, to be filled in. [?] shows each
-- setting's doc under it. diff shows the lines of the file the staged
-- changes alter.
--
-- While the rows of an open table scroll, its own row stays on the top
-- row, and the header's first while those of none do.

local config      <const> = require 'hub.runtime.config'
local cschema     <const> = require 'hub.runtime.config_schema'
local config_edit <const> = require 'hub.runtime.config_edit'
local fail        <const> = require 'hub.lib.fail'
local nav         <const> = require 'hub.runtime.config_nav'
local plural      <const> = require 'hub.lib.plural'
local schema      <const> = require 'hub.lib.schema'
local control     <const> = require 'hub.ui.control'
local draw        <const> = require 'hub.ui.draw'
local editor      <const> = require 'hub.ui.editor'
local log         <const> = require 'hub.runtime.log'
local scrub       <const> = require 'hub.lib.scrub'
local traceback   <const> = require 'hub.lib.traceback'
local tablex      <const> = require 'pl.tablex'

local M = {kind = 'config', wide = true}

-- Cells of a value shown before it is cut
local value_cells <const> = 60

local literal <const> = config.literal

-- The view being drawn, read once for all its rows
---@type hub.ConfigView|nil
local drawing

-- The row kept over the rows being drawn: the open table's they are in, or
-- the header's
local kept_row

-- Draw what is under an open table's row, which is kept over it; the rows
-- after are under the row kept before it
local function under(ctx, win, row, f)
    local outer = kept_row
    kept_row = row
    ctx.keep_heading(win, row)
    f()
    kept_row = outer
    ctx.keep_heading(win, outer)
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

-- Put /set path text in the input line, to change and run; not while a
-- prompt holds the line
local function prefill(path, text)
    if control.current_prompt() then return end
    local ed = control.editor()
    editor.reset(ed)
    editor.insert(ed, 'set ' .. path .. ' ' .. text)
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

-- Run a staging function, or the save, logging what it refuses; whether it staged.
-- A fault in the code is raised, for the button to report.
local function stage(f, ...)
    local ok, err = xpcall(f, traceback, ...)
    if not ok then
        local message = fail.message(err)
        if not message then error(err, 0) end
        log.add('error', 'config: %s', message)
    end
    return ok
end

-- What t, when it is a table, has at key
local function value_at(t, key)
    if type(t) == 'table' then return t[key] end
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

-- The forms a setting is added in, chosen by a +form chip: a secret's,
-- or those of a setting with a table among its forms, as a socket; nil
-- for one whose value is typed, as a buffer's label
local function form_choices(s)
    local forms, table_form = {}, false
    for _, alternative in ipairs(s.oneOf or {}) do
        if alternative.label then forms[#forms + 1] = alternative end
        if alternative.fields then table_form = true end
    end
    if s.secret or table_form then return forms end
end

-- One setting being drawn: what every kind of row needs to know of it
---@class hub.ConfigRow
---@field ctx hub.ViewContext
---@field win ncurses.Window
---@field at integer the pad's row it starts on
---@field s table its schema
---@field chosen table the form of the schema its value has
---@field name string|integer
---@field v any its value, or nil for one not set
---@field base any its value in the file
---@field keys (string|integer)[] its path
---@field path string the same, as /set takes it
---@field indent integer
---@field required boolean|nil
---@field open boolean|nil what is under it shows
---@field over string[] the command-line overrides that load in place of it

local function painted(win, color, text)
    color(win)
    win:waddstr(text)
    draw.normal(win)
end

local function muted(win, text) painted(win, draw.muted, text) end

local function gap(ctx, win)
    ctx.chip_gap(win)
end

-- A list whose values are each on a row, to edit, move and remove
local function value_list(s)
    return s.type == 'table' and s.elements and not s.elements.fields
        and not s.elements.oneOf and s.elements.type ~= 'table'
end

-- The setting's name at its indent, in yellow when changed, cyan when set
-- and muted when not; one that folds what is under it has its ▸ or ▾ in
-- the two columns before the name. One an override covers says so.
---@param row hub.ConfigRow
local function name_cell(row)
    local ctx, win, chosen = row.ctx, row.win, row.chosen
    if changed(row.v, row.base) then draw.yellow(win)
    elseif row.v ~= nil then draw.cyan(win)
    else draw.muted(win) end
    local name = scrub(tostring(row.name))
    -- a table there is opens and folds its rows under it
    if row.v ~= nil and not row.s.secret and chosen.type == 'table'
        and (chosen.fields or #config_edit.addable(chosen) > 0 or value_list(chosen)) then
        win:waddstr(string.rep(' ', row.indent - 2))
        ctx.add_disclosure(win, row.open, name, function() ctx.vs.open[row.path] = not row.open or nil end)
    else
        win:waddstr(string.rep(' ', row.indent), name)
    end
    draw.normal(win)
    win:waddstr ' '
    if row.over[1] then painted(win, draw.magenta, 'override ') end
end

-- x for what /unset takes, a required setting too, to be given again
-- before the file loads; after a gap unless it is first after the name
---@param row hub.ConfigRow
---@param first boolean|nil
local function unset_chip(row, first)
    if row.v == nil or not config_edit.removable(row.s) then return end
    if not first then gap(row.ctx, row.win) end
    row.ctx.add_chip(row.win, '×', function() stage(config_edit.unset, row.path) end, 'danger')
end

-- End the row; under it, when [?] shows them, the setting's doc and the
-- overrides that cover it
---@param row hub.ConfigRow
local function end_row(row)
    local win = row.win
    win:waddstr '\n'
    if not row.ctx.vs.docs then return end
    local margin = string.rep(' ', row.indent + 4)
    if row.s.doc then muted(win, margin .. row.s.doc .. '\n') end
    if row.over[1] then
        muted(win, margin .. 'loads as the command line has it: ' .. scrub(table.concat(row.over, ', ')) .. '\n')
    end
end

-- Not set, with forms to choose from, as a secret or a socket: a +form
-- for each, its form chosen as it is added; another form is x, then
-- add. A table form is added open, to fill in; text goes through /set.
---@param row hub.ConfigRow
---@param forms table[]
local function forms_row(row, forms)
    local ctx, win = row.ctx, row.win
    if row.required then painted(win, draw.red, 'required ') end
    for j, form in ipairs(forms) do
        if j > 1 then gap(ctx, win) end
        ctx.add_chip(win, '+' .. form.label, function()
            if not form.fields then
                prefill(row.path, takes_text(form) and "''" or '')
            elseif stage(config_edit.add_form, row.path, form.label) then
                ctx.vs.open[row.path] = true
            end
        end, 'accent')
    end
    end_row(row)
end

-- A secret that is set: its form, and never its text
---@param row hub.ConfigRow
local function secret_row(row)
    local ctx, win, v = row.ctx, row.win, row.v
    painted(win, draw.blue, row.chosen.label or '?')
    if type(v) == 'string' then
        -- not on show, but [edit] is asking for it
        win:waddstr ' '
        muted(win, 'hidden')
        win:waddstr ' '
        ctx.add_chip(win, 'edit', function() prefill(row.path, literal(v)) end)
    end
    unset_chip(row)
    end_row(row)
    -- a form that is a table shows its own settings
    if type(v) == 'table' and row.chosen.fields then
        under(ctx, win, row.at, function()
            render_record(ctx, win, row.chosen, v, type(row.base) == 'table' and row.base or nil,
                row.keys, row.indent + 2)
        end)
    end
end

-- The values of a setting that takes only a few, to choose from. Not of
-- one with several forms, as a buffer's label: not all it takes would be
-- there.
local function choices_of(s, chosen)
    if s.oneOf then return nil end
    if chosen.type == 'boolean' then return {true, false} end
    if chosen.type == 'string' and chosen.values then
        local choices = tablex.keys(chosen.values)
        table.sort(choices)
        return choices
    end
end

---@param row hub.ConfigRow
---@param choices any[]
local function choice_row(row, choices)
    local v, default = row.v, row.s.default
    local effective = v
    if effective == nil then effective = default end
    local segments = {}
    for _, c in ipairs(choices) do
        segments[#segments + 1] = {
            label = tostring(c), on = effective == c,
            action = function() if v ~= c then stage(config_edit.set, row.path, c) end end,
        }
    end
    row.ctx.add_segments(row.win, segments)
    if v == nil and default ~= nil then muted(row.win, ' default') end
    unset_chip(row)
    end_row(row)
end

-- A table of settings, and those inside it while it is open
---@param row hub.ConfigRow
local function record_row(row)
    local ctx, win, v = row.ctx, row.win, row.v
    if v == nil then
        if row.required then painted(win, draw.red, 'required ') else muted(win, '- ') end
        -- open, as it is there to fill in
        ctx.add_chip(win, 'add', function()
            if stage(config_edit.add_table, row.path) then ctx.vs.open[row.path] = true end
        end)
    elseif row.s.oneOf then
        -- which of its forms it is, as a socket's
        painted(win, draw.blue, row.chosen.label or '?')
    end
    unset_chip(row, not row.s.oneOf)
    end_row(row)
    if row.open and type(v) == 'table' then
        under(ctx, win, row.at, function()
            render_record(ctx, win, row.chosen, v, row.base, row.keys, row.indent + 2)
        end)
    end
end

-- How many entries a list has; draw(list) draws them, while it is open
---@param row hub.ConfigRow
---@param draw_entries fun(list: table)
local function list_row(row, draw_entries)
    local list = type(row.v) == 'table' and row.v or {}
    painted(row.win, draw.blue, plural(#list, 'entry', 'entries'))
    unset_chip(row)
    end_row(row)
    if row.open then
        under(row.ctx, row.win, row.at, function() draw_entries(list) end)
    end
end

-- The chips that move entry i of n, and remove it
---@param row hub.ConfigRow the list's
local function entry_chips(row, i, n, move, remove)
    local ctx, win = row.ctx, row.win
    ctx.add_chip(win, '↑', function() move(i - 1) end, i > 1 and 'neutral' or 'disabled')
    gap(ctx, win)
    ctx.add_chip(win, '↓', function() move(i + 1) end, i < n and 'neutral' or 'disabled')
    gap(ctx, win)
    ctx.add_chip(win, '×', remove, 'danger')
    win:waddstr '\n'
end

-- An entry of a list of tables, and its settings while it is open
---@param row hub.ConfigRow the list's
---@param list table
---@param i integer
---@param base_entry any the file's entry it is
local function table_entry(row, list, i, base_entry)
    local ctx, win = row.ctx, row.win
    local vs, path = ctx.vs, row.path
    local at = ncurses.getyx(win)
    local entry = list[i]
    local form = nav.choose(row.chosen.elements, entry)
    local keys = append(row.keys, schema.entry_key(list, row.chosen.name_by, i))
    -- open by its name, or by its number, which a new entry has before it
    -- is named
    local name_path, number_path = path_text(keys), path_text(append(row.keys, i))
    local open = vs.open[name_path] or vs.open[number_path]

    -- its marker hung before it, as a setting's is
    win:waddstr(string.rep(' ', row.indent))
    if changed(entry, base_entry) then draw.yellow(win) end
    local title = scrub(draw.cut(i .. ' ' .. entry_title(entry, form), value_cells))
    ctx.add_disclosure(win, open, title, function()
        -- a named one is kept open by name from now on
        if number_path ~= name_path then vs.open[number_path] = nil end
        vs.open[name_path] = not open or nil
    end)
    draw.normal(win)
    win:waddstr ' '
    -- its open state goes with it; after one is removed the rest move up
    entry_chips(row, i, #list, function(to)
        if stage(config_edit.move, path, i, to) then renumber_open(vs, path, moving(i, to)) end
    end, function()
        if stage(config_edit.unset, number_path) then renumber_open(vs, path, removing(i)) end
    end)

    if open and form.fields then
        under(ctx, win, at, function()
            render_record(ctx, win, form, entry, base_entry, keys, row.indent + 4)
        end)
    end
end

-- A list of tables, and its entries while it is open
---@param row hub.ConfigRow
---@param addable string[] the kinds of entry it takes
local function table_list_row(row, addable)
    local ctx, win, vs = row.ctx, row.win, row.ctx.vs

    -- each kind it takes, to add an entry after the n there are
    local function add_chips(n)
        for j, label in ipairs(addable) do
            if j > 1 then gap(ctx, win) end
            ctx.add_chip(win, label == '' and '+add' or '+' .. label, function()
                -- the list and the new entry open, to fill it in
                if stage(config_edit.append, row.path, label) then
                    vs.open[row.path] = true
                    vs.open[path_text(append(row.keys, n + 1))] = true
                end
            end, 'accent')
        end
    end

    if row.v == nil then
        -- not there is not the same as empty
        muted(win, 'not set')
        win:waddstr ' '
        add_chips(0)
        end_row(row)
        return
    end
    list_row(row, function(list)
        -- each entry against the file's entry it is, wherever it moved
        local base = type(row.base) == 'table' and row.base or nil
        local match = config_edit.pair_entries(base, list)
        for i in ipairs(list) do
            table_entry(row, list, i, match[i] and base[match[i]] or nil)
        end
        win:waddstr(string.rep(' ', row.indent + 2))
        add_chips(#list)
        win:waddstr '\n'
    end)
end

-- A list of values, each on its row while it is open, to change, move
-- and remove, and one more added through the input line
---@param row hub.ConfigRow
local function value_list_row(row)
    local ctx, win = row.ctx, row.win
    local margin = string.rep(' ', row.indent + 2)

    local function add_chip()
        ctx.add_chip(win, '+add', function()
            ctx.vs.open[row.path] = true
            prefill(path_text(append(row.keys, '+')), takes_text(row.chosen.elements) and "''" or '')
        end, 'accent')
    end

    if row.v == nil then
        -- not there is not the same as empty: features left out are all
        muted(win, 'not set ')
        add_chip()
        end_row(row)
        return
    end
    list_row(row, function(list)
        for i, item in ipairs(list) do
            local path = path_text(append(row.keys, i))
            win:waddstr(margin)
            painted(win, changed(item, value_at(row.base, i)) and draw.yellow or draw.green,
                scrub(draw.cut(i .. ' ' .. literal(item), value_cells)))
            win:waddstr ' '
            ctx.add_chip(win, 'edit', function() prefill(path, literal(item)) end)
            gap(ctx, win)
            entry_chips(row, i, #list, function(to) stage(config_edit.move, row.path, i, to) end,
                function() stage(config_edit.unset, path) end)
        end
        win:waddstr(margin)
        add_chip()
        win:waddstr '\n'
    end)
end

-- A value to type, shown as TOML writes it
---@param row hub.ConfigRow
local function typed_row(row)
    local win, v, s = row.win, row.v, row.s
    if v ~= nil then
        painted(win, draw.green, scrub(draw.cut(literal(v), value_cells)))
    elseif s.default ~= nil then
        muted(win, scrub(literal(s.default)) .. ' default')
    elseif row.required then
        painted(win, draw.red, 'required')
    else
        muted(win, '-')
    end
    win:waddstr ' '
    row.ctx.add_chip(win, 'edit', function()
        local current = v
        if current == nil then current = s.default end
        prefill(row.path, current == nil and (takes_text(s) and "''" or '') or literal(current))
    end)
    unset_chip(row)
    end_row(row)
end

-- One setting's row, by the kind of setting it is, and when it is open,
-- the rows inside it
local function setting(ctx, win, s, name, v, base, keys, indent)
    local path = path_text(keys)
    local chosen = nav.choose(s, v)
    ---@type hub.ConfigRow
    local row = {
        ctx = ctx, win = win, at = ncurses.getyx(win), s = s, chosen = chosen, name = name, v = v, base = base,
        keys = keys, path = path, indent = indent, required = s.required, open = ctx.vs.open[path],
        over = config_edit.overrides(path, drawing).over,
    }
    name_cell(row)

    local forms = v == nil and form_choices(s)
    if forms then return forms_row(row, forms) end
    if s.secret then return secret_row(row) end
    local choices = choices_of(s, chosen)
    if choices then return choice_row(row, choices) end
    if chosen.type == 'table' then
        if chosen.fields then return record_row(row) end
        local addable = config_edit.addable(chosen)
        if addable[1] then return table_list_row(row, addable) end
        if value_list(chosen) then return value_list_row(row) end
    end
    if v ~= nil and nav.only_value(s) then
        -- it says what kind its entry is, chosen as the entry was added:
        -- nothing to change
        painted(win, draw.blue, scrub(literal(v)))
        return end_row(row)
    end
    typed_row(row)
end

-- The settings of a table, by its schema
function render_record(ctx, win, s, value, base, keys, indent)
    for _, name in ipairs(field_names(s, value)) do
        setting(ctx, win, s.fields[name], name, value_at(value, name), value_at(base, name),
            append(keys, name), indent)
    end
end

local function header(ctx, win, v)
    local vs = ctx.vs
    local n = #config_edit.changes()
    local differences = #config_edit.differences()
    draw.bold(win)
    win:waddstr 'config '
    draw.bold_(win)
    win:waddstr(scrub(v.file and config.shown_path(v.file) or '-'))
    win:waddstr '  '
    ctx.add_chip(win, 'save', function()
        if stage(config_edit.save) then log.add('config', 'saved into %s; reloading', config.shown_path(v.file)) end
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
        or plural(differences, 'setting') .. ' changed')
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
    drawing = v
    kept_row = ncurses.getyx(win)
    ctx.keep_heading(win)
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
