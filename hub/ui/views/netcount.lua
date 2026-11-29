-- Users per address range, from the servers file's net_tracks.
--
-- Each tracker is a row with its total; click it (▸) to list its ranges
-- under it (▾), and again to fold them. A range's TRACE MASKTRACEs the
-- users in it, in the detail pane (disabled unless opered on an ircd that
-- has MASKTRACE); its →cliconn shows cliconn with a prefilter for the
-- range.
--
-- View state: scroll, expanded (the trackers listed by range).

local address_range <const> = require 'hub.lib.address_range'
local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.dashboard'
local draw      <const> = require 'hub.ui.draw'
local nettrack  <const> = require 'hub.features.snotice.nettrack'
local queries   <const> = require 'hub.features.queries'
local scrub     <const> = require 'hub.lib.scrub'
local theme     <const> = require 'hub.ui.theme'

local function sorted_keys(t, less)
    local keys = {}
    for k in pairs(t) do table.insert(keys, k) end
    if less then
        table.sort(keys, function(x, y) return less(t[x], t[y]) end)
    else
        table.sort(keys)
    end
    return keys
end

local function width(text)
    return utf8.len(text) or #text
end

-- Text padded on the right to a width
local function pad(text, w)
    return text .. string.rep(' ', math.max(0, w - width(text)))
end

-- Headers as a table's: bold in the heading color on the modern theme,
-- blue on the classic
local function heading(win)
    local color = theme.text 'heading'
    if color then
        ncurses.colorset(color, select(2, draw.base(win)), win)
        draw.bold(win)
    else
        draw.blue(win)
    end
end

-- The trackers by name, each with its ranges in order when expanded, and
-- the width of the name column: the widest tracker or range shown, after
-- its marker or branch
local function rows_of(S, expanded)
    local rows, w = {}, width 'Network' + 2
    for _, name in ipairs(sorted_keys(S.net_trackers)) do
        local tracker = S.net_trackers[name]
        local row = {name = scrub(name), key = name, tracker = tracker}
        w = math.max(w, 2 + width(row.name))
        if expanded[name] then
            row.ranges = {}
            for _, label in ipairs(sorted_keys(tracker, address_range.less)) do
                table.insert(row.ranges, tracker[label])
                w = math.max(w, 4 + width(scrub(label)))
            end
        end
        table.insert(rows, row)
    end
    return rows, w
end

local function render_tracker(ctx, win, row, w)
    local vs = ctx.vs
    local open = row.ranges ~= nil
    draw.cyan(win)
    draw.bold(win)
    ctx.add_button(win, pad((open and '▾ ' or '▸ ') .. row.name, w), function()
        vs.expanded[row.key] = not open or nil
    end, true)
    draw.bold_(win)
    win:waddstr '  '
    dashboard.add_population(win, nettrack.total(row.tracker))
    if not open then
        local n = 0
        for _ in pairs(row.tracker) do n = n + 1 end
        draw.muted(win)
        win:waddstr(string.format('  %d %s', n, n == 1 and 'range' or 'ranges'))
    end
    draw.normal(win)
    win:waddstr '\n'
end

local function render_range(ctx, win, range, last, w, can_trace)
    local label = range.label
    draw.muted(win)
    win:waddstr(last and '  └ ' or '  ├ ')
    draw.normal(win)
    win:waddstr(pad(scrub(label), w - 4), '  ')
    dashboard.add_population(win, range.count)
    win:waddstr '  '
    ctx.add_chip(win, 'TRACE', function()
        queries.masktrace(ctx.net, '*@' .. label)
    end, can_trace and 'warn' or 'disabled')
    win:waddstr ' '
    ctx.add_button(win, '→cliconn', function()
        control.view_state('cliconn').prefilter = 'ip ' .. label
        control.set_view 'cliconn'
    end, true)
    win:waddstr '\n'
end

return {
    id = 'netcount',
    title = 'netcount',
    scope = 'net',
    feature = 'snotice',
    document = true,

    render = function(ctx, win)
        local S = dashboard.stores(ctx, win)
        if not S then return end
        local vs = ctx.vs
        vs.expanded = vs.expanded or {}

        if next(S.net_trackers) == nil then
            win:waddstr "No address ranges: the servers file's net_tracks names them\n"
            return
        end

        local rows, w = rows_of(S, vs.expanded)
        heading(win)
        win:waddstr(pad('  Network', w), '  Count  Actions\n')
        draw.normal(win)

        local can_trace = queries.can_masktrace(ctx.net)
        for _, row in ipairs(rows) do
            render_tracker(ctx, win, row, w)
            for i, range in ipairs(row.ranges or {}) do
                render_range(ctx, win, range, i == #row.ranges, w, can_trace)
            end
        end
    end,

    status = function(ctx, win)
        dashboard.load_status(ctx, win, 'cliconn', 'conn')
    end,
}
