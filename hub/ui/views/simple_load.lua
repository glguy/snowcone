-- Rates per name since the client started: K-Lines by the operator who
-- set them (banload), and filter hits by the server that reported them
-- (spamload).
--
-- A table under a heading kept on the top row: first the total of every
-- name, then each name, by name at first, with its 1, 5 and 15 minute averages
-- (bold once they span that long) and the last minute, newest first.
--
-- Click a column's heading to sort by it, again to reverse; ▲ or ▼
-- follows the one sorted by. The total stays first.
--
-- Clicks: in banload an operator's →bans shows the bans view filtered by
-- that operator; in spamload a server's name opens its pane
-- (ui/details/server.lua). The filter matches a name.
--
-- View state: scroll, filter, ordering (a column, nil for the name),
-- descending.

local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.views.dashboard'
local draw      <const> = require 'hub.ui.draw'
local matching  <const> = require 'hub.lib.matching'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

-- The cells of the graph draw_load draws after the averages, in brackets
local graph_cells <const> = 62

-- An operator's name, as text, and its →bans
local function operator_name(_, win, name, cells)
    win:waddstr(draw.cell(scrub(name), cells))
end

local function operator_action(ctx, win, name)
    ctx.add_button(win, '→bans', function()
        control.set_filter('bans', '^' .. matching.literal(name) .. '$')
        control.set_view 'bans'
    end, true)
end

-- A server's name, which opens its pane
local function server_name(ctx, win, name, cells)
    local _, x = ncurses.getyx(win)
    talk.draw_name(ctx, win, ctx.net, name, draw.cut(scrub(name), cells))
    draw.pad_from(win, x, cells)
end

-- The names the filter matches, as rows {name, load}, and the cells of
-- the widest name, total or heading
local function rows_of(tracker, pattern, spec)
    local rows = {}
    local cells = math.max(draw.width(spec.heading), draw.width(spec.total))
    for name, avg in pairs(tracker.detail) do
        if matching.safematch(name, pattern) then
            table.insert(rows, {name = name, load = avg})
            cells = math.max(cells, draw.width(scrub(name)))
        end
    end
    return rows, cells
end

local function make_view(spec)
    return {
        id = spec.id,
        title = spec.id,
        scope = 'net',
        feature = 'snotice',
        document = true,
        filter = true,

        render = function(ctx, win)
            local S = dashboard.stores(ctx, win)
            if not S then return end
            local tracker = S.trackers[spec.tracker]
            local rows, cells = rows_of(tracker, control.filter(ctx.id), spec)
            dashboard.sort(rows, dashboard.load_orderings, ctx.vs)

            draw.heading(win)
            ctx.keep_heading(win)
            dashboard.sort_heading(ctx, win, spec.heading, cells, 'name', 1)
            dashboard.sort_heading(ctx, win, '1m', 5, 'load1', 1, true)
            dashboard.sort_heading(ctx, win, '5m', 5, 'load5', 1, true)
            dashboard.sort_heading(ctx, win, '15m', 5, 'load15', 1, true)
            win:waddstr(spec.action and draw.cell('Last minute', graph_cells) .. ' Actions' or 'Last minute', '\n')
            draw.normal(win)

            draw.bold(win)
            win:waddstr(draw.cell(spec.total, cells), ' ')
            draw.normal(win)
            dashboard.draw_load(win, tracker.global)
            win:waddstr '\n'

            for _, row in ipairs(rows) do
                spec.name(ctx, win, row.name, cells)
                win:waddstr ' '
                dashboard.draw_load(win, row.load)
                if spec.action then
                    win:waddstr ' '
                    spec.action(ctx, win, row.name)
                end
                win:waddstr '\n'
            end
            if not rows[1] then
                dashboard.empty(ctx, win, spec.empty)
            end
        end,

        status = function(ctx, win)
            dashboard.load_status(ctx, win, 'cliconn', 'conn')
        end,
    }
end

return {
    make_view {
        id = 'banload',
        tracker = 'kline',
        heading = 'Operator',
        total = 'all K-Lines',
        empty = 'No operator has set a K-Line',
        name = operator_name,
        action = operator_action,
    },
    make_view {
        id = 'spamload',
        tracker = 'filter',
        heading = 'Server',
        total = 'all filter hits',
        empty = 'No server has reported a filter hit',
        name = server_name,
    },
}
