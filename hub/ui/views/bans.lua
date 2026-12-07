-- Bans (K-Lines, D-Lines, X-Lines and RESVs), unbans and kills.
--
-- A table: time, operator, kind, duration, mask, then the users hit and
-- the reason, cut at the window's edge. A ban that has ended says how,
-- expired, removed or replaced (by another on its mask), in place of its
-- duration, and its mask is muted; a removal also has a row of its own,
-- unkline, undline, unxline or unresv, where it happened in the stream.
--
-- Click a row to show its entry in the detail pane
-- (ui/details/ban.lua), where a ban in force is removed; a removal's
-- shows the ban it removed, when the store had it. The row shown has its
-- mask drawn as a button would be; [ and ] show the row before or after
-- it, as the filter shows them, scrolled into view when it is off screen
-- ([ with none shown starts at the newest).
--
-- q, w, e and r show bans in force, ended bans and removals, every kind,
-- or kills, with the filter or without.
--
-- View state: scroll, filter, kind_filter ('active', 'ended', 'kills' or
-- nil for all), reveal (an entry to scroll to on the next frame, unless
-- it is on screen).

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

-- The row whose entry the ban pane shows, if it does: a removal's row
-- shows the ban it removed
local function shown_row()
    local detail = control.detail()
    if detail and detail.kind == 'ban' then
        return detail.data.row or detail.data.entry
    end
end

-- Show a row's entry in the pane
local function show_row(ctx, row)
    control.open_detail('ban', ctx.net, {entry = row.removes or row, row = row})
end

-- What each kind filter shows: bans in force; ended bans and the rows of
-- their removals; kills
local kinds <const> = {
    active = function(entry)
        return not entry.ended and entry.kind ~= 'kill' and entry.kind ~= 'removed'
    end,
    ended = function(entry) return entry.ended ~= nil or entry.kind == 'removed' end,
    kills = function(entry) return entry.kind == 'kill' end,
}

-- Which entries the view shows: those of the kind filter, if set, that
-- the filter matches, if set
local function shown_filter(ctx)
    local pattern = control.filter(ctx.id)
    local kind = kinds[ctx.vs.kind_filter]
    if pattern and kind then
        return function(entry) return kind(entry) and stores.ban_matches(entry, pattern) end
    elseif pattern then
        return function(entry) return stores.ban_matches(entry, pattern) end
    else
        return kind
    end
end

-- Show the entry before the shown one (`older`), or the one after it,
-- among those the view shows; with none shown, older starts at the newest
local function step(ctx, older)
    local S = ctx.net and stores.get(ctx.net)
    if not S then return end
    local show = shown_filter(ctx)
    local current = shown_row()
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
    show_row(ctx, pick)
    ctx.vs.reveal = pick
end

local function has_store(ctx)
    return ctx.net ~= nil and manager.enabled(ctx.net, 'snotice')
end

local function kind_key(key, kind, help)
    return {key = key, help = help, when = has_store, run = function(ctx) ctx.vs.kind_filter = kind end}
end

local keys <const> = {
    kind_key('q', 'active', 'bans in force only'),
    kind_key('w', 'ended', 'ended bans and removals only'),
    kind_key('e', nil, 'every kind'),
    kind_key('r', 'kills', 'kills only'),
    {key = '[', help = 'show the entry before in the pane', when = has_store, run = function(ctx) step(ctx, true) end},
    {key = ']', help = 'show the entry after in the pane', when = has_store, run = function(ctx) step(ctx, false) end},
}

-- The kind column's words, and the kinds that are permanent without a
-- duration
local kind_names <const> = {
    kline = 'K-Line',
    dline = 'D-Line',
    xline = 'X-Line',
    resv = 'RESV',
    kill = 'kill',
}

-- Cells of the columns before the hits and reason, after the time
local oper_cells <const> = 12
local kind_cells <const> = 7
local duration_cells <const> = 9
local mask_cells <const> = 30

local header <const> = string.format('%-8s %-' .. oper_cells .. 's %-' .. kind_cells .. 's %-'
    .. duration_cells .. 's %-' .. mask_cells .. 's %s',
    'time', 'operator', 'kind', 'duration', 'mask', 'affected users and reason')

-- Text cut to the cells left on the row
local function clipped(ctx, win, text)
    local _, x = ncurses.getyx(win)
    local n = ctx.cols - x
    if n > 0 then win:waddstr(draw.cut(text, n)) end
end

-- Text padded with spaces to the cells it takes, which is where the
-- cursor went drawing it, as scrubbing and wide characters make its cells
-- differ from its bytes
local function padded(win, text, cells, color, shown)
    local _, x = ncurses.getyx(win)
    color(win)
    if shown then draw.reversevideo(win) end
    win:waddstr(text)
    if shown then draw.reversevideo_(win) end
    local _, x2 = ncurses.getyx(win)
    win:waddstr(string.rep(' ', math.max(0, cells - (x2 - x))) .. ' ')
end

local function draw_entry(ctx, win, entry)
    drawn[entry] = true
    -- the whole row, time and all, shows the entry in the pane
    local y = ncurses.getyx(win)
    ctx.add_click(y, 0, ctx.cols, function() show_row(ctx, entry) end)
    win:waddstr ' '

    local oper_name, oper_color
    if entry.oper and entry.oper:find '%.' then
        oper_name, oper_color = entry.oper:match '^(.-)%.', draw.yellow
    else
        oper_name, oper_color = entry.oper or '', draw.green
    end
    padded(win, draw.cut(scrub(oper_name), oper_cells), oper_cells, oper_color)

    if entry.undoes then
        padded(win, 'un' .. entry.undoes, kind_cells, palette.removed)
    else
        padded(win, kind_names[entry.kind] or entry.kind, kind_cells, palette[entry.kind] or draw.normal)
    end

    if entry.ended then
        padded(win, entry.ended, duration_cells, palette[entry.ended])
    elseif entry.duration then
        padded(win, oper.pretty_duration(entry.duration) or '', duration_cells, draw.yellow)
    elseif kind_names[entry.kind] and entry.kind ~= 'kill' then
        padded(win, 'permanent', duration_cells, draw.normal)
    else
        padded(win, '', duration_cells, draw.normal)
    end

    -- the entry the pane shows, as the buffer view draws the inspected
    -- message's sender
    padded(win, draw.cut(scrub(entry.mask), mask_cells), mask_cells,
        entry.ended and draw.muted or palette[entry.kind] or draw.normal,
        entry == shown_row())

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
        if entry.more_hits or i >= 50 then
            -- more nicks than the entry keeps by name
            draw.magenta(win)
            clipped(ctx, win, 'many affected ')
        elseif i < 8 then
            draw.normal(win)
            table.sort(xs)
            clipped(ctx, win, scrub(table.concat(xs, ' ')) .. ' ')
        else
            draw.magenta(win)
            clipped(ctx, win, string.format('%d nicks %d hits ', i, n))
        end
    end

    -- the reason in full is in the pane
    if entry.reason then
        draw.blue(win)
        clipped(ctx, win, scrub(entry.reason))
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
        draw.heading(win)
        clipped(ctx, win, header)
        draw.normal(win)

        local vs = ctx.vs
        local show = shown_filter(ctx)
        local rows = math.max(0, ctx.rows - 1)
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
    end,

    keys = keys,

    reset = function(vs)
        vs.kind_filter = nil
    end,

    modes = function(ctx)
        local names = {active = 'in force', ended = 'ended', kills = 'kills'}
        return {names[ctx.vs.kind_filter]}
    end,

    status = function(ctx, win)
        dashboard.load_status(ctx, win, 'cliconn', 'conn')
    end,
}
