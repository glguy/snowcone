-- Bans (K-Lines, D-Lines, X-Lines and RESVs), unbans and kills.
--
-- A ban that has ended says how, expired or removed, in place of its
-- duration, and its mask is muted; a removal also has a row of its own,
-- unkline, undline, unxline or unresv, where it happened in the stream.
--
-- Click an active K-Line's mask to stage removing it (TESTKLINE checks
-- it still applies), or a D-Line's to stage an undline. X-Lines and
-- RESVs are removed with /unxline and /unresv.

local control    <const> = require 'hub.ui.control'
local dashboard  <const> = require 'hub.ui.dashboard'
local draw       <const> = require 'hub.ui.draw'
local manager    <const> = require 'hub.net.manager'
local oper       <const> = require 'hub.features.oper'
local scrub      <const> = require 'hub.lib.scrub'
local stores     <const> = require 'hub.features.snotice.stores'

-- Colors of the kinds of entry, and of how a ban ended
local palette <const> = {
    kline = draw.red,
    dline = draw.cyan,
    xline = draw.yellow,
    resv = draw.white,
    kill = draw.magenta,
    removed = draw.green,
    expired = draw.yellow,
    replaced = draw.yellow,
}

local function draw_entry(ctx, win, entry)
    local oper_name
    if entry.oper and entry.oper:find '%.' then
        draw.yellow(win)
        oper_name = entry.oper:match '^(.-)%.'
    else
        draw.green(win)
        oper_name = entry.oper or ''
    end
    win:waddstr(string.format(' %-12.12s ', scrub(oper_name)))

    if entry.ended then
        palette[entry.ended](win)
        win:waddstr(string.format('%7s ', entry.ended))
    elseif entry.duration then
        draw.yellow(win)
        win:waddstr(string.format('%7s ', oper.pretty_duration(entry.duration) or ''))
    else
        draw.normal(win)
        win:waddstr(string.format('%7.7s ', entry.undoes and 'un' .. entry.undoes or entry.kind))
    end

    -- the mask's span is where the cursor went drawing it, as scrubbing
    -- and wide characters make its cells differ from its bytes
    local y, x = ncurses.getyx(win)
    if entry.ended then
        draw.muted(win)
    else
        (palette[entry.kind] or draw.normal)(win)
    end
    win:waddstr(scrub(entry.mask))
    local _, x2 = ncurses.getyx(win)
    win:waddstr(string.rep(' ', math.max(0, 30 - (x2 - x))) .. ' ')

    -- staging belongs to the oper feature, which shows what it stages
    local can_stage = not entry.ended and manager.enabled(ctx.net, 'oper')
    if can_stage and entry.kind == 'kline' then
        ctx.add_click(y, x, x2, function() oper.stage_unkline(ctx.net, entry.mask) end)
    elseif can_stage and entry.kind == 'dline' then
        ctx.add_click(y, x, x2, function() oper.stage_undline(ctx.net, entry.mask) end)
    end

    local hits = entry.hits
    if hits then
        local xs, i, n = {}, 0, 0
        for nick, hit in pairs(hits) do
            local v = hit.count
            i = i + 1
            n = n + v
            xs[i] = v > 1 and string.format('%s:%d', nick, v) or nick
            if i == 50 then break end
        end
        if entry.more_hits then
            -- more nicks than the entry keeps by name
            draw.magenta(win)
            win:waddstr 'many affected '
        elseif i < 8 then
            draw.normal(win)
            table.sort(xs)
            win:waddstr(scrub(table.concat(xs, ' ')) .. ' ')
        elseif i < 50 then
            draw.magenta(win)
            win:waddstr(string.format('%d nicks %d hits ', i, n))
        else
            draw.magenta(win)
            win:waddstr 'many affected '
        end
    end

    draw.blue(win)
    if entry.reason then
        win:waddstr(scrub(entry.reason))
    end
end

return {
    id = 'bans',
    title = 'bans',
    scope = 'net',
    feature = 'snotice',

    render = function(ctx, win)
        local S = dashboard.stores(ctx, win)
        if not S then return end
        draw.bold(win)
        draw.magenta(win)
        win:waddstr 'time     operator    duration mask                           affected users and reason'
        draw.bold_(win)

        local pattern = control.filter(ctx.id)
        local show
        if pattern then
            show = function(entry) return stores.ban_matches(entry, pattern) end
        end
        draw.draw_rotation(win, ctx.vs, 1, math.max(0, ctx.rows - 2), S.klines, show, function(w, entry)
            draw_entry(ctx, w, entry)
        end)
        dashboard.action_bar(ctx, win, ctx.rows - 1)
    end,

    reset = function(vs) vs.highlight = nil end,

    status = function(ctx, win)
        dashboard.load_status(ctx, win, 'cliconn', 'conn')
    end,
}
