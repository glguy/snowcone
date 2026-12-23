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

-- A setting's name at its indent, in yellow when changed, cyan when set
-- and muted when not; one that folds what is under it has its ▸ or ▾ in
-- the two columns before the name. One an override covers says so.
local function name_cell(ctx, win, name, is_changed, indent, set, fold, overridden)
    if is_changed then draw.yellow(win) elseif set then draw.cyan(win) else draw.muted(win) end
    if fold then
        win:waddstr(string.rep(' ', indent - 2))
        ctx.add_disclosure(win, fold.open, scrub(tostring(name)), fold.action)
    else
        win:waddstr(string.rep(' ', indent), scrub(tostring(name)))
    end
    draw.normal(win)
    win:waddstr ' '
    if overridden then
        draw.magenta(win)
        win:waddstr 'override '
        draw.normal(win)
    end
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

-- A setting's doc, and the overrides that cover it, when [?] shows them
local function doc_line(ctx, win, s, indent, over)
    if ctx.vs.docs and s and s.doc then
        muted(win, string.rep(' ', indent + 4) .. s.doc .. '\n')
    end
    if ctx.vs.docs and over and over[1] then
        muted(win, string.rep(' ', indent + 4) .. 'loads as the command line has it: '
            .. scrub(table.concat(over, ', ')) .. '\n')
    end
end

local function gap(ctx, win)
    ctx.chip_gap(win)
end

