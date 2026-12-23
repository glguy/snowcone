-- Drawing shared by the dashboard views: tables of rates, populations, a
-- table's line when it has no rows, the action bar for K-Line staging,
-- and the load in the status bar. Not a view itself; ui/init.lua lists
-- the views.

local config_schema <const> = require 'hub.runtime.config_schema'
local control  <const> = require 'hub.ui.control'
local draw     <const> = require 'hub.ui.draw'
local loadavg  <const> = require 'hub.lib.loadavg'
local manager       <const> = require 'hub.net.manager'
local oper     <const> = require 'hub.features.oper'
local queries  <const> = require 'hub.features.queries'
local scrub    <const> = require 'hub.lib.scrub'
local stores   <const> = require 'hub.features.snotice.stores'
local tables   <const> = require 'hub.ui.table'
local topology <const> = require 'hub.features.topology'

local M = {}

--- The notice stores of the view's network, or nil after drawing why not.
function M.stores(ctx, win)
    if not ctx.net then
        win:waddstr 'No network selected\n'
        return nil
    end
    if not manager.enabled(ctx.net, 'snotice') then
        win:waddstr(ctx.net .. ' does not have the snotice feature\n')
        return nil
    end
    return stores.get(ctx.net)
end

--- The topology of the view's network (empty without the feature).
function M.topology(ctx)
    return topology.get(ctx.net)
end

local function average_text(load, i)
    return string.format('%.2f', load[i])
end

-- An average over i minutes, bold once it spans them
local function draw_average(win, load, i)
    if load.n >= 60 * i then draw.bold(win) end
    win:waddstr(average_text(load, i))
    draw.bold_(win)
end

-- The last minute's graph, in brackets
local function draw_graph(win, load)
    win:waddstr '['
    draw.underline(win)
    win:waddstr(loadavg.graph(load))
    draw.underline_(win)
    win:waddstr ']'
end

-- The column of the average over i minutes
local function average(header, i)
    return {
        header = header, right = true, width = 5,
        text = function(row) return average_text(row.load, i) end,
        key = function(row) return row.load[i] end,
        paint = function(win, row)
            if row.color then row.color(win) end
            draw_average(win, row.load, i)
            draw.normal(win)
        end,
    }
end

--- The columns (ui/table.lua) of a rate: its 1, 5 and 15 minute averages
--- and the last minute's graph, under the heading `graph`. A row's rate is
--- its `load`, drawn in the color its `color` sets, if any.
---@param graph string
---@return table ... four columns
function M.load_columns(graph)
    return average('1m', 1), average('5m', 5), average('15m', 15), {
        header = graph, unsorted = true,
        text = function(row) return '[' .. loadavg.graph(row.load) .. ']' end,
        paint = function(win, row)
            if row.color then row.color(win) end
            draw_graph(win, row.load)
            draw.normal(win)
        end,
    }
end

--- Draw a document view's table (ui/table.lua): its heading, kept on the
--- top row; `total`, a row that stays above the rest, if any; and the
--- rows, by name until a heading is clicked, the name being the first
--- column and rows alike in another being by it.
---@param columns table[]
---@param rows table[] each with its name, and its load
---@param total table|nil
function M.draw_table(ctx, win, columns, rows, total)
    table.sort(rows, function(x, y) return x.name < y.name end)
    local sorts = ctx.vs.sorts or {}
    ctx.vs.sorts = sorts
    -- the order the rows came in is by name too: say so
    if sorts[ctx.id] == false then sorts[ctx.id] = nil end
    local by_name = {column = 1, descending = false}
    local layout, shown = tables.of(rows, columns, rows, nil, tables.sort_of(sorts, ctx.id, by_name))
    ctx.keep_heading(win)
    tables.draw_header(win, layout, sorts, ctx.id, by_name)
    win:waddstr '\n'
    if total then
        tables.draw_row(win, layout, total, ctx.net)
        win:waddstr '\n'
    end
    for _, row in ipairs(shown) do
        tables.draw_row(win, layout, row, ctx.net)
        win:waddstr '\n'
    end
end

