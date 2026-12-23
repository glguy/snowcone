-- A channel's information in the detail pane, read live from the model
-- (net/irc.lua): topic and who set it, creation time, modes, our own
-- prefix modes (op, voice, ...), members by rank (in italics when known to
-- be away; click one for its nick pane, ui/details/nick.lua), and the
-- list modes (bans, quiets, ...). [↻] asks the server for a list, or for
-- the topic or modes, again or for the first time.
--
-- A channel we aren't in shows its snapshot (net/irc.lua), with how old
-- each part is and no members; it lives as long as the channel's buffer,
-- or the connection.
--
-- [chanserv] asks ChanServ for INFO on the channel, disabled while not
-- connected; [join|part|close] shows whether we are in the channel and
-- whether its buffer is open, and moves between them; →buffer, last,
-- shows the buffer when it isn't on screen already.
--
-- A fetched list shows its count, which folds its entries under it (▸)
-- and opens them (▾), but for a search, which shows what it finds; [x]
-- removes an entry. The filter (C-s, /filter) shows only the members
-- and list entries that match, folded or not.
--
-- The channel's name, the members' counts and each list's row stay on the
-- top row while what is under them scrolls.
--
-- Detail data: {name}; the detail keeps the open lists in open_lists.

local chat      <const> = require 'hub.features.chat'
local clicks    <const> = require 'hub.ui.clicks'
local control   <const> = require 'hub.ui.control'
local draw      <const> = require 'hub.ui.draw'
local fields    <const> = require 'hub.ui.fields'
local irc_model <const> = require 'hub.net.irc'
local manager   <const> = require 'hub.net.manager'
local matching  <const> = require 'hub.lib.matching'
local queries   <const> = require 'hub.features.queries'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

local heading <const> = fields.heading
local label   <const> = fields.label
local key     <const> = fields.key
local words   <const> = fields.words

local M = {kind = 'channel', filter = true}

M.events = {
    ['chat.show_channel'] = function(ev) return ev.net, {name = ev.target} end,
}

function M.title(detail)
    return 'channel ' .. scrub(detail.data.name)
end

-- Names of the usual list modes
local list_names <const> = {b = 'bans', q = 'quiets', e = 'excepts', I = 'invex'}

-- A time with how long ago it was
local function when(win, t)
    win:waddstr(draw.date('%c', t))
    key(win, 'ago')
    win:waddstr(draw.duration(os.time() - (tonumber(t) or (0/0))))
end

-- The nick of a source, or the source
local function nick_of(source)
    return source:match '^[^!]*'
end

-- Names of the usual prefix modes
local prefix_names <const> = {q = 'owner', a = 'admin', o = 'op', h = 'halfop', v = 'voice'}

