-- Tables, for wide detail kinds and document views: a header row, then a
-- row per item and a column per field, each as wide as its widest cell.
--
-- A column says what a row has in it and how that looks:
--
--   header          its heading
--   value(row)      what the row has: text or a number, nil for nothing.
--                   Sorting and the filter go by it
--   cell(row, value)  how it is drawn, as pieces (hub.Piece in
--                   ui/draw.lua); without it, the value as text. A column
--                   with only a cell has the pieces' text for its value
--   key(row)        what it sorts by in place of the value: a number, or
--                   text in lowercase hex (lib/address_key.lua), nil for
--                   the value
--   click(row, net) what clicking the cell does on the network, or nil
--   formatted       the value has IRC formatting, drawn as such
--   none            what stands for nothing, "-" without it
--   unsorted        clicking the heading does nothing
--   optional        left out when no row has a value
--   right           aligned right
--   width           the least it takes
--   gap             the spaces after it, 1 without it
--
-- Numbers sort before text, and text without ASCII case, its runs of
-- digits as numbers. Rows with nothing in the column come last either
-- way, and rows alike stay in the order given.
--
-- Click a heading to sort by it, again to reverse, and once more for the
-- order the table starts in: that of its spec's sort, or without one, the
-- order the rows were given in. The choice is kept in the view state's
-- sorts, by the table's name.
--
-- A document view draws a whole table with M.draw. A detail kind, which
-- draws only the rows shown, makes it with M.of and draws it by rows.
--
-- A reply can have tens of thousands of rows, so all that looks at every
-- row (the layout, the order, the text the filter matches, the rows it
-- shows) is done once and kept here for the spec's holder, what the rows
-- belong to. Holders are kept weakly, and by this generation's code: a
-- reload works the tables out again. A view that makes its rows on each
-- draw needs no holder.

local addircstr  <const> = require 'hub.ui.irc_formatting'
local clicks     <const> = require 'hub.ui.clicks'
local draw       <const> = require 'hub.ui.draw'
local formatting <const> = require 'hub.lib.formatting'
local matching   <const> = require 'hub.lib.matching'
local scrub      <const> = require 'hub.lib.scrub'
local strip      <const> = require 'hub.lib.strip_formatting'

local M = {}

--- What a table is sorted by: the index of its column in the columns.
---@class hub.TableSort
---@field column integer
---@field descending boolean

--- The sort chosen for a table, by its name, in a view state's sorts.
---@alias hub.TableSorts table<string|integer, hub.TableSort>

--- A column, as the comment at the top says.
---@class hub.TableColumn
---@field header string
---@field value (fun(row: any): string|number|nil)|nil
---@field cell (fun(row: any, value: any): hub.Piece[]|nil)|nil
---@field key (fun(row: any): string|number|nil)|nil
---@field click (fun(row: any, net: string|nil): function|nil)|nil
---@field formatted boolean|nil
---@field none string|nil
---@field unsorted boolean|nil
---@field optional boolean|nil
---@field right boolean|nil
---@field width integer|nil
---@field gap integer|nil

--- What a table shows.
---@class hub.TableContent
---@field columns hub.TableColumn[]
---@field rows any[]
---@field total any a row that stays above the others, whatever the sort and filter
---@field sort hub.TableSort|nil the order it starts in, without one that of rows
---@field filter string|nil the pattern a row shown matches, in any column
---@field holder table|nil what rows belong to, when they outlast a draw

--- What a table is made of: what it shows, and where.
---@class hub.TableSpec: hub.TableContent
---@field name string|integer the table's in its view state
---@field vs hub.ViewState the view's or the detail's
---@field net string|nil the network its cells are clicked on

--- A table to draw: its columns shown, each {col, index, width}, index
--- its place in the spec's columns; its rows shown, in order; and what it
--- is sorted by.
---@class hub.Table
---@field spec hub.TableSpec
---@field layout table[]
---@field shown any[]
---@field sort hub.TableSort|nil

-- Each holder's table: {columns, rows, total, layout, ordered, haystacks,
-- matches}, worked out again for other columns or rows
local kept <const> = setmetatable({}, {__mode = 'k'})

-- What a row has in a column, nil for nothing
local function value_of(col, row)
    if col.value then return col.value(row) end
    local pieces = col.cell(row)
    return pieces and draw.pieces_text(pieces)
end

