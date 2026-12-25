-- Every network at a glance, in configuration order, shelved ones too:
-- a row each under a heading, ▶ marking the current one.
--
-- A row's phase (→ the one it is headed for, when another), how long it
-- has been in it, its connection attempt, the countdown to a scheduled
-- reconnect (retry), its lag, the lines the rate limit holds back
-- (sendq) and its nick; then its transport, or the current step while
-- connecting, or in red why it is down; and a restart pending.
--
-- Click a name to make it the current network and open its page
-- (/session). The filter matches a network's name, phase or nick.
--
-- View state: scroll, hscroll, filter.

local clock   <const> = require 'hub.runtime.clock'
local control <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.views.dashboard'
local draw    <const> = require 'hub.ui.draw'
local matching <const> = require 'hub.lib.matching'
local scrub   <const> = require 'hub.lib.scrub'

local phase_color <const> = {
    connected = draw.green,
    idle = draw.red,
}

return {
    id = 'networks',
    title = 'networks',
    scope = 'global',
    filter = true,
    document = true,
    wide = true,

    render = function(ctx, win)
        local current = control.current_net()
        local now = clock.now()

        draw.heading(win)
        ctx.keep_heading(win)
        win:waddstr(string.format('  %-16s %-18s %7s %7s %5s %7s %5s %-16s %s\n',
            'Network', 'Phase', 'For', 'Attempt', 'Retry', 'Lag', 'Sendq', 'Nick', 'Transport'))
        draw.normal(win)

        local pattern = control.filter(ctx.id)
        local shown = false
        for _, id in ipairs(control.net_ids()) do
            local rec = HUB.state.nets[id]
            ---@type string the phase as shown
            local phase = rec.phase
            if rec.target ~= 'connected' and rec.target ~= rec.phase then
                phase = phase .. '→' .. rec.target
            elseif rec.shelved and rec.phase == 'idle' then
                phase = 'shelved'
            end
            local irc = rec.irc
            if not (matching.safematch(id, pattern) or matching.safematch(phase, pattern)
                or irc and irc.nick and matching.safematch(irc.nick, pattern)) then
                goto continue
            end
            shown = true
            win:waddstr(id == current and '▶ ' or '  ')
            draw.bold(win)
            ctx.add_button(win, string.format('%-16.16s', id), function()
                control.set_current_net(id)
                control.set_view 'session'
            end, true)
            draw.normal(win)
            win:waddstr ' '

            local color = phase_color[rec.phase] or draw.yellow
            color(win)
            -- by cells: a phase headed elsewhere has a →
            win:waddstr(draw.cell(phase, 18))
            draw.normal(win)

            local retry = '-'
            if rec.reconnect_timer and rec.reconnect_at then
                retry = string.format('%.0fs', math.max(0, rec.reconnect_at - now))
            end
            local queued = rec.sendq and #rec.sendq.lines or 0
            win:waddstr(string.format(' %7s %7d %5s %7s %5s ',
                draw.duration(now - rec.since),
                rec.attempt,
                retry,
                rec.lag and string.format('%.3f', rec.lag) or '-',
                queued > 0 and queued or '-'),
                draw.cell(irc and irc.nick and scrub(irc.nick) or '-', 16), ' ')
            -- a network that is down says why, in place of its transport;
            -- one that is connecting shows its current step
            if rec.closed and not rec.conn then
                draw.red(win)
                win:waddstr(scrub(rec.closed.text))
                draw.normal(win)
            else
                win:waddstr(scrub(rec.step or rec.transport or '-'))
            end

            if rec.restart_pending then
                draw.yellow(win)
                win:waddstr '  restart pending: /reconnect'
                draw.normal(win)
            end
            win:waddstr '\n'
            ::continue::
        end
        if not shown then dashboard.empty(ctx, win, 'No networks') end
    end,
}