-- Our nick with its prefixes, colored as in the nick list, and what they are
local function ours(ctx, win, irc, channel)
    local member = irc.nick and irc_model.get_member(irc, channel, irc.nick)
    if not member then return end
    local prefixes, names = '', {}
    for i = 1, #irc.prefixes do
        local p = irc.prefixes:sub(i, i)
        local mode = irc.prefix_to_mode[p]
        if member.modes[mode] then
            prefixes = prefixes .. p
            table.insert(names, prefix_names[mode] or ('+' .. mode))
        end
    end
    label(win, 'you')
    if prefixes ~= '' and prefixes:sub(1, 1) == irc.prefixes:sub(1, 1) then
        draw.green(win)
    elseif prefixes ~= '' then
        draw.yellow(win)
    end
    if member.user.away then draw.italic(win) end
    talk.draw_name(ctx, win, ctx.net, member.user.nick, prefixes .. scrub(member.user.nick))
    draw.normal(win)
    key(win, 'as')
    win:waddstr(#names > 0 and table.concat(names, ', ') or 'member')
    win:waddstr '\n'
end

local function members(ctx, win, irc, channel, pattern)
    -- rank by the highest prefix, by PREFIX order; none ranks last
    local ranked = {}
    local counts = {}
    for _, member in pairs(channel.members) do
        local prefix, rank = irc_model.member_prefix(irc, member)
        counts[prefix] = (counts[prefix] or 0) + 1
        local nick = member.user.nick
        if not pattern or matching.safematch(nick, pattern) then
            table.insert(ranked, {
                rank = rank, text = prefix .. nick, nick = irc_model.fold(irc, nick),
                name = nick, away = member.user.away and true or false,
            })
        end
    end
    table.sort(ranked, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        return a.nick < b.nick
    end)

    local total = 0
    for _, n in pairs(counts) do total = total + n end
    ctx.keep_heading(win)
    label(win, 'members')
    win:waddstr(tostring(total))
    for i = 1, #irc.prefixes do
        local p = irc.prefixes:sub(i, i)
        if counts[p] then
            key(win, p)
            win:waddstr(tostring(counts[p]))
        end
    end
    win:waddstr '\n'

    local list = {}
    for i, entry in ipairs(ranked) do list[i] = scrub(entry.text) end
    label(win, pattern and 'matching' or 'nicks')
    words(ctx, win, 'members', list, function(w, text, i)
        local p = text:sub(1, 1)
        if irc.prefix_to_mode[p] then
            if p == irc.prefixes:sub(1, 1) then draw.green(w) else draw.yellow(w) end
        end
        if ranked[i].away then draw.italic(w) end
    end, function(i)
        -- a nick opens what we know of it; ← comes back here
        return talk.opener(ctx.net, ranked[i].name, true)
    end)
end

-- How long ago a snapshot's part came, after a value that ends in a space;
-- a joined channel has no such times
local function fetched(win, channel, what)
    local t = channel.fetched and channel.fetched[what]
    if t then
        draw.blue(win)
        win:waddstr 'fetched '
        draw.normal(win)
        win:waddstr(draw.duration(os.time() - t), ' ago ')
    end
end

-- How many cells fetched draws
local function fetched_width(channel, what)
    local t = channel.fetched and channel.fetched[what]
    if not t then return 0 end
    local ago = draw.duration(os.time() - t)
    return #'fetched ' + draw.width(ago) + #' ago '
end

local function list_mode(ctx, win, channel, mode, pattern)
    local name = channel.name
    local entries = channel.list_modes[mode]
    ctx.keep_heading(win)
    label(win, list_names[mode] or ('+' .. mode))
    if not entries then
        win:waddstr 'not fetched '
        ctx.add_chip(win, '↻', function() chat.fetch_list(ctx.net, name, mode) end)
        win:waddstr '\n'
        return
    end

    local sorted = {}
    for mask, entry in pairs(entries) do
        if not pattern or matching.safematch(mask .. ' ' .. (entry.who or ''), pattern) then
            table.insert(sorted, {mask = mask, who = entry.who, ts = tonumber(entry.ts)})
        end
    end
    -- newest first, when the server said when
    table.sort(sorted, function(a, b)
        if (a.ts or 0) ~= (b.ts or 0) then return (a.ts or 0) > (b.ts or 0) end
        return a.mask < b.mask
    end)

    local n = 0
    for _ in pairs(entries) do n = n + 1 end
    local count = pattern and string.format('%d of %d', #sorted, n)
        or string.format('%d %s', n, n == 1 and 'entry' or 'entries')
    local vs = ctx.vs
    local open = vs.open_lists and vs.open_lists[mode]
    -- a search shows what it finds, folded or not, so it folds nothing
    if n > 0 and not pattern then
        ctx.add_disclosure(win, open, count, function()
            vs.open_lists = vs.open_lists or {}
            vs.open_lists[mode] = not open or nil
        end)
    else
        win:waddstr(count)
    end
    win:waddstr ' '
    fetched(win, channel, mode)
    ctx.add_chip(win, '↻', function() chat.fetch_list(ctx.net, name, mode) end)
    win:waddstr '\n'

    if not (open or pattern) then return end
    for _, entry in ipairs(sorted) do
        win:waddstr(string.rep(' ', fields.width + 2))
        local mask = entry.mask
        ctx.add_chip(win, '×', function() chat.unset_list(ctx.net, name, mode, mask) end, 'danger')
        win:waddstr ' '
        draw.red(win)
        win:waddstr(scrub(entry.mask))
        draw.normal(win)
        if entry.who then
            key(win, 'by')
            talk.draw_name(ctx, win, ctx.net, nick_of(entry.who))
        end
        if entry.ts then
            key(win, 'on')
            win:waddstr(draw.date('%Y-%m-%d %H:%M', entry.ts))
        end
        win:waddstr '\n'
    end
end

-- [chanserv], whose reply comes as ChanServ's notices; then the
-- channel's state as one control, [join|part|close], the one it is
-- in lit: joined, which while not connected means the next connection
-- joins it; parted, with its buffer open; or closed, with none. Clicking
-- another moves there: join joins (opening the buffer, as /talk does),
-- part parts and keeps the buffer, or opens one without joining, and
-- close closes it, parting, as /close does. Not connected, part and close
-- only change what the next connection joins, and join is disabled. Then
-- →buffer to the buffer when it isn't on screen.
local function buttons(ctx, win, name)
    local net = ctx.net
    local chats = net and manager.enabled(net, 'chat')
    local joined = chats and chat.joined(net, name)
    local buffer = chats and chat.buffer(net, name) or nil
    local state = joined and 'join' or buffer and 'part' or 'close'
    local moves = {
        join = function() chat.talk(net, name) end,
        part = function()
            if joined then chat.part(net, name) else chat.open(net, name) end
        end,
        close = function() chat.close(net, buffer and buffer.name or name) end,
    }
    ctx.add_chip(win, 'chanserv', function()
        queries.services_info(net, name)
    end, not manager.connected(net) and 'disabled' or nil)
    ctx.chip_gap(win)
    local segments = {}
    for _, choice in ipairs {'join', 'part', 'close'} do
        local here = choice == state
        table.insert(segments, {
            label = choice,
            on = here,
            -- the state it is in stays lit, joined offline too
            disabled = not chats or (choice == 'join' and not here and not manager.connected(net)),
            action = function() if not here then moves[choice]() end end,
        })
    end
    ctx.add_segments(win, segments)
    talk.buffer_link(ctx, win, net, buffer)
    win:waddstr '\n'
end

function M.render(ctx, win)
    local name = ctx.vs.data.name
    local rec = ctx.net and HUB.state.nets[ctx.net]
    local irc = rec and rec.irc
    local channel = irc and irc_model.known_channel(irc, name)

    ctx.keep_heading(win, heading(win, scrub(channel and channel.name or name)))
    buttons(ctx, win, channel and channel.name or name)
    if not channel then
        if irc then
            win:waddstr 'Not in this channel: look without joining '
            ctx.add_chip(win, '↻', function() chat.channel_info(ctx.net, name) end)
            win:waddstr '\n'
        else
            win:waddstr 'Not connected\n'
        end
        return
    end
    ---@cast irc -nil the channel came from it
    local pattern = control.filter(ctx.id)
    local joined = irc_model.get_channel(irc, name) ~= nil

    label(win, 'topic')
    if channel.topic == nil then
        win:waddstr 'not fetched '
    elseif channel.topic == '' then
        win:waddstr 'none '
    else
        fields.text(ctx, win, channel.topic)
        -- what follows a long topic goes under it, not across the edge
        fields.fit(ctx, win, fetched_width(channel, 'topic') + clicks.chip_width '↻')
    end
    fetched(win, channel, 'topic')
    ctx.add_chip(win, '↻', function() chat.refresh_topic(ctx.net, name) end)
    win:waddstr '\n'
    if channel.topic_who then
        label(win, 'set by')
        talk.draw_name(ctx, win, ctx.net, nick_of(channel.topic_who))
        if channel.topic_time then
            key(win, 'on')
            when(win, channel.topic_time)
        end
        win:waddstr '\n'
    end

    label(win, 'created')
    if channel.creationtime then
        when(win, channel.creationtime)
    else
        win:waddstr '-'
    end
    win:waddstr '\n'

    -- setting modes as words, those with an argument as mode=argument
    label(win, 'modes')
    if channel.modes then
        local list = {}
        local flags = {}
        for flag in pairs(channel.modes) do table.insert(flags, flag) end
        table.sort(flags)
        for _, flag in ipairs(flags) do
            local arg = channel.modes[flag]
            table.insert(list, arg == true and flag or {flag, scrub(tostring(arg))})
        end
        if #list == 0 then
            win:waddstr '- '
        else
            for _, word in ipairs(list) do
                if type(word) == 'table' then
                    draw.cyan(win)
                    win:waddstr(word[1])
                    draw.muted(win)
                    win:waddstr '='
                    draw.normal(win)
                    win:waddstr(word[2], ' ')
                else
                    draw.cyan(win)
                    win:waddstr(word, ' ')
                    draw.normal(win)
                end
            end
        end
    else
        win:waddstr 'not known '
    end
    fetched(win, channel, 'modes')
    ctx.add_chip(win, '↻', function() chat.refresh_modes(ctx.net, name) end)
    win:waddstr '\n'

    if joined then
        ours(ctx, win, irc, channel)
        members(ctx, win, irc, channel, pattern)
    end

    for mode in irc.modes_A:gmatch '.' do
        list_mode(ctx, win, channel, mode, pattern)
    end
end

return M
