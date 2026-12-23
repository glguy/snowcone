-- Drawing into pads that are taller or wider than the screen, and showing
-- the part of one that is scrolled to: the main pad's width, the context
-- views and detail kinds draw with, and the frame of a document. Shared by
-- the layout (ui/init.lua) and the detail pane (ui/details/init.lua).

local clicks <const> = require 'hub.ui.clicks'
local draw   <const> = require 'hub.ui.draw'

local M = {}

-- Width of the main pad; views scroll horizontally across it, as a wide
-- detail does across the detail pane's
M.width = 550

-- Rows a document's pad may grow to
local document_limit <const> = 4096

--- What a view's or detail kind's render and key handlers get.
---@class hub.ViewContext
---@field id string the view's id, or 'detail'
---@field vs hub.ViewState a detail kind's is the detail (hub.Detail)
---@field net string|nil the current network, or the detail's
---@field rows integer
---@field cols integer
---@field add_click fun(y: integer, lo: integer, hi: integer, action: fun())
---@field add_button fun(win: ncurses.Window, text: string, action: fun(), plain: boolean|nil)
---@field add_disclosure fun(win: ncurses.Window, open: boolean|nil, text: string, action: fun()) ▸ or ▾
--- and text, to fold or open rows under it
---@field add_chip fun(win: ncurses.Window, label: string, action: fun(), role: hub.ChipRole|nil)
---@field add_segments fun(win: ncurses.Window, segments: {label: string, action: fun(), on: boolean|nil}[])
---@field chip_gap fun(win: ncurses.Window) the gap between two chips side by side
---@field keep_heading fun(win: ncurses.Window, row: integer|false|nil) the row at the
--- cursor, or `row`, is a heading (a table's, or a section's from
--- fields.heading), kept on the top row while the rows under it scroll. A
--- row given again is the heading of the rows from the cursor on too, as
--- after a section nested in its own; false gives the rows from the cursor
--- on no heading, as for a summary after the last section. Only a
--- document's are kept, drawn by render
---@field fragment fun(win: ncurses.Window, bg: integer|nil)|nil starts a fragment of the
--- status bar, while a view draws its status (ui/statusbar.lua)

--- The context of a view or detail kind that has `rows` rows to draw in.
---@param id string
---@param vs hub.ViewState
---@param net string|nil
---@param rows integer
---@return hub.ViewContext
function M.context(id, vs, net, rows)
    return {
        id = id,
        vs = vs,
        net = net,
        rows = rows,
        cols = tty_width,
        add_click = clicks.add,
        add_button = clicks.button,
        add_disclosure = clicks.disclosure,
        add_chip = clicks.chip,
        add_segments = clicks.segments,
        chip_gap = clicks.chip_gap,
        keep_heading = function() end,
    }
end

