-- A nick in the detail pane (/nickinfo, or a private buffer's name in the
-- status bar), from what the hub already knows, so it shows for a nick
-- that is gone too: its address and account from its newest message in
-- its private buffer, whether it is online and away (MONITOR, and
-- away-notify where it reaches), the channels we share with its prefix in
-- each (click one for its information), its typing, when it last spoke
-- and what is unseen.
--
-- [whois] asks the server for the rest, disabled while not connected;
-- [open|close] shows whether its private buffer is open, lit, and opens
-- it, as /talk does, or closes it, as /close does. →buffer, last, shows
-- the buffer when it isn't on screen already.
--
-- Detail data: {name}, the nick, which follows its changes of nick, shown
-- or in the pane's history; the detail keeps awaiting_whois, the id of the
-- task its [whois] started, until that task's reply comes.

local chat      <const> = require 'hub.features.chat'
local clock     <const> = require 'hub.runtime.clock'
local common    <const> = require 'hub.features.common'
local draw      <const> = require 'hub.ui.draw'
local fields    <const> = require 'hub.ui.fields'
local irc_model <const> = require 'hub.net.irc'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local queries   <const> = require 'hub.features.queries'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

local heading <const> = fields.heading
local label   <const> = fields.label
local key     <const> = fields.key
local words   <const> = fields.words

local M = {kind = 'nick'}

M.events = {
    ['chat.show_nick'] = function(ev) return ev.net, {name = ev.target} end,
}

function M.title(detail)
    return 'nick ' .. scrub(detail.data.name)
end

--- Whether a detail opening by event follows this one: the WHOIS its
--- [whois] asked for, by its task, so ← comes back here.
---@param detail hub.Detail this one
---@param kind string the kind opening
---@param net string|nil its network
---@param data any its data
---@return boolean
function M.awaits(detail, kind, net, data)
    if kind ~= 'whois' or net ~= detail.net or detail.awaiting_whois == nil then return false end
    if data.task ~= detail.awaiting_whois then return false end
    detail.awaiting_whois = nil
    return true
end

-- A nick's pane, shown or to go back to, follows the nick's changes
function M.subscribe(sub)
    sub.on('irc.nick', function(ev)
        local ui = HUB.state.ui
        local details = {ui.detail}
        for _, back in ipairs(ui.detail_back or {}) do table.insert(details, back) end
        for _, detail in ipairs(details) do
            if detail.kind == 'nick' and detail.net == ev.net
                and chat.fold(ev.net, detail.data.name) == chat.fold(ev.net, ev.old) then
                detail.data.name = ev.new
            end
        end
    end)
end

-- The newest message the nick sent in the buffer: any PRIVMSG or NOTICE
-- with a source not ours, so one from before a rename counts; while not
-- connected we don't know our nick, so only one from the nick itself
local function newest(net, irc, buffer, name)
    local name_key = chat.fold(net, name)
    return buffer and OrderedMap.find(buffer.messages, function(msg)
        if msg.nick == nil or not (msg.command == 'PRIVMSG' or msg.command == 'NOTICE') then
            return false
        end
        if irc then return not irc_model.is_me(irc, msg.nick) end
        return chat.fold(net, msg.nick) == name_key
    end)
end

-- When a message came, epoch seconds: its server-time tag, else its
-- arrival; nil for history without a tag
local function epoch(msg)
    if msg.tags and msg.tags.time then return irc_model.message_time(msg) end
    if msg.timestamp then return os.time() - math.floor(clock.now() - msg.timestamp) end
end

-- A time with how long ago it was, or the message's own time of day
local function when(win, msg)
    local t = epoch(msg)
    if not t then
        win:waddstr(msg.time or '?')
        return
    end
    local age = os.time() - t
    win:waddstr(draw.date(age < 86400 and '%H:%M:%S' or '%Y-%m-%d %H:%M:%S', t))
    key(win, 'ago')
    win:waddstr(draw.duration(age))
end

-- Whether it is online, and its away state when the server keeps it live
local function presence(win, irc, nick)
    label(win, 'presence')
    if not irc then
        win:waddstr 'not connected\n'
        return
    end
    -- a user record means a shared channel or MONITOR's online
    local user = irc_model.find_user(irc, nick)
    if user then
        draw.green(win)
        win:waddstr 'online'
        draw.normal(win)
        if user.away and irc_model.away_live(irc, nick) then
            key(win, 'away')
            draw.magenta(win)
            win:waddstr(type(user.away) == 'string' and scrub(user.away) or 'yes')
            draw.normal(win)
        end
    elseif irc_model.get_monitor(irc, nick) then
        draw.red(win)
        win:waddstr 'offline'
        draw.normal(win)
    else
        win:waddstr 'unknown'
    end
    win:waddstr '\n'