--- A user count, thousands in bold, or ?, aligned right in `cells` (5).
---@param win ncurses.Window
---@param pop integer|nil
---@param cells integer|nil
function M.add_population(win, pop, cells)
    local text = pop and tostring(pop) or '?'
    win:waddstr(string.rep(' ', (cells or 5) - #text))
    if #text > 3 then
        draw.bold(win)
        win:waddstr(text:sub(1, -4))
        draw.bold_(win)
    end
    win:waddstr(text:sub(-3))
end

--- Status bar segment: a tracker's global load.
function M.load_status(ctx, win, label, which)
    if not (ctx.net and manager.enabled(ctx.net, 'snotice')) then return end
    local tracker = stores.get(ctx.net).trackers[which]
    ctx.fragment(win)
    draw.magenta(win)
    win:waddstr(label .. ' ')
    local load = tracker.global
    for _, i in ipairs {1, 5, 15} do
        win:waddstr(string.rep(' ', 5 - #average_text(load, i)))
        draw_average(win, load, i)
        win:waddstr ' '
    end
    draw_graph(win, load)
    draw.normal(win)
end

--- The line a table shows without rows: `text`, saying why it has none,
--- or while the view's filter is on, that the filter matches nothing.
function M.empty(ctx, win, text)
    draw.muted(win)
    win:waddstr(control.filter(ctx.id) and 'Nothing matches the filter' or text, '\n')
    draw.normal(win)
end

--- Draw function for a color name, or nil.
function M.color(name)
    if name and config_schema.colors[name] then return draw[name] end
end

-- Action bar ==========================================================

local show_cycle <const> = {
    reason = {'org', 'ip'},
    org = {'asn', 'reason'},
    asn = {'ip', 'org'},
    ip = {'reason', 'asn'},
}

local show_labels <const> = {reason = 'REASON', org = ' ORG  ', asn = ' ASN  ', ip = '  IP  '}

--- The bottom row of the connection views: what the reason column shows,
--- the K-Line settings, and a staged K-Line with its buttons. An unban is
--- staged and sent from its ban's pane (ui/details/ban.lua).
function M.action_bar(ctx, win, y)
    local net = ctx.net
    if not (net and manager.enabled(net, 'oper')) then return end
    local O = oper.get(net)
    local settings = O.settings
    local vs = ctx.vs

    win:wmove(y, 0)
    draw.bold(win)

    -- the colors set before neutral chips show on the classic theme
    draw.yellow(win)
    local shown = vs.show_reasons or 'reason'
    ctx.add_chip(win, show_labels[shown], function(shifted)
        vs.show_reasons = show_cycle[shown][shifted and 2 or 1]
    end)
    ctx.chip_gap(win)

    -- disabled while there is no filter to clear
    ctx.add_chip(win, 'CLEAR FILTER', function() vs.filter = nil end, vs.filter and 'accent' or 'disabled')
    ctx.chip_gap(win)

    draw.cyan(win)
    ctx.add_chip(win, settings.duration, function(shifted)
        oper.cycle_duration(net, shifted)
    end)
    ctx.chip_gap(win)

    draw.blue(win)
    ctx.add_chip(win, settings.trust_uname and '~' or '=', function()
        oper.toggle_trust(net)
    end)
    ctx.chip_gap(win)

    ctx.add_chip(win, settings.add_freeze and 'FR' or '  ', function()
        oper.toggle_freeze(net)
    end, settings.add_freeze and (settings.tag and 'danger' or 'warn') or nil)
    ctx.chip_gap(win)

    draw.magenta(win)
    local reasons = oper.reasons(net)
    local reason = reasons[settings.reason] or reasons[1]
    ctx.add_chip(win, string.format('%-7s', reason.name), function(shifted)
        oper.cycle_reason(net, shifted)
    end)
    ctx.chip_gap(win)

    ctx.add_chip(win, string.format('%-7s', settings.tag or 'no tag'), function(shifted)
        oper.cycle_tag(net, shifted)
    end)

    local staged = O.staged
    if staged and staged.action == 'kline' then
        ctx.chip_gap(win)
        draw.green(win)
        ctx.add_chip(win, 'CANCEL KLINE', function()
            oper.cancel(net)
            vs.highlight = nil
        end)
        ctx.chip_gap(win)
        local freeze = oper.freeze_account(net)
        local text = string.format('KLINE %s %s %s%s',
            staged.count and tostring(staged.count) or '?',
            staged.nick or '*',
            staged.mask,
            freeze and ' FREEZE ' .. freeze or '')
        ctx.add_chip(win, scrub(text), function() oper.commit(net) end,
            oper.can_send(net) and 'danger' or 'disabled')
        ctx.chip_gap(win)
        ctx.add_chip(win, 'TRACE', function() oper.trace(net) end,
            queries.can_masktrace(net) and 'warn' or 'disabled')
    end

    draw.normal(win)
    draw.mark_cut(win, vs, y)
end

return M