-- Draw everything, top to bottom, into a pad `width` columns wide and at
-- least `least` rows tall that doubles until it holds it all, or reaches
-- the limit. Returns the rows used, never past the limit, so a pad made
-- taller than the limit (the detail pane's rule goes below its content)
-- doesn't grow with each draw.
---@param pad ncurses.Window
---@param width integer
---@param least integer
---@param render_into fun(win: ncurses.Window)
---@return integer
local function draw_grown(pad, width, least, render_into)
    local height, y, x
    local h, w = ncurses.getmaxyx(pad)
    if h < least or w ~= width then pad:wresize(math.max(h, least), width) end
    repeat
        clicks.restart()
        pad:werase()
        draw.normal(pad)
        render_into(pad)
        height = ncurses.getmaxyx(pad)
        y, x = ncurses.getyx(pad)
        -- a cursor on the last row may mean rows were lost
        local full = y >= height - 1 and height < document_limit
        if full then
            pad:wresize(math.min(height * 2, document_limit), width)
        end
    until not full
    return math.min(x > 0 and y + 1 or y, document_limit)
end

-- Record the page size and scroll limit of a document for the paging keys
-- (ui/keymap.lua), and keep its scroll in range.
---@param vs table
---@param used integer
---@param rows integer
---@param pins boolean a kept heading may cover the first row
local function set_paging(vs, used, rows, pins)
    -- a page repeats one row of the last
    vs.page = math.max(1, rows - (pins and 2 or 1))
    vs.max_scroll = math.max(0, used - rows)
    vs.scroll = math.max(0, math.min(vs.scroll, vs.max_scroll))
end

--- What document drew and shows.
---@class hub.DocumentFrame
---@field used integer rows of content
---@field rows integer screen rows the content takes, at most ctx.rows
---@field first integer the first row of content shown, from 1
---@field last integer the last one
---@field hscroll integer columns scrolled past
---@field below integer the pad's first row after the content drawn

--- Draw a document, a view's or a detail kind's, into its pad and place
--- its clicks, shown from row vs.scroll in the ctx.rows screen rows from
--- `at`. A `wide` record's rows don't wrap: it is drawn across the pad's
--- width and shown from column vs.hscroll.
---
--- A record draws it all with render(ctx, win), or only the rows shown
--- with rows(ctx) (ui/details/init.lua). Once a heading it keeps
--- (ctx.keep_heading, or the pinned row of rows) has scrolled off, the
--- last of them above the rows shown takes the top row, covering the row
--- there. That row was in sight a row of scrolling earlier, and so each
--- row scrolled brings one more into sight at the bottom.
---
--- Returns the frame, and the refresh to do, of the rows shown: the rest
--- of the screen is blank already.
---@param record table
---@param ctx hub.ViewContext
---@param pad ncurses.Window
---@param at integer
---@return hub.DocumentFrame
---@return fun()
function M.document(record, ctx, pad, at)
    local vs, limit = ctx.vs, ctx.rows
    local width = record.wide and M.width or tty_width
    local hscroll = record.wide and math.max(0, math.min(vs.hscroll or 0, M.width - tty_width)) or 0
    vs.hscroll = hscroll

    local used, draw_row, pinned
    -- each {row, from}: the heading of the rows from `from`, or false
    local headings = {}
    if record.rows then
        used, draw_row, pinned = record.rows(ctx)
    else
        local marked = {}
        ctx.keep_heading = function(win, row)
            local y = ncurses.getyx(win)
            if row == nil then row = y end
            table.insert(headings, {row = row, from = (not row or marked[row]) and y or row})
            if row then marked[row] = true end
        end
        used = draw_grown(pad, width, limit, function(win)
            headings, marked = {}, {}
            record.render(ctx, win)
        end)
    end

    local rows = math.min(used, limit)
    local can_pin = (pinned or headings[1]) and rows >= 2 and used > rows
    set_paging(vs, used, rows, can_pin)
    local top = vs.scroll

    local pin -- the heading's row in the pad
    local shown -- rows of content on the screen
    local pad_top, below = top, used
    if draw_row then
        -- of the first row under it
        local draw_pin = can_pin and top > 0 and pinned(top + 2)
        if draw_pin then
            pin = 0
            top = top + 1
        end
        pad_top, below = pin and 1 or 0, rows
        shown = math.min(rows - pad_top, used - top)
        -- the rows shown, and two to spare: for the detail pane's rule,
        -- and for the cursor after the last column
        local h, w = ncurses.getmaxyx(pad)
        if h ~= rows + 2 or w ~= width then pad:wresize(rows + 2, width) end
        clicks.restart()
        pad:werase()
        if draw_pin then
            pad:wmove(0, 0)
            draw.normal(pad)
            draw_pin(pad)
        end
        for y = pad_top, pad_top + shown - 1 do
            pad:wmove(y, 0)
            draw.normal(pad)
            draw_row(pad, top + 1 + y - pad_top)
        end
    elseif can_pin then
        -- that of the first row under it, unless that row is a heading
        for _, h in ipairs(headings) do
            if h.from > top + 1 then break end
            if not h.row or h.row <= top then pin = h.row or nil end
        end
        -- one on the first row shown is in sight already
        if pin == top then pin = nil end
        if pin then
            top = top + 1
            pad_top = top
        end
    end

    local first = pin and at + 1 or at
    shown = shown or math.min(pin and rows - 1 or rows, used - top)
    -- the kept heading's clicks too, a table's sort buttons
    if pin then clicks.place(pin, 1, at, hscroll, true) end
    clicks.place(pad_top, shown, first, hscroll)

    local frame = {
        used = used, rows = rows, first = top + 1, last = top + shown, hscroll = hscroll, below = below,
    }
    return frame, function()
        if pin then pad:pnoutrefresh(pin, hscroll, at, 0, at, tty_width - 1) end
        if shown > 0 then
            pad:pnoutrefresh(pad_top, hscroll, first, 0, first + shown - 1, tty_width - 1)
        end
    end
end

return M
