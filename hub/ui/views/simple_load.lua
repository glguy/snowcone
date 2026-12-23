-- Rates per name since the client started: K-Lines by the operator who
-- set them (banload), and filter hits by the server that reported them
-- (spamload).
--
-- A table under a heading kept on the top row: first the total of every
-- name, then each name, by name at first, with its 1, 5 and 15 minute
-- averages (bold once they span that long) and the last minute, newest
-- first.
--
-- Click a column's heading to sort by it, again to reverse, and once more
-- for the order by name; ▲ or ▼ follows the one sorted by. The total
-- stays first.
--
-- Clicks: in banload an operator's →bans shows the bans view filtered by
-- that operator; in spamload a server's name opens its pane
-- (ui/details/server.lua). The filter matches a name.
--
-- View state: scroll, filter, sorts (ui/table.lua).

local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.views.dashboard'
local draw      <const> = require 'hub.ui.draw'
local matching  <const> = require 'hub.lib.matching'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

-- The columns: the name, the rate, and what each name's row offers. The
-- total's row has neither a click nor an action.
local function columns_of(spec)
    local columns = {
        {
            header = spec.heading, width = draw.width(spec.total),
            text = function(row) return row.total or row.name end,
            paint = function(win, row)
                if row.total then draw.bold(win) end
                win:waddstr(scrub(row.total or row.name))
                draw.normal(win)
            end,
            click = function(row, net)
                return spec.click and not row.total and spec.click(row.name, net) or nil
            end,
        },
        dashboard.load_columns 'Last minute',
    }
    if spec.action then
        table.insert(columns, {
            header = 'Actions', unsorted = true, none = '',
            text = function(row) return not row.total and spec.action or nil end,
            click = function(row) return function() spec.act(row.name) end end,
        })
    end
    return columns
end

local function make_view(spec)
    local columns = columns_of(spec)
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
            local pattern = control.filter(ctx.id)
            local rows = {}
            for name, avg in pairs(tracker.detail) do
                if matching.safematch(name, pattern) then
                    table.insert(rows, {name = name, load = avg})
                end
            end
            dashboard.draw_table(ctx, win, columns, rows, {total = spec.total, load = tracker.global})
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
        action = '→bans',
        act = function(name)
            control.set_filter('bans', '^' .. matching.literal(name) .. '$')
            control.set_view 'bans'
        end,
    },
    make_view {
        id = 'spamload',
        tracker = 'filter',
        heading = 'Server',
        total = 'all filter hits',
        empty = 'No server has reported a filter hit',
        click = function(name, net) return talk.opener(net, name, true) end,
    },
}