-- What a row's cell in a column draws: text, or the pieces of a column
-- with a cell; nil for nothing
local function content_of(col, row)
    if not col.value then return col.cell(row) end
    local value = col.value(row)
    if value == nil then return nil end
    if col.cell then return col.cell(row, value) end
    return tostring(value)
end

-- How many cells wide a cell's content is
local function width_of(col, content)
    if type(content) == 'table' then
        content = draw.pieces_text(content)
    elseif col.formatted then
        content = formatting.shown(content)
    end
    return draw.width(scrub(content))
end

local function draw_content(win, col, content)
    if type(content) == 'table' then
        draw.draw_pieces(win, content)
    elseif col.formatted then
        addircstr(win, content)
        draw.normal(win)
    else
        win:waddstr(scrub(content))
    end
end

--- The columns shown of rows, and of a total above them, and their
--- widths, as a hub.Table's layout.
---@param columns hub.TableColumn[]
---@param rows any[]
---@param total any
---@return table[]
function M.layout(columns, rows, total)
    local out = {}
    for index, col in ipairs(columns) do
        local width
        local function measure(row)
            local content = content_of(col, row)
            if content then width = math.max(width or 0, width_of(col, content)) end
        end
        if total ~= nil then measure(total) end
        for _, row in ipairs(rows) do measure(row) end
        if width or not col.optional then
            width = math.max(width or draw.width(col.none or '-'), draw.width(col.header), col.width or 1)
            table.insert(out, {col = col, index = index, width = width})
        end
    end
    return out
end

--- What the filter matches in a row: every value, without formatting.
local function haystack(columns, row)
    local parts = {}
    for _, col in ipairs(columns) do
        local value = value_of(col, row)
        if value ~= nil then table.insert(parts, col.formatted and strip(value) or tostring(value)) end
    end
    return table.concat(parts, ' ')
end

local hex <const> = {}
for i = 0, 255 do hex[string.char(i)] = string.format('%02x', i) end

