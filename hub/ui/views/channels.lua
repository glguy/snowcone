-- New channels, flooders and spambots: a row a nick, under a heading
-- with the legend of the marks.
--
-- A row's time and nick, then the channels it was flagged in, newest
-- last: * for one it created, † for flooding, ◆ for a spambot. Past the
-- last five, older channels are only counted, by mark.
--
-- Clicks: the nick and each channel shown open their panes, as /nickinfo
-- and /chaninfo show them. The filter matches the nick or a channel.
-- Tab offers the nicks shown.
--
-- View state: scroll, hscroll, filter.

local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.views.dashboard'
local draw      <const> = require 'hub.ui.draw'
local matching  <const> = require 'hub.lib.matching'
local scrub     <const> = require 'hub.lib.scrub'
local stores    <const> = require 'hub.features.snotice.stores'
local talk      <const> = require 'hub.ui.talk'

local CREATE, FLOODER, SPAMBOT <const> = stores.CREATE, stores.FLOODER, stores.SPAMBOT

-- The nicks of the rows drawn last, for Tab to offer
local shown = {}

local function draw_entry(ctx, win, entry)
    draw.green(win)
    win:waddstr ' '
    local _, x = ncurses.getyx(win)
    talk.draw_name(ctx, win, ctx.net, entry.nick, draw.cut(scrub(entry.nick), 16))
    draw.pad_from(win, x, 16)

    local channels, flags = entry.channels, entry.flags
    local n = #channels
    local limit = 5
    local skipped = math.max(0, n - limit)

    -- older channels are only counted
    if skipped > 0 then
        local creates, floods, spambots = 0, 0, 0
        for i = 1, skipped do
            if flags[i] & CREATE ~= 0 then creates = creates + 1 end
            if flags[i] & FLOODER ~= 0 then floods = floods + 1 end
            if flags[i] & SPAMBOT ~= 0 then spambots = spambots + 1 end
        end
        if creates > 0 then draw.yellow(win) win:waddstr(' ' .. creates .. '*') end
        if floods > 0 then draw.red(win) win:waddstr(' ' .. floods .. '†') end
        if spambots > 0 then draw.white(win) win:waddstr(' ' .. spambots .. '◆') end
    end

    for i = skipped + 1, n do
        local flag = flags[i]
        draw.cyan(win)
        win:waddstr ' '
        talk.draw_name(ctx, win, ctx.net, channels[i])
        if flag & CREATE ~= 0 then draw.yellow(win) win:waddstr '*' end
        if flag & FLOODER ~= 0 then draw.red(win) win:waddstr '†' end
        if flag & SPAMBOT ~= 0 then draw.white(win) win:waddstr '◆' end
    end
end

return {
    id = 'channels',
    title = 'channels',
    scope = 'net',
    feature = 'snotice',
    filter = true,

    names = function() return shown end,

    render = function(ctx, win)
        shown = {}
        local S = dashboard.stores(ctx, win)
        if not S then return end

        draw.heading(win)
        win:waddstr 'Time     Nick             Channels'
        draw.normal(win)
        draw.yellow(win)
        win:waddstr '  * create'
        draw.red(win)
        win:waddstr '  † flood'
        draw.white(win)
        win:waddstr '  ◆ spambot'
        draw.normal(win)
        draw.mark_cut(win, ctx.vs, 0)

        local pattern = control.filter(ctx.id)
        local show
        if pattern then
            show = function(entry)
                if matching.safematch(entry.nick, pattern) then return true end
                for _, c in ipairs(entry.channels) do
                    if matching.safematch(c, pattern) then return true end
                end
                return false
            end
        end
        draw.draw_rotation(win, ctx.vs, 1, math.max(1, ctx.rows - 1), S.new_channels, show,
            function(w, entry)
                table.insert(shown, entry.nick)
                draw_entry(ctx, w, entry)
            end)
    end,

    status = function(ctx, win)
        dashboard.load_status(ctx, win, 'cliconn', 'conn')
    end,
}
