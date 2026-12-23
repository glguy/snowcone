-- The renderers of the detail pane, by kind, where the filter goes, and
-- the pane's frame: its content scrolled to fit, over the rule.
--
-- A renderer is {kind, render(ctx, win), title(detail), modes(ctx),
-- keys, keypress(ctx, key), filter, wide}, modes, keys and keypress as a
-- view's (lib/bindings.lua); ctx.vs is the detail record. It may also have
-- subscribe (see M.subscribe, under Events). One with `filter` set takes
-- the filter (C-s, /filter) while it is shown, and reads it with
-- control.filter(ctx.id), as a view does. A `wide` one draws rows that
-- don't wrap, which Left and Right scroll; the rest wrap at the terminal's
-- width (ctx.cols), as document views do.
--
-- A wide kind whose content can be long has rows(ctx) in place of render:
-- it returns how many rows there are and a function draw(win, i) of the
-- row i, drawn at the cursor, at the start of an empty row; only the rows
-- shown are drawn, so the content costs nothing past them and has no
-- limit. It may return a third, pinned(i): a function that draws the row
-- to keep above row i once scrolled (a table's header), or nil. That row
-- takes the pane's first row, and row i the next.
--
-- A kind may also name the events that open it: `events` maps a topic to
-- a function of the event that returns the detail's net and data. Private
-- data doesn't come by event; it opens with dispatch.open_detail.
--
-- A pane that asks for something whose reply opens another sets
-- vs.awaiting to {kind, task}: the kind that will open, and the id of the
-- task asking, which that detail's data names in its own `task`. The reply
-- then follows the pane, so ← comes back to it.
--
-- A kind that fails to draw is disabled until the next reload (disable_kind)
-- and the error logged as `origin` when the kind has one (a plugin's), else
-- as its name.

local clicks  <const> = require 'hub.ui.clicks'
local control <const> = require 'hub.ui.control'
local dispatch <const> = require 'hub.runtime.dispatch'
local draw    <const> = require 'hub.ui.draw'
local pads    <const> = require 'hub.ui.pads'
local fail    <const> = require 'hub.lib.fail'
local log     <const> = require 'hub.runtime.log'
local scrub   <const> = require 'hub.lib.scrub'
local theme   <const> = require 'hub.ui.theme'

local M = {}

---@type table<string, table>
M.kinds = {}
for _, m in ipairs {
    require 'hub.ui.details.accept',
    require 'hub.ui.details.ban',
    require 'hub.ui.details.certs',
    require 'hub.ui.details.channel',
    require 'hub.ui.details.command',
    require 'hub.ui.details.config',
    require 'hub.ui.details.error',
    require 'hub.ui.details.format',
    require 'hub.ui.details.jump',
    require 'hub.ui.details.keys',
    require 'hub.ui.details.listing',
    require 'hub.ui.details.message',
    require 'hub.ui.details.nick',
    require 'hub.ui.details.reply',
    require 'hub.ui.details.server',
    require 'hub.ui.details.value',
    require 'hub.ui.details.who',
    require 'hub.ui.details.whois',
    require 'hub.ui.details.whowas',
} do
    M.kinds[m.kind] = m
end

--- Disable a kind that failed to draw, as control.disable_view does a view.
---@param kind table
---@param err any
function M.disable_kind(kind, err)
    local name = kind.kind
    if M.kinds[name] ~= kind then return end -- disabled already
    M.kinds[name] = {kind = name, render = control.failed_render(name)}
    dispatch.dirty()
    dispatch.report(kind.origin or ('detail ' .. name), err)
end

--- What a filter applies to now: 'detail' while the pane shows a kind
--- that filters, else the current view's id, when it filters; when
--- neither does, a failure (lib/fail).
---@return string
function M.filter_target()
    local detail = control.detail()
    local kind = detail and M.kinds[detail.kind]
    if kind and kind.filter then return 'detail' end
    local view = control.current_view()
    if not view.filter then
        fail.raise(string.format('the %s view has no filter', view.title or view.id))
    end
    return view.id
end

-- The pane's frame ===================================================

--- A detail renderer gets the detail as its view state, and the pane's
--- rows.
---@param detail hub.Detail
---@param rows integer
---@return hub.ViewContext
function M.context(detail, rows)
    return pads.context('detail', detail, detail.net, rows)
end

-- Text of tags, by columns
local function tags_width(tags)
    local n = 0
    for _, tag in ipairs(tags) do n = n + draw.width(tag[1]) end
    return n
end

-- The title cut to fit room columns
local function fit_title(title, room)
    return draw.cut(title, math.max(1, room))
end

local function draw_tags(pad, tags)
    for _, tag in ipairs(tags) do
        tag[2](pad)
        pad:waddstr(tag[1])
        draw.normal(pad)
    end
end

-- The log keeps what its lines open until they roll off; DISCARD lets it
-- go now
local function discard(detail)
    log.forget_detail(detail.data)
    control.close_detail()
end

--- The pane's rule on the classic theme, at the cursor: a line with
--- [CLOSE], ←BACK and [DISCARD], then the title, its tags and the scroll
--- position.
local function rule(pad, detail, title, tags, position)
    draw.normal(pad)
    pad:waddstr '─'
    clicks.chip(pad, 'CLOSE', control.close_detail)
    if control.can_go_back() then
        pad:waddstr '─'
        clicks.button(pad, '←BACK', control.back_detail, true)
    end
    if log.holds_detail(detail.data) then
        pad:waddstr '─'
        clicks.chip(pad, 'DISCARD', function() discard(detail) end)
    end
    pad:waddstr '─ '

    local _, title_x = ncurses.getyx(pad)
    title = fit_title(title, tty_width - title_x - tags_width(tags) - tags_width(position) - 1)
    draw.bold(pad)
    pad:waddstr(title)
    draw.bold_(pad)
    draw_tags(pad, tags)
    draw_tags(pad, position)
    pad:waddstr ' '
    local _, x = ncurses.getyx(pad)
    pad:waddstr(string.rep('─', math.max(0, tty_width - x)))
end

--- The pane's rule on the modern theme, at the cursor: a band of the
--- status bar's colors with × (to close), ← (to go back) and the title
--- and its tags on the left, as a Mac window has them, and the scroll
--- position and DISCARD on the right.
local function band(pad, detail, title, tags, position)
    local surface, text = theme.surface()
    draw.set_base(pad, text, surface)
    draw.normal(pad)
    pad:waddstr ' '
    clicks.chip(pad, '×', control.close_detail)
    pad:waddstr ' '
    if control.can_go_back() then
        clicks.button(pad, '←', control.back_detail, true)
        pad:waddstr ' '
    end

    local held = log.holds_detail(detail.data)
    local right = tags_width(position) + 1
    if held then right = right + clicks.chip_width 'DISCARD' + 1 end

    local _, title_x = ncurses.getyx(pad)
    title = fit_title(title, tty_width - title_x - tags_width(tags) - right - 1)
    draw.bold(pad)
    pad:waddstr(title)
    draw.bold_(pad)
    draw_tags(pad, tags)

    local _, x = ncurses.getyx(pad)
    pad:waddstr(string.rep(' ', math.max(1, tty_width - right - x)))
    draw_tags(pad, position)
    pad:waddstr ' '
    if held then
        clicks.chip(pad, 'DISCARD', function() discard(detail) end)
        pad:waddstr ' '
    end
    draw.set_base(pad)
    draw.normal(pad)
end

--- Render the detail pane into `pad`, for the top of the screen: its
--- content, up to half the screen and scrolled by the paging keys
--- (sideways too, for a `wide` kind, whose rows don't wrap), over a rule
--- (a band on the modern theme) with a close button, a back button when
--- it followed a click from what it showed, DISCARD when a log line holds
--- it, its title, its modes, its filter and the rows shown. Returns the
--- rows it takes, and the refresh to do.
---@param detail hub.Detail
---@param kind table its renderer
---@param pad ncurses.Window
---@return integer rows
---@return fun()|nil refresh
function M.render(detail, kind, pad)
    local limit = (tty_height - 1) // 2 - 1
    if limit < 1 then return 0 end -- no room

    local ctx = M.context(detail, limit)
    local frame, refresh = pads.document(kind, ctx, pad, 0)
    local rows, rule_row, hscroll = frame.rows, frame.below, frame.hscroll
    -- the rule goes on the pad's row after the content, with a row to spare
    -- for the cursor after the last column
    local height, width = ncurses.getmaxyx(pad)
    if height < rule_row + 2 then pad:wresize(rule_row + 2, width) end

    -- the tags after the title, each text and its color, and the scroll
    -- position: the title is cut to leave them room on the screen
    local tags = {}
    if detail.net then table.insert(tags, {' ' .. detail.net, draw.cyan}) end
    for _, mode in ipairs(kind.modes and kind.modes(ctx) or {}) do
        local tag, value = mode, nil
        if type(mode) == 'table' then tag, value = mode[1], mode[2] end
        table.insert(tags, {' ' .. tag, draw.yellow})
        if value then table.insert(tags, {' ' .. value, draw.normal}) end
    end
    local filter = kind.filter and control.filter 'detail'
    if filter then
        table.insert(tags, {' filter ', draw.yellow})
        table.insert(tags, {scrub(string.format('%q', filter)), draw.normal})
    end
    local position = {}
    if detail.max_scroll > 0 then
        table.insert(position, {string.format(' rows %d-%d of %d', frame.first, frame.last, frame.used), draw.normal})
    end
    if hscroll > 0 then
        table.insert(position, {string.format(' cols +%d', hscroll), draw.normal})
    end
    local title = kind.title and kind.title(detail) or detail.kind

    -- the rule doesn't scroll sideways, and its buttons are ours
    clicks.own(nil)
    pad:wmove(rule_row, 0)
    if theme.surface() then
        band(pad, detail, title, tags, position)
    else
        rule(pad, detail, title, tags, position)
    end
    clicks.place(rule_row, 1, rows)

    return rows + 1, function()
        refresh()
        pad:pnoutrefresh(rule_row, 0, rows, 0, rows, tty_width - 1)
    end
end

-- Events =============================================================

-- Whether a detail opening by event is the reply that the pane shown asked
-- for (vs.awaiting). If so, the pane stops waiting for it.
local function answers(shown, kind, net, data)
    local awaiting = shown and shown.awaiting
    -- a plugin's kind may keep something else by the name
    if type(awaiting) ~= 'table' then return false end
    if awaiting.kind ~= kind or shown.net ~= net or awaiting.task ~= data.task then return false end
    shown.awaiting = nil
    return true
end

--- Open each kind on the events it names. A reply that the pane shown
--- asked for, such as the nick pane's WHOIS, follows it, so ← comes back;
--- anything else replaces it. A kind with subscribe(sub) subscribes to more.
---@param sub {on: fun(topic: string, fn: fun(ev: table))}
function M.subscribe(sub)
    for kind, m in pairs(M.kinds) do
        for topic, open in pairs(m.events or {}) do
            sub.on(topic, function(ev)
                local net, data = open(ev)
                if answers(control.detail(), kind, net, data) then
                    control.follow_detail(kind, net, data)
                else
                    control.open_detail(kind, net, data)
                end
            end)
        end
        if m.subscribe then m.subscribe(sub) end
    end
end

return M
