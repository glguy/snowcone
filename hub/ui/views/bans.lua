-- Bans (K-Lines, D-Lines, X-Lines and RESVs), unbans and kills.
--
-- A ban that has ended says how, expired or removed, in place of its
-- duration, and its mask is muted; a removal also has a row of its own,
-- unkline, undline, unxline or unresv, where it happened in the stream.
--
-- Click a row to show its entry in the detail pane
-- (ui/details/ban.lua), where a ban in force is removed. The entry the
-- pane shows has its mask drawn as a button would be; [ and ] show the
-- row before or after it, as the filter shows them, scrolled into view
-- when it is off screen ([ with none shown starts at the newest).
--
-- View state: scroll, filter, reveal (an entry to scroll to on the next
-- frame, unless it is on screen).

local control    <const> = require 'hub.ui.control'
local dashboard  <const> = require 'hub.ui.dashboard'
local draw       <const> = require 'hub.ui.draw'
local manager    <const> = require 'hub.net.manager'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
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

-- The entries drawn in the last frame, to scroll only to one that wasn't
local drawn = setmetatable({}, {__mode = 'k'})

-- The entry the ban pane shows, if it does
local function shown_entry()
    local detail = control.detail()
    return detail and detail.kind == 'ban' and detail.data.entry or nil
end

-- Which entries the view shows: all, or those the filter matches
local function shown_filter(ctx)
    local pattern = control.filter(ctx.id)
    if pattern then
        return function(entry) return stores.ban_matches(entry, pattern) end
    end
end

-- Show the entry before the shown one (`older`), or the one after it,
-- among those the view shows; with none shown, older starts at the newest
local function step(ctx, older)
    local S = ctx.net and stores.get(ctx.net)
    if not S then return end
    local show = shown_filter(ctx)
    local current = shown_entry()
    local list, at = {}, nil
    -- newest first
    for entry in OrderedMap.each(S.klines) do
        if not show or show(entry) then
            table.insert(list, entry)
            if entry == current then at = #list end
        end
    end
    local pick
    if at then
        pick = list[older and at + 1 or at - 1]
    elseif older then
        pick = list[1]
    end
    if not pick then return end
    control.open_detail('ban', ctx.net, {entry = pick})
    ctx.vs.reveal = pick
end

local function has_store(ctx)
    return ctx.net ~= nil and manager.enabled(ctx.net, 'snotice')
end

local keys <const> = {
    {key = '[', help = 'show the entry before in the pane', when = has_store, run = function(ctx) step(ctx, true) end},
    {key = ']', help = 'show the entry after in the pane', when = has_store, run = function(ctx) step(ctx, false) end},
}

local function draw_entry(ctx, win, entry)
    drawn[entry] = true
    -- the whole row, time and all, shows the entry in the pane
    local y = ncurses.getyx(win)
    ctx.add_click(y, 0, ctx.cols, function() control.open_detail('ban', ctx.net, {entry = entry}) end)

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

    -- the mask's width is where the cursor went drawing it, as scrubbing
    -- and wide characters make its cells differ from its bytes
    local _, x = ncurses.getyx(win)
    if entry.ended then
        draw.muted(win)
    else
        (palette[entry.kind] or draw.normal)(win)
    end
    -- the entry the pane shows, as the buffer view draws the inspected
    -- message's sender
    local shown = entry == shown_entry()
    if shown then draw.reversevideo(win) end
    win:waddstr(scrub(entry.mask))
    if shown then draw.reversevideo_(win) end
    local _, x2 = ncurses.getyx(win)
    win:waddstr(string.rep(' ', math.max(0, 30 - (x2 - x))) .. ' ')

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

        local vs = ctx.vs
        local show = shown_filter(ctx)
        local rows = math.max(0, ctx.rows - 2)
        local reveal = vs.reveal
        if reveal then
            vs.reveal = nil
            if not drawn[reveal] then
                draw.scroll_to(vs, rows, S.klines, show, function(entry) return entry == reveal end)
            end
        end
        for entry in pairs(drawn) do drawn[entry] = nil end
        draw.draw_rotation(win, vs, 1, rows, S.klines, show, function(w, entry)
            draw_entry(ctx, w, entry)
        end)
        dashboard.action_bar(ctx, win, ctx.rows - 1)
    end,

    keys = keys,

    status = function(ctx, win)
        dashboard.load_status(ctx, win, 'cliconn', 'conn')
    end,
}
