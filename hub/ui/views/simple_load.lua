-- Rates per name since the client started: K-Lines by the operator who
-- set them (banload), and filter hits by the server that reported them
-- (spamload).
--
-- A table under a heading kept on the top row: first the total of every
-- name, then each name, by name, with its 1, 5 and 15 minute averages
-- (bold once they span that long) and the last minute, newest first.
--
-- Clicks: in banload an operator's →bans shows the bans view filtered by
-- that operator; in spamload a server's name opens its pane
-- (ui/details/server.lua). The filter matches a name.
--
-- View state: scroll, filter.

local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.dashboard'
local draw      <const> = require 'hub.ui.draw'
local matching  <const> = require 'hub.lib.matching'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

-- The cells draw_load takes: three averages, then the graph in brackets
local averages_header <const> = string.format('%5s %5s %5s ', '1m', '5m', '15m')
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

-- The names the filter matches, by name, and the cells of the widest
-- name, total or heading
local function rows_of(tracker, pattern, spec)
    local names = {}
    local cells = math.max(draw.width(spec.heading), draw.width(spec.total))
    for name in pairs(tracker.detail) do
        if matching.safematch(name, pattern) then
            table.insert(names, name)
            cells = math.max(cells, draw.width(scrub(name)))
        end
    end
    table.sort(names)
    return names, cells
end

local function make_view(spec)
    return {
        id = spec.id,
        title = spec.id,
        scope = 'net',
        feature = 'snotice',
        document = true,

        render = function(ctx, win)
            local S = dashboard.stores(ctx, win)
            if not S then return end
            local tracker = S.trackers[spec.tracker]
            local names, cells = rows_of(tracker, control.filter(ctx.id), spec)

            draw.heading(win)
            ctx.keep_heading(win)
            win:waddstr(draw.cell(spec.heading, cells), ' ', averages_header,
                spec.action and draw.cell('Last minute', graph_cells) .. ' Actions' or 'Last minute', '\n')
            draw.normal(win)

            draw.bold(win)
            win:waddstr(draw.cell(spec.total, cells), ' ')
            draw.normal(win)
            dashboard.draw_load(win, tracker.global)
            win:waddstr '\n'

            for _, name in ipairs(names) do
                spec.name(ctx, win, name, cells)
                win:waddstr ' '
                dashboard.draw_load(win, tracker.detail[name])
                if spec.action then
                    win:waddstr ' '
                    spec.action(ctx, win, name)
                end
                win:waddstr '\n'
            end
            if not names[1] then
                draw.muted(win)
                win:waddstr(spec.empty, '\n')
                draw.normal(win)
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