-- One setting's row, and when it is an open table, the rows inside it
local function setting(ctx, win, s, name, v, base, keys, indent, required)
    local vs = ctx.vs
    local path = path_text(keys)
    local chosen = nav.choose(s, v)
    local is_changed = changed(v, base)
    local open = vs.open[path]
    -- the command-line overrides that load in place of it
    local over = config_edit.overrides(path, drawing).over
    -- a table there is opens and folds its rows under it
    local fold
    if v ~= nil and not s.secret and chosen.type == 'table'
        and (chosen.fields or #config_edit.addable(chosen) > 0 or value_list(chosen)) then
        fold = {open = open, action = function() vs.open[path] = not open or nil end}
    end
    local row = ncurses.getyx(win)
    name_cell(ctx, win, name, is_changed, indent, v ~= nil, fold, over[1] ~= nil)

    -- x for what /unset takes, a required setting too, to be given again
    -- before the file loads; after a gap unless it is first after the name
    local function unset_chip(first)
        if v ~= nil and config_edit.removable(s) then
            if not first then gap(ctx, win) end
            ctx.add_chip(win, '×', function() stage(config_edit.unset, path) end, 'danger')
        end
    end

    -- not set, with forms to choose from, as a secret or a socket: a +form
    -- for each, its form chosen as it is added; another form is x, then
    -- add. A table form is added open, to fill in; text goes through /set.
    local forms = v == nil and form_choices(s)
    if forms then
        if required then
            draw.red(win)
            win:waddstr 'required '
            draw.normal(win)
        end
        for j, form in ipairs(forms) do
            if j > 1 then gap(ctx, win) end
            ctx.add_chip(win, '+' .. form.label, function()
                if not form.fields then
                    prefill(path, takes_text(form) and "''" or '')
                elseif stage(config_edit.add_form, path, form.label) then
                    vs.open[path] = true
                end
            end, 'accent')
        end
        win:waddstr '\n'
        doc_line(ctx, win, s, indent, over)
        return
    end

    if s.secret then
        local form = nav.choose(s, v)
        draw.blue(win)
        win:waddstr(form.label or '?')
        draw.normal(win)
        if type(v) == 'string' then
            -- not on show, but [edit] is asking for it
            win:waddstr ' '
            muted(win, 'hidden')
            win:waddstr ' '
            ctx.add_chip(win, 'edit', function() prefill(path, literal(v)) end)
        end
        unset_chip()
        win:waddstr '\n'
        doc_line(ctx, win, s, indent, over)
        -- a form that is a table shows its own settings
        if type(v) == 'table' and form.fields then
            under(ctx, win, row, function()
                render_record(ctx, win, form, v, type(base) == 'table' and base or nil, keys, indent + 2)
            end)
        end
        return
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
        doc_line(ctx, win, s, indent, over)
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
        doc_line(ctx, win, s, indent, over)
        if open and type(v) == 'table' then
            under(ctx, win, row, function()
                render_record(ctx, win, chosen, v, base, keys, indent + 2)
            end)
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
        doc_line(ctx, win, s, indent, over)
        return
    end
    if chosen.type == 'table' and #addable > 0 then
        local list = type(v) == 'table' and v or {}
        draw.blue(win)
        win:waddstr(string.format('%d %s', #list, #list == 1 and 'entry' or 'entries'))
        draw.normal(win)
        unset_chip()
        win:waddstr '\n'
        doc_line(ctx, win, s, indent, over)
        if not open then return end
        local elements = chosen.elements
        local by = chosen.name_by
        -- each entry against the file's entry it is, wherever it moved
        local match = config_edit.pair_entries(type(base) == 'table' and base or nil, list)
        under(ctx, win, row, function()
            for i, entry in ipairs(list) do
                local key = schema.entry_key(list, by, i)
                local entry_keys = append(keys, key)
                local entry_path = path_text(entry_keys)
                local alternative = nav.choose(elements, entry)
                local base_entry = match[i] and base[match[i]] or nil
                -- open by its name, or by its number, which a new entry has
                -- before it is named
                local number_path = path_text(append(keys, i))
                local entry_open = vs.open[entry_path] or vs.open[number_path]
                local entry_row = ncurses.getyx(win)
                -- its marker hung before it, as a setting's is
                win:waddstr(string.rep(' ', indent))
                if changed(entry, base_entry) then draw.yellow(win) end
                local title = scrub(draw.cut(i .. ' ' .. entry_title(entry, alternative), value_cells))
                ctx.add_disclosure(win, entry_open, title,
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
                ctx.add_chip(win, '×', function()
                    if stage(config_edit.unset, path_text(append(keys, i))) then
                        renumber_open(vs, path, removing(i))
                    end
                end, 'danger')
                win:waddstr '\n'
                if entry_open and alternative.fields then
                    under(ctx, win, entry_row, function()
                        render_record(ctx, win, alternative, entry, base_entry, entry_keys, indent + 4)
                    end)
                end
            end
            add_chips(indent + 2, #list)
        end)
        return
    end

    -- a list of values, each on its row, to change, move and remove,
    -- and one more added through the input line
    if value_list(chosen) then
        local function add_chip()
            ctx.add_chip(win, '+add', function()
                vs.open[path] = true
                prefill(path_text(append(keys, '+')),
                    takes_text(chosen.elements) and "''" or '')
            end, 'accent')
        end
        if v == nil then
            -- not there is not the same as empty: features left out are all
            muted(win, 'not set ')
            add_chip()
            win:waddstr '\n'
            doc_line(ctx, win, s, indent, over)
            return
        end
        local list = v
        draw.blue(win)
        win:waddstr(string.format('%d %s', #list, #list == 1 and 'entry' or 'entries'))
        draw.normal(win)
        unset_chip()
        win:waddstr '\n'
        doc_line(ctx, win, s, indent, over)
        if not open then return end
        under(ctx, win, row, function()
            for i, item in ipairs(list) do
                local item_path = path_text(append(keys, i))
                win:waddstr(string.rep(' ', indent + 2))
                if changed(item, value_at(base, i)) then draw.yellow(win) else draw.green(win) end
                win:waddstr(scrub(draw.cut(i .. ' ' .. literal(item), value_cells)))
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
                ctx.add_chip(win, '×', function() stage(config_edit.unset, item_path) end, 'danger')
                win:waddstr '\n'
            end
            win:waddstr(string.rep(' ', indent + 2))
            add_chip()
            win:waddstr '\n'
        end)
        return
    end

    -- a field only one value fits says what kind its entry is, chosen as
    -- the entry was added: nothing to change
    if nav.only_value(s) and v ~= nil then
        draw.blue(win)
        win:waddstr(scrub(literal(v)))
        draw.normal(win)
        win:waddstr '\n'
        doc_line(ctx, win, s, indent, over)
        return
    end

    -- a value to type: shown as TOML writes it
    if v ~= nil then
        draw.green(win)
        win:waddstr(scrub(draw.cut(literal(v), value_cells)))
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
    doc_line(ctx, win, s, indent, over)
end

-- The settings of a table, by its schema
function render_record(ctx, win, s, value, base, keys, indent)
    for _, name in ipairs(field_names(s, value)) do
        local field = s.fields[name]
        setting(ctx, win, field, name, value_at(value, name), value_at(base, name),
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
