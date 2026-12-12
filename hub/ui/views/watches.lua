-- The connection watches (/addwatch and the network's `watches`), by
-- number, with their hit counts.
--
-- A watch's x removes it, and A, B and F turn its matching, beep and
-- flash on (capital) or off; →cliconn shows cliconn filtered by its
-- pattern.
--
-- View state: scroll.

local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.views.dashboard'
local draw      <const> = require 'hub.ui.draw'
local scrub     <const> = require 'hub.lib.scrub'
local stores    <const> = require 'hub.features.snotice.stores'

-- The columns of a watch's chips, x then A, B and F, with spaces between
local actions_width <const> = 15

local function toggle(ctx, win, watch, field, on, off)
    ctx.chip_gap(win)
    if watch[field] then
        ctx.add_chip(win, on, function() stores.set_watch_flag(watch, field, false) end, 'ok')
    else
        draw.yellow(win) -- for the classic theme's neutral chip
        ctx.add_chip(win, off, function() stores.set_watch_flag(watch, field, true) end)
    end
end

return {
    id = 'watches',
    title = 'watches',
    scope = 'net',
    feature = 'snotice',
    document = true,

    render = function(ctx, win)
        local S = dashboard.stores(ctx, win)
        if not S then return end

        if not S.watches[1] then
            draw.muted(win)
            win:waddstr "No watches: /addwatch adds one, and the network's watches configure them\n"
            draw.normal(win)
            return
        end

        draw.heading(win)
        ctx.keep_heading(win)
        win:waddstr 'Actions                  Watch Hits Pattern\n'
        draw.normal(win)

        for i, watch in ipairs(S.watches) do
            ctx.add_chip(win, 'x', function() stores.remove_watch(ctx.net, watch) end, 'danger')
            toggle(ctx, win, watch, 'active', 'A', 'a')
            toggle(ctx, win, watch, 'beep', 'B', 'b')
            toggle(ctx, win, watch, 'flash', 'F', 'f')
            draw.normal(win)
            -- the chips end at one column, gaps or none, under the header
            local _, x = ncurses.getyx(win)
            win:waddstr(string.rep(' ', math.max(1, actions_width + 1 - x)))
            ctx.add_button(win, '→cliconn', function()
                control.set_filter('cliconn', watch.pattern)
                control.set_view 'cliconn'
            end, true)
            win:waddstr(string.format(' %3d ', i))
            ;(dashboard.color(watch.color) or draw.red)(win)
            win:waddstr '◆'
            draw.blue(win)
            win:waddstr(string.format(' %4d', watch.hits))
            draw.normal(win)
            win:waddstr(' ', scrub(watch.pattern), '\n')
        end
    end,

    status = function(ctx, win)
        dashboard.load_status(ctx, win, 'cliconn', 'conn')
    end,
}