end

-- The channels we share with the nick, by name, each behind the nick's
-- highest prefix there
local function shared(ctx, win, irc, nick)
    local nick_key = irc_model.fold(irc, nick)
    local list = {}
    for _, channel in pairs(irc.channels) do
        local member = channel.members[nick_key]
        if member then
            local prefix = irc_model.member_prefix(irc, member)
            table.insert(list, {key = irc_model.fold(irc, channel.name), text = prefix .. scrub(channel.name),
                                name = channel.name})
        end
    end
    table.sort(list, function(a, b) return a.key < b.key end)
    local texts = {}
    for i, entry in ipairs(list) do texts[i] = entry.text end
    label(win, 'channels')
    words(ctx, win, 'channels', texts, function(w, text)
        if irc.prefix_to_mode[text:sub(1, 1)] then draw.yellow(w) end
    end, function(i)
        -- a channel opens its information; ← comes back
        return talk.opener(ctx.net, list[i].name, true)
    end)
end

function M.render(ctx, win)
    local net = ctx.net
    local name = ctx.vs.data.name
    local rec = net and HUB.state.nets[net]
    local irc = rec and rec.irc
    local chats = net and common.enabled(net, 'chat')
    local buffer = chats and chat.buffer(net, name) or nil
    local msg = newest(net, irc, buffer, name)

    heading(win, scrub(buffer and buffer.name or name))

    -- [whois], disabled while not connected, its reply followed so ← comes
    -- back; then the private buffer's state as one control, [open|close],
    -- the one it is in lit
    local vs = ctx.vs
    ctx.add_chip(win, 'whois', function()
        vs.awaiting_whois = queries.whois(net, name).id
    end, not common.connected(net) and 'disabled' or nil)
    ctx.chip_gap(win)
    ctx.add_segments(win, {
        {label = 'open', on = buffer ~= nil, disabled = not chats, action = function()
            if not chat.buffer(net, name) then chat.talk(net, name) end
        end},
        {label = 'close', on = buffer == nil, disabled = not chats, action = function()
            local open = chat.buffer(net, name)
            if open then chat.close(net, open.name) end
        end},
    })
    talk.buffer_link(ctx, win, net, buffer)
    win:waddstr '\n'

    label(win, 'address')
    if msg and msg.user and msg.host then
        win:waddstr(scrub(msg.user), '@', scrub(msg.host))
        draw.muted(win)
        win:waddstr '  as of their last message'
        draw.normal(win)
    else
        win:waddstr '-'
    end
    win:waddstr '\n'

    presence(win, irc, name)

    label(win, 'account')
    local account = msg and msg.tags and msg.tags.account
    if account then
        draw.cyan(win)
        win:waddstr(scrub(account))
        draw.normal(win)
        draw.muted(win)
        win:waddstr '  as of their last message'
        draw.normal(win)
    else
        win:waddstr '-'
    end
    win:waddstr '\n'

    if irc then shared(ctx, win, irc, name) end

    if buffer then
        local name_key = chat.fold(net, name)
        for _, entry in ipairs(chat.typing(net, buffer)) do
            if chat.fold(net, entry.nick) == name_key then
                label(win, 'typing')
                if entry.state == 'active' then draw.italic(win) end
                win:waddstr(entry.state, '\n')
                draw.normal(win)
                break
            end
        end
    end

    if msg then
        label(win, 'last')
        when(win, msg)
        win:waddstr '\n'
    end

    if buffer and buffer.activity > 0 then
        label(win, 'unseen')
        if buffer.mention then draw.magenta(win) else draw.yellow(win) end
        win:waddstr(tostring(buffer.activity), buffer.activity == 1 and ' message' or ' messages')
        draw.normal(win)
        if buffer.first_unseen then
            key(win, 'from')
            when(win, buffer.first_unseen)
        end
        if buffer.mention then
            draw.magenta(win)
            win:waddstr '  mention'
            draw.normal(win)
        end
        win:waddstr '\n'
    end
end

return M