-- A key that orders text as people read it: without ASCII case, and runs
-- of digits as numbers, each after its length. The key is in hex, whose
-- order is that of the bytes: < collates by the locale, which isn't a
-- consistent order for text that isn't UTF-8, as table.sort needs.
local function natural(text)
    text = text:gsub('[A-Z]+', string.lower):gsub('%d+', function(d)
        d = d:gsub('^0+', '')
        return '0' .. string.char(math.min(#d, 255)) .. d
    end)
    return (text:gsub('.', hex))
end

-- What a row sorts by in a column: a number, or text in hex; nil for
-- nothing
local function key_of(col, row)
    local value = value_of(col, row)
    if value == nil then return nil end
    local key = col.key and col.key(row)
    if key then return key end
    if type(value) == 'number' then return value end
    return natural(col.formatted and scrub(strip(value)) or value)
end

-- The rows in order of a column: ascending, numbers before text, and
-- descending, the reverse. Rows with nothing in it come last either way;
-- those alike stay in the order they came.
local function sorted(col, rows, descending)
    local numbers, texts, out, place, missing = {}, {}, {}, {}, {}
    for i, row in ipairs(rows) do
        local key = key_of(col, row)
        if key == nil then
            table.insert(missing, row)
        else
            if type(key) == 'number' then numbers[row] = key else texts[row] = key end
            place[row] = i
            table.insert(out, row)
        end
    end
    table.sort(out, function(a, b)
        local x, y = numbers[a], numbers[b]
        if (x == nil) ~= (y == nil) then
            return (x ~= nil) ~= descending
        end
        if x == nil then x, y = texts[a], texts[b] end
        if x < y then return not descending end
        if y < x then return descending end
        return place[a] < place[b]
    end)
    table.move(missing, 1, #missing, #out + 1, out)
    return out
end

--- A table made of a spec, worked out unless its holder's is kept.
---@param spec hub.TableSpec
---@return hub.Table
function M.of(spec)
    local columns, rows, total = spec.columns, spec.rows, spec.total
    local holder = spec.holder or rows
    local t = kept[holder]
    if not (t and t.columns == columns and t.rows == rows and t.total == total) then
        t = {columns = columns, rows = rows, total = total, layout = M.layout(columns, rows, total)}
        kept[holder] = t
    end
    local sort = spec.vs.sorts and spec.vs.sorts[spec.name] or spec.sort
    local col = sort and columns[sort.column]
    local shown = rows
    if sort and col then
        local o = t.ordered
        if not (o and o.column == sort.column and o.descending == sort.descending) then
            o = {column = sort.column, descending = sort.descending,
                rows = sorted(col, rows, sort.descending)}
            t.ordered = o
        end
        shown = o.rows
    end

    local pattern = spec.filter
    if pattern then
        if not (t.matches and t.matches.pattern == pattern and t.matches.ordered == shown) then
            if not t.haystacks then
                t.haystacks = {}
                for _, row in ipairs(rows) do t.haystacks[row] = haystack(columns, row) end
            end
            local list = {}
            for _, row in ipairs(shown) do
                if matching.safematch(t.haystacks[row], pattern) then table.insert(list, row) end
            end
            t.matches = {pattern = pattern, ordered = shown, rows = list}
        end
        shown = t.matches.rows
    end
    return {spec = spec, layout = t.layout, shown = shown, sort = sort}
end

-- Sort by a column whose heading was clicked: ascending, then descending,
-- then as the table starts. From descending there, ascending is next.
local function sort_by(t, index)
    local vs, name, start = t.spec.vs, t.spec.name, t.spec.sort
    local chosen
    if not (t.sort and t.sort.column == index) then
        chosen = {column = index, descending = false}
    elseif not t.sort.descending then
        chosen = {column = index, descending = true}
    elseif start and start.column == index and start.descending then
        chosen = {column = index, descending = false}
    end
    vs.sorts = vs.sorts or {}
    vs.sorts[name] = chosen
end

-- The spaces after a column
local function gap_of(col)
    return col.gap or 1
end

--- Draw the header row, each column's heading a button that sorts by it,
--- unless it is unsorted, with ▲ or ▼ in the gap after the one the table
--- is sorted by.
---@param win ncurses.Window
---@param t hub.Table
function M.draw_header(win, t)
    local sort = t.sort
    draw.heading(win)
    for i, c in ipairs(t.layout) do
        local col = c.col
        local text = col.header
        if col.right then text = string.rep(' ', c.width - draw.width(text)) .. text end
        if sort and sort.column == c.index then text = text .. (sort.descending and '▼' or '▲') end
        -- the whole column's width, for a wider target, within the window:
        -- a button that wraps can't be clicked
        local _, x = ncurses.getyx(win)
        local room = select(2, ncurses.getmaxyx(win)) - x - 1
        if draw.width(text) > room then break end
        text = text .. string.rep(' ', math.min(c.width, room) - draw.width(text))
        if col.unsorted then
            win:waddstr(text)
        else
            clicks.button(win, text, function() sort_by(t, c.index) end, true)
        end
        if c.width >= room then break end
        -- a mark may have taken some of the gap
        if i < #t.layout then win:waddstr(string.rep(' ', c.width + gap_of(col) - draw.width(text))) end
    end
    draw.normal(win)
end

--- Draw a row: one of a table's shown, or its total. The last column
--- isn't padded.
---@param win ncurses.Window
---@param t hub.Table
---@param row any
function M.draw_row(win, t, row)
    for i, c in ipairs(t.layout) do
        local col = c.col
        local content = content_of(col, row)
        local used = content and width_of(col, content) or draw.width(col.none or '-')
        if col.right then win:waddstr(string.rep(' ', c.width - used)) end
        if content then
            local y, x = ncurses.getyx(win)
            draw_content(win, col, content)
            local action = col.click and col.click(row, t.spec.net)
            if action then clicks.add(y, x, x + used, action) end
        else
            draw.muted(win)
            win:waddstr(col.none or '-')
            draw.normal(win)
        end
        if i < #t.layout then
            win:waddstr(string.rep(' ', (col.right and 0 or c.width - used) + gap_of(col)))
        end
    end
end

--- Draw a document view's table whole: its header, kept on the top row
--- as the rows scroll, its total, and its rows.
---@param ctx hub.ViewContext
---@param win ncurses.Window
---@param content hub.TableContent
---@return integer shown how many rows
function M.draw(ctx, win, content)
    local total = content.total
    local t = M.of {name = ctx.id, vs = ctx.vs, net = ctx.net, columns = content.columns, rows = content.rows,
        total = total, sort = content.sort, filter = content.filter, holder = content.holder}
    ctx.keep_heading(win)
    M.draw_header(win, t)
    win:waddstr '\n'
    if total ~= nil then
        M.draw_row(win, t, total)
        win:waddstr '\n'
    end
    for _, row in ipairs(t.shown) do
        M.draw_row(win, t, row)
        win:waddstr '\n'
    end
    return #t.shown
end

return M
