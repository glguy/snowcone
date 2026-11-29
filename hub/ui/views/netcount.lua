-- Users per address range (/nettrack).
--
-- A tracker's + lists its ranges and - folds them; x removes a tracker
-- or a range.
--
-- View state: expanded (the trackers listed by range).

local dashboard <const> = require 'hub.ui.dashboard'
local draw      <const> = require 'hub.ui.draw'
local nettrack  <const> = require 'hub.features.snotice.nettrack'
local scrub     <const> = require 'hub.lib.scrub'
local stores    <const> = require 'hub.features.snotice.stores'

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

local function ordermask(a, b)
    if a.addrlen ~= b.addrlen then return a.addrlen < b.addrlen end
    if a.network ~= b.network then return a.network < b.network end
    return (a.tailbyte or 0) < (b.tailbyte or 0)
end

local function render_entry(win, y, name, count, nested)
    win:wmove(y, 0)
    if nested then
        win:waddstr(string.format('%43s┘  ', scrub(name)))
    else
        draw.bold(win)
        win:waddstr(string.format('%44s  ', scrub(name)))
        draw.bold_(win)
    end
    dashboard.add_population(win, count)
    win:waddstr '  '
end

return {
    id = 'netcount',
    title = 'netcount',
    scope = 'net',
    feature = 'snotice',

    render = function(ctx, win)
        local S = dashboard.stores(ctx, win)
        if not S then return end
        local vs = ctx.vs
        vs.expanded = vs.expanded or {}

        draw.magenta(win)
        draw.bold(win)
        win:wmove(0, 37)
        win:waddstr 'Network  Count  Actions'
        draw.normal(win)

        local y = 1
        for _, name in ipairs(sorted_keys(S.net_trackers)) do
            if y + 1 >= ctx.rows then break end
            local tracker = S.net_trackers[name]
            draw.cyan(win)
            render_entry(win, y, name, nettrack.total(tracker))
            ctx.add_chip(win, 'x', function() stores.remove_tracker(ctx.net, name) end, 'danger')
            ctx.chip_gap(win)
            if vs.expanded[name] then
                draw.yellow(win)
                ctx.add_chip(win, '-', function() vs.expanded[name] = nil end)
                for _, label in ipairs(sorted_keys(tracker, ordermask)) do
                    y = y + 1
                    if y + 1 >= ctx.rows then break end
                    draw.blue(win)
                    render_entry(win, y, label, tracker[label].count, true)
                    ctx.add_chip(win, 'x', function() stores.remove_tracker(ctx.net, name, label) end, 'danger')
                end
            else
                draw.green(win)
                ctx.add_chip(win, '+', function() vs.expanded[name] = true end)
            end
            y = y + 1
        end
    end,

    status = function(ctx, win)
        dashboard.load_status(ctx, win, 'cliconn', 'conn')
    end,
}
