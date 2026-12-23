-- Drawing shared by the dashboard views: the columns of rates, populations, a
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

-- An average over i minutes, bold once it spans them, as pieces
local function average_pieces(load, i, color)
    return {{string.format('%.2f', load[i]), color = color, bold = load.n >= 60 * i}}
end

-- The last minute's graph, in brackets, as pieces
local function graph_pieces(load, color)
    return {{'[', color = color}, {loadavg.graph(load), color = color, underline = true}, {']', color = color}}
end

-- The column of the average over i minutes
local function average(header, i)
    return {
        header = header, right = true, width = 5,
        value = function(row) return row.load[i] end,
        cell = function(row) return average_pieces(row.load, i, row.color) end,
    }
end

--- The columns (ui/table.lua) of a rate: its 1, 5 and 15 minute averages
--- and the last minute's graph, under the heading `graph`. A row's rate is
--- its `load`, drawn in its `color`, if any.
---@param graph string
---@return hub.TableColumn ... four columns
function M.load_columns(graph)
    return average('1m', 1), average('5m', 5), average('15m', 15), {
        header = graph, unsorted = true,
        cell = function(row) return graph_pieces(row.load, row.color) end,
    }
end

--- A tracker's names that `matches` takes, each a row {name, load}, by
--- name.
---@param tracker table
---@param matches fun(name: string): boolean
---@return table[]
function M.load_rows(tracker, matches)
    local rows = {}
    for name, load in pairs(tracker.detail) do
        if matches(name) then table.insert(rows, {name = name, load = load}) end
    end
    table.sort(rows, function(x, y) return x.name < y.name end)
    return rows
end

--- A user count as pieces, thousands in bold.
---@param count integer
---@param color (fun(win: ncurses.Window))|nil
---@return hub.Piece[]
function M.population(count, color)
    local text = tostring(count)
    return {{text:sub(1, -4), color = color, bold = true}, {text:sub(-3), color = color}}
end

-- Draw pieces aligned right in 5 cells
local function draw_right(win, pieces)
    win:waddstr(string.rep(' ', 5 - draw.width(draw.pieces_text(pieces))))
    draw.draw_pieces(win, pieces)
end

--- Draw a user count, aligned right in 5 cells.
---@param win ncurses.Window
---@param count integer
---@param color (fun(win: ncurses.Window))|nil
function M.draw_population(win, count, color)
    draw_right(win, M.population(count, color))
end

--- Status bar segment: a tracker's global load.
function M.load_status(ctx, win, label, which)
    if not (ctx.net and manager.enabled(ctx.net, 'snotice')) then return end
    local load = stores.get(ctx.net).trackers[which].global
    ctx.fragment(win)
    draw.magenta(win)
    win:waddstr(label .. ' ')
    for _, i in ipairs {1, 5, 15} do
        draw_right(win, average_pieces(load, i, draw.magenta))
        win:waddstr ' '
    end
    draw.draw_pieces(win, graph_pieces(load, draw.magenta))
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
