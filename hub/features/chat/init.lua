-- Chat: buffers of messages per network and target, mentions and
-- history. This module routes messages to buffers, and is what the rest
-- of hub uses; its commands, in chat/commands.lua and chat/modes.lua
-- (with chat/masks.lua), build on it.
--
-- Parts, each requiring only those before it:
--
--   store.lua                           state, folding, finding buffers
--   channel_errors.lua, ctcp.lua        channel error numerics, CTCP replies
--   invite_replies.lua                  INVITE replies naming only the nick
--   config.lua, hide.lua, typing.lua    settings, hide rules, typing
--   buffers.lua                         what a buffer holds
--   history.lua, receipt.lua            chat history, our own lines
--   opening.lua                         opening and closing buffers
--   channels.lua                        asking about channels
--
-- State, state.features.chat[net] (hub.ChatState, chat/store.lua):
--
--   buffers    [folded target] = hub.ChatBuffer: name, lines (an
--              OrderedMap of hub.ChatLine, a message and what chat makes
--              of it, keyed by msgid when there is one), activity
--              (unseen messages), mention, first_unseen and typing
--              (chat/typing.lua)
--   pending    [label] = {[folded target] = {line, buffer}}: our labeled
--              PRIVMSG and NOTICE lines awaiting the server's reply
--              (chat/receipt.lua)
--   closing    [folded channel] = true: channels /close parted, whose
--              buffer goes when our PART comes back
--   composing  what we are writing and where, for our typing notices
--              (chat/typing.lua)
--   casemapping, history_bucket, ctcp_bucket: what the keys are folded
--              with, and the pacing of history requests and CTCP replies
--
-- Routing: channel messages go to the channel's buffer, private ones to
-- a buffer named for the other side when it has one, else to the inbox
-- (store.inbox), where each names its sender (line.peer) until a buffer
-- for the sender opens and takes it (chat/opening.lua). Only our doing
-- opens a nick's buffer, or its [[networks.buffers]] entry: a stranger's
-- message asks for no history or MONITOR. A private message with the
-- channel-context tag naming a channel we are in goes to that channel's
-- buffer, marked line.context: '>' from the sender to us, '<' from us to
-- the recipient (/wmsg sends one). Membership and identity changes go to
-- the channels they concern and the user's private buffer. Hidden
-- messages never count as activity or mentions.
--
-- Mentions: a channel message matching the mention settings is one; so
-- is every private message to us, except a CTCP request. A buffer's
-- configured settings ([[networks.buffers]], chat/config.lua) may give it
-- its own mention patterns or regexes, which in a private buffer replace
-- that rule, and with activity = false leave its messages other than
-- mentions seen. A line is marked line.mention only when its text
-- matches, so a private buffer doesn't have every message marked.
--
-- Sending: replies to CTCP requests (paced, except to staff), CHATHISTORY
-- for buffers but the inbox (chat/history.lua), MONITOR for private ones
-- (through net/monitor.lua), our typing (TAGMSG, chat/typing.lua), and
-- what the commands ask for, such as a channel's modes and topic
-- (chat/channels.lua). PRIVMSG and NOTICE go out only from commands and
-- talk mode. Bans, quiets and kicks go out at once, unlike oper's staged
-- K-Lines: they reach one channel and are easily undone. Our own PRIVMSG
-- and NOTICE lines are shown from irc.sent, and with labeled-response
-- await the server's reply (chat/receipt.lua).

local buffers        <const> = require 'hub.features.chat.buffers'
local bus            <const> = require 'hub.runtime.bus'
local casemap        <const> = require 'hub.lib.casemap'
local channel_errors <const> = require 'hub.features.chat.channel_errors'
local channels       <const> = require 'hub.features.chat.channels'
local clock          <const> = require 'hub.runtime.clock'
local common         <const> = require 'hub.features.common'
local config         <const> = require 'hub.features.chat.config'
local ctcp           <const> = require 'hub.features.chat.ctcp'
local hide           <const> = require 'hub.features.chat.hide'
local history        <const> = require 'hub.features.chat.history'
local invite_replies <const> = require 'hub.features.chat.invite_replies'
local irc_model      <const> = require 'hub.net.irc'
local log            <const> = require 'hub.runtime.log'
local manager        <const> = require 'hub.net.manager'
local message_text   <const> = require 'hub.lib.message_text'
local monitor        <const> = require 'hub.net.monitor'
local N              <const> = require 'hub.lib.numerics'
local opening        <const> = require 'hub.features.chat.opening'
local OrderedMap     <const> = require 'hub.lib.OrderedMap'
local ratelimit      <const> = require 'hub.lib.ratelimit'
local receipt        <const> = require 'hub.features.chat.receipt'
local send           <const> = require 'hub.net.send'
local store          <const> = require 'hub.features.chat.store'
local task           <const> = require 'hub.runtime.task'
local typing         <const> = require 'hub.features.chat.typing'

local M = {}

local query <const> = common.sender 'chat'

-- What the UI, notify and chat's commands use of its parts

M.name = store.name
M.get = store.get
M.fold = store.fold
M.name_matcher = store.name_matcher
M.buffer = store.buffer
M.is_channel = store.is_channel
M.is_server = store.is_server
M.is_server_name = store.is_server_name
M.inbox = store.inbox
M.is_inbox = store.is_inbox
M.settings = config.settings

M.open = opening.open
M.close = opening.close
M.part = opening.part
M.joined = opening.joined

M.look = buffers.look
M.dismiss = buffers.dismiss
M.find = buffers.find
M.line_of = buffers.line_of
M.newest = buffers.newest
M.holder = buffers.holder
M.next_buffer = buffers.next_buffer
M.unseen = buffers.unseen
M.last_speaker = buffers.last_speaker

M.hidden = hide.hidden

M.typing = typing.list

M.channel_info = channels.channel_info
M.refetch_observed = channels.refetch_observed
M.refresh_modes = channels.refresh_modes
M.refresh_topic = channels.refresh_topic
M.fetch_list = channels.fetch_list
M.unset_list = channels.unset_list

-- CTCP replies to non-staff that may go at once, and the seconds that earn
-- another; the burst stays below a typical rate limit's (5 lines)
M.ctcp_burst = 2
M.ctcp_interval = 20

-- Fold the keys again after the server announces its casemapping. Buffers
-- that come to fold alike merge into the one with more messages.
local function refold(net)
    local C = store.get(net)
    local irc = store.model(net)
    local casemapping = irc and irc.casemapping or 'rfc1459'
    if (C.casemapping or 'rfc1459') == casemapping then return end
    C.casemapping = casemapping
    local fold = function(s) return casemap.fold(casemapping, s) end

    local merged = {}
    for _, buffer in pairs(C.buffers) do
        local key = fold(buffer.name)
        local other = merged[key]
        if other then
            local keep, gone = other, buffer
            if OrderedMap.size(buffer.lines) > OrderedMap.size(other.lines) then
                keep, gone = buffer, other
            end
            keep.activity = keep.activity + gone.activity
            keep.mention = keep.mention or gone.mention
            merged[key] = keep
            log.add_net(net, 'chat', '%s and %s are one buffer now; %s keeps its messages',
                keep.name, gone.name, keep.name)
        else
            merged[key] = buffer
        end
        typing.refold(buffer, fold)
    end
    C.buffers = merged
    -- pending and closing belong to the connection, and the server names
    -- its casemapping before anything goes into them
end

-- Place a message in a buffer, opening it if need be, unless the hide
-- rules discard it; false when they do. `marks` are more of its line's
-- fields (hub.ChatLine): with `mention`, its text matched mention
-- settings, which marks the line itself. `counts` is 'mention' for one
-- that mentions us, as a private message can without that by being to us,
-- 'activity' for one that only counts as unseen, and nil for the rest.
-- Our own JOIN asks for its channel's history unpaced.
-- The inbox's messages go by their sender's settings and hide rules,
-- and it keeps which of them count, for them to go with the message to
-- the sender's buffer.
---@param counts 'mention'|'activity'|nil
---@param marks table|nil
local function add(net, target, msg, counts, marks)
    local mention, activity = counts == 'mention', counts ~= nil
    local line = buffers.line(msg, marks)
    local inbox = store.is_inbox(target)
    local named = inbox and line.peer or target
    if hide.discards(net, named, msg) then return false end
    local irc = store.model(net)
    local own_join = msg.command == 'JOIN' and irc ~= nil and irc_model.is_me(irc, msg.nick)
    local buffer = opening.open(net, target, msg.tags and msg.tags.time, own_join)
    local id = buffers.msgid(msg)
    -- a message the buffer already has, from history or a bouncer
    if id and buffers.find(buffer, id) then return true end
    buffers.insert(net, buffer, line)
    -- a hidden message never counts; a buffer configured with activity =
    -- false is unseen only by mentions
    local hidden = hide.hidden(line)
    if hidden then
        mention, activity = false, false
        line.mention = nil
    elseif activity and not mention then
        local settings = config.settings(net, named)
        if settings and settings.activity == false then activity = false end
    end
    if mention then
        buffer.mention = true
    end
    if activity then
        buffer.activity = buffer.activity + 1
        if inbox then
            buffer.counted = buffer.counted or setmetatable({}, {__mode = 'k'})
            buffer.counted[line] = mention and 'mention' or 'activity'
        end
    end
    if (mention or activity) and not buffer.first_unseen then
        buffer.first_unseen = line
    end
    bus.emit('chat.message', {net = net, target = target, msg = msg, mention = mention,
        activity = activity, hidden = hidden})
    return true
end

-- Routing =============================================================

-- Whether a private message from a nick goes to the inbox: the nick has
-- no buffer, and no [[networks.buffers]] entry asking for one
local function unsolicited(net, nick)
    return store.buffer(net, nick) == nil and config.settings(net, nick) == nil
end

-- Where a message belongs: channel messages in the channel, private ones
-- in a buffer named for the other side, unless they are meant to be
-- shown in a channel we are in (channel-context). Someone else's private
-- message to us goes to the inbox while its sender has no buffer; an
-- oper's broadcast to a mask doesn't. False when the hide rules discard
-- it.
local function route_chat(net, irc, statusmsg, target, text, msg)
    local nick = msg.nick
    -- mentions are matched on the text without formatting, as hide rules
    -- and filters are (lib/message_text.lua)
    local plain = message_text.plain(text)
    local context = not statusmsg and irc_model.channel_context(irc, target, msg.tags)
    -- ours, relayed by a bouncer from another client, echoed or replayed:
    -- never a mention, never unseen
    if nick and irc_model.is_me(irc, nick) then
        if context then
            return add(net, context, msg, nil, {context = '<'})
        end
        -- to a nick at its server, in the nick's buffer, where its replies go
        return add(net, irc_model.target_name(irc, target), msg)
    end

    if irc_model.is_channel_name(irc, target) then
        local matched = config.matches(config.mention(net, target), plain)
        return add(net, target, msg, matched and 'mention' or 'activity',
            {mention = matched or nil})
    end

    -- to us, to a broadcast mask ($$*.net), or to a nick we just left: in
    -- the sender's buffer, or the channel it is meant for; only one to us
    -- is a mention, unless that buffer has its own patterns or regexes,
    -- and never a CTCP request (VERSION, PING) other than an action. The
    -- message itself is marked only when its text matches mention
    -- settings, else every message there would be.
    local sender = nick or msg.source
    if sender then
        local buffer = context and nick and context or sender
        local ctcp_name = message_text.ctcp(text)
        local ctcp_request = ctcp_name and ctcp_name ~= 'ACTION'
        local own = config.own_mention(net, buffer)
        local mention, matched = false, false
        if not ctcp_request then
            matched = config.matches(config.mention(net, buffer), plain)
            if own then
                mention = matched
            else
                mention = irc_model.is_me(irc, target)
            end
        end
        local counts = mention and 'mention' or 'activity'
        local marks = {
            context = buffer == context and '>' or nil,
            mention = matched or nil,
        }
        if buffer == nick and irc_model.is_me(irc, target) and unsolicited(net, nick) then
            marks.peer = nick
            return add(net, store.inbox, msg, counts, marks)
        end
        return add(net, buffer, msg, counts, marks)
    end
    return true
end

-- Add a membership change to the buffers of the channels it concerns
local function to_channels(net, names, msg)
    for _, name in ipairs(names) do
        add(net, name, msg)
    end
end

local function to_user(net, nick, msg)
    if nick and store.buffer(net, nick) then
        add(net, nick, msg)
    end
end

local function channels_with(irc, nick)
    local key = irc_model.fold(irc, nick)
    local names = {}
    for _, channel in pairs(irc.channels) do
        if channel.members[key] then
            table.insert(names, channel.name)
        end
    end
    return names
end

-- Inbound =============================================================

local H = {}

-- Anyone can send us requests, and each reply spends the network's rate
-- limit, so only staff are always answered. Others share a small budget,
-- and get no reply while a reply would have to wait: requests can't build
-- a backlog in front of what the user sends. The budget is the network's,
-- not the sender's, since a flood can come from many nicks.
local function answer_ctcp(net, nick, staff, name, args)
    local h = ctcp[name]
    local response = h and h(args)
    if not response then return end
    if not staff then
        local C = store.get(net)
        local now = clock.now()
        local bucket = C.ctcp_bucket or now
        if ratelimit.wait(bucket, now, M.ctcp_burst, M.ctcp_interval) > 0
        or not send.ready(net) then
            return
        end
        C.ctcp_bucket = ratelimit.take(bucket, now, M.ctcp_interval)
    end
    query(net, 'NOTICE', nick, '\x01' .. name .. ' ' .. response .. '\x01')
end

function H.PRIVMSG(net, irc, msg)
    local prefix, target = irc_model.split_statusmsg(irc, msg[1])
    local text = msg[2]

    -- the request first, so a buffer the sender has shows our reply
    -- after it
    local kept = route_chat(net, irc, prefix, target, text, msg)

    -- answer only CTCP requests sent to us, not to a channel, and none
    -- the hide rules discard
    local name, args = message_text.ctcp(text)
    if name and kept and msg.nick and irc_model.is_me(irc, target) then
        answer_ctcp(net, msg.nick, msg.tags['solanum.chat/oper'] ~= nil, name:upper(), args)
    end
end

function H.NOTICE(net, irc, msg)
    -- server notices belong to the snotice feature (net/snote marks them)
    if msg[1] == '*' or msg.snote then return end
    local prefix, target = irc_model.split_statusmsg(irc, msg[1])
    route_chat(net, irc, prefix, target, msg[2], msg)
end

function H.WALLOPS(net, _, msg)
    local sender = msg.nick or msg.source
    if sender then
        add(net, sender, msg, 'activity')
    end
end
H.OPERWALL = H.WALLOPS

function H.JOIN(net, irc, msg)
    if irc_model.is_me(irc, msg.nick) then
        store.get(net).closing[store.fold(net, msg[1])] = nil
    end
    add(net, msg[1], msg)
end

function H.PART(net, irc, msg)
    local C = store.get(net)
    local key = store.fold(net, msg[1])
    if irc_model.is_me(irc, msg.nick) and C.closing[key] then
        C.closing[key] = nil
        local buffer = C.buffers[key]
        if buffer then opening.drop(net, key, buffer.name) end
        return
    end
    add(net, msg[1], msg)
end

function H.KICK(net, _, msg) add(net, msg[1], msg) end

function H.TOPIC(net, _, msg) add(net, msg[1], msg) end

function H.MODE(net, irc, msg)
    if irc_model.is_channel_name(irc, msg[1]) then
        add(net, msg[1], msg)
    end
end

-- QUIT and NICK carry the channels the user was in (net/handlers.lua)
function H.QUIT(net, _, msg)
    to_channels(net, msg.channels or {}, msg)
    to_user(net, msg.nick, msg)
end

-- The inbox's messages from a nick go to its buffer by the nick's new
-- name
local function rename_peer(net, from, to)
    local inbox = store.buffer(net, store.inbox)
    if not inbox then return end
    local key = store.fold(net, from)
    for line in OrderedMap.each(inbox.lines) do
        if line.peer and store.fold(net, line.peer) == key then line.peer = to end
    end
end

function H.NICK(net, _, msg)
    to_channels(net, msg.channels or {}, msg)
    if msg.nick and msg[1] then rename_peer(net, msg.nick, msg[1]) end
    local C = store.get(net)
    local old = msg.nick and store.fold(net, msg.nick)
    local buffer = old and C.buffers[old]
    if buffer then
        local new = store.fold(net, msg[1])
        if new ~= old and C.buffers[new] then
            -- a buffer for the new nick exists: keep both, unrenamed
            if not hide.discards(net, buffer.name, msg) then
                buffers.insert(net, buffer, buffers.line(msg))
            end
            return
        end
        buffer.name = msg[1]
        if new ~= old then
            C.buffers[old] = nil
            C.buffers[new] = buffer
            -- the buffer watches its nick by its new name
            monitor.release(net, 'chat', msg.nick)
            opening.watch(net, msg[1])
        end
        add(net, msg[1], msg)
        -- what names the buffer elsewhere (the UI's shown buffer, notify)
        -- follows it
        bus.emit('chat.rename', {net = net, from = msg.nick, to = msg[1]})
    end
end

local function user_change(net, irc, msg)
    if not msg.nick then return end
    to_channels(net, channels_with(irc, msg.nick), msg)
    to_user(net, msg.nick, msg)
end
H.ACCOUNT = user_change
H.CHGHOST = user_change
H.SETNAME = user_change

--- Errors about a channel, by numeric: which parameter names the
--- channel (chat/channel_errors.lua).
M.channel_errors = channel_errors

--- The replies to INVITE naming only the nick
--- (chat/invite_replies.lua).
M.invite_replies = invite_replies

-- Place a reply in the buffer of the channel its i-th parameter names,
-- when there is one
local function to_named_channel(net, irc, msg, i)
    local channel = msg[i]
    if channel and irc_model.is_channel_name(irc, channel) and store.buffer(net, channel) then
        add(net, channel, msg)
    end
end

local function channel_error(net, irc, msg)
    to_named_channel(net, irc, msg, M.channel_errors[msg.command])
end
for n in pairs(M.channel_errors) do
    H[n] = channel_error
end

-- "<client> <nick> <channel>": our INVITE went out. The channel's buffer
-- shows it, as it shows a refusal.
H[N.RPL_INVITING] = function(net, irc, msg)
    to_named_channel(net, irc, msg, 3)
end

-- "<nick> <channel>": with invite-notify, an op hears of others'
-- invites to the channel. Ours comes back too, and RPL_INVITING shows
-- it already; one inviting us isn't placed.
function H.INVITE(net, irc, msg)
    if irc_model.is_me(irc, msg.nick) or irc_model.is_me(irc, msg[1]) then return end
    to_named_channel(net, irc, msg, 2)
end

-- How long an INVITE's labeled reply is waited for
local invite_timeout_ms <const> = 30000

---@param t hub.Task
---@param label string the INVITE's
---@param channel string
local function invite_task(t, label, channel)
    local reply = t:wait_reply(label, invite_timeout_ms)
    -- chat may have been turned off for the network while we waited
    if not (reply and store.enabled(t.net)) then return end
    for _, msg in ipairs(reply) do
        if invite_replies[msg.command] and store.buffer(t.net, channel) then
            add(t.net, channel, msg)
        end
    end
end

--- Invite a nick to a channel. The replies naming the channel are placed
--- by it, and those naming only the nick (chat/invite_replies.lua) by the
--- INVITE's label, in the channel's buffer when there is one; without
--- labeled-response they stay in the console.
---@param net string
---@param nick string
---@param channel string
function M.invite(net, nick, channel)
    local label = send.send_request(net, 'INVITE', nick, channel)
    if label then
        task.spawn('invite', {net = net, owner = M.name}, invite_task, label, channel)
    end
end

-- "<client> <channel> <forward> :<reason>": the server joins us to
-- <forward> instead. Both buffers show it, and the UI follows to <forward>.
H[N.ERR_LINKCHANNEL] = function(net, irc, msg)
    local from, to = msg[2], msg[3]
    if not (from and to) then return end
    channel_error(net, irc, msg)
    add(net, to, msg)
    bus.emit('chat.forward', {net = net, from = from, to = to})
end

-- "<client> <channel> :<reason>": our line there was refused
H[N.ERR_CANNOTSENDTOCHAN] = function(net, irc, msg)
    receipt.on_refusal(net, irc, msg)
end

local function on_message(ev)
    if not store.enabled(ev.net) then return end
    local irc = store.model(ev.net)
    if not irc then return end
    if receipt.on_reply(ev.net, irc, ev.msg) then return end
    -- first, while the buffers are as they were before the message
    typing.handle(ev.net, irc, ev.msg)
    local h = H[ev.msg.command]
    if h then
        h(ev.net, irc, ev.msg)
    end
end

-- Our own messages, shown where they went; a labeled one awaits its reply
local function on_sent(ev)
    if not store.enabled(ev.net) then return end
    local msg = ev.msg
    if not message_text.is_chat(msg.command) then return end
    local irc = store.model(ev.net)
    if not irc then return end
    typing.on_sent(ev.net, msg)
    receipt.on_sent(ev.net, irc, msg)
end

-- Chat history arrives in batches, and so does a reply to a line with
-- several targets
local function on_batch(ev)
    if not store.enabled(ev.net) then return end
    receipt.on_batch_end(ev.net, ev.label)
    if ev.type ~= 'chathistory' then return end
    history.on_batch(ev)
end

-- After registration: history for the open buffers, and MONITOR for the
-- private ones
local function on_registered(ev)
    local net = ev.net
    if not store.enabled(net) then return end
    history.after_registration(net)
    opening.watch_all(net)
end

--- Check chat's part of a configuration: mentions, buffers and hide
--- rules, whose matching fields become lists.
---@param cfg table
function M.check_config(cfg)
    config.check(cfg)
    for _, net in ipairs(cfg.networks) do hide.check(net) end
end

function M.subscribe(sub)
    sub.on('irc.message', on_message)
    sub.on('irc.sent', on_sent)
    sub.on('irc.batch', on_batch)
    sub.on('net.registered', on_registered)
    -- labels start again on the next connection
    sub.on('net.closed', function(ev)
        if not store.enabled(ev.net) then return end
        local C = store.get(ev.net)
        receipt.settle_all(C)
        typing.reset(C)
        C.closing = {}
    end)
    sub.on('net.discarded', function(ev) common.drop_state(store.name, ev.net) end)
    sub.on('irc.isupport', function(ev)
        if ev.key == 'CASEMAPPING' and store.enabled(ev.net) then refold(ev.net) end
    end)
end

-- Talking =============================================================

--- Open a buffer to talk in: join a channel we aren't in, monitor a nick.
function M.talk(net, target)
    local irc = manager.connected(net)
    opening.open(net, target)
    if irc then
        if irc_model.is_channel_name(irc, target) then
            if not irc_model.get_channel(irc, target) then
                query(net, 'JOIN', target)
            end
        end
    end
end

-- Send a line, with tags when there are any
-- text is typed: too long, or offline, it is a failure (send.send_typed)
local function send_line(net, tags, command, target, text)
    send.send_typed(net, tags, command, target, text)
end

--- Send a message to a target, with client tags (+reply and the like)
--- when given.
---@param tags table<string, string>|nil
function M.say(net, target, text, tags)
    send_line(net, tags, 'PRIVMSG', target, text)
end

--- Send a notice to a target.
---@param tags table<string, string>|nil
function M.notice(net, target, text, tags)
    send_line(net, tags, 'NOTICE', target, text)
end

--- Send an action (CTCP ACTION, /me in other clients) to a target.
---@param tags table<string, string>|nil
function M.action(net, target, text, tags)
    send_line(net, tags, 'PRIVMSG', target, '\x01ACTION ' .. text .. '\x01')
end

--- Why a network won't take a client-only tag, named with its +, or nil
--- when it will: message-tags isn't enabled, or CLIENTTAGDENY denies it.
---@param net string
---@param tag string
---@return string|nil
function M.client_tag_refusal(net, tag)
    local rec = HUB.state.nets[net]
    local irc = rec and rec.irc
    local name = tag:gsub('^%+', '')
    if not irc then
        return net .. ' is not connected'
    elseif not irc.caps_enabled['message-tags'] then
        return net .. ' has not enabled message-tags, which client tags need'
    elseif not irc_model.client_tag_allowed(irc, name) then
        return string.format('%s refuses the %s tag (CLIENTTAGDENY=%s)',
            net, name, tostring(irc.isupport.CLIENTTAGDENY))
    end
end

--- Bytes an action adds to its text.
M.action_overhead = #'\x01ACTION \x01'

--- Report what we are writing and where, for our typing notices: net and
--- target nil, or text empty, when we are writing nothing. Writing goes
--- on in one place at a time, so it ends on every other network.
---@param net string|nil
---@param target string|nil
---@param text string
function M.compose(net, target, text)
    for id in pairs(HUB.state.nets) do
        if id ~= net and store.enabled(id) then
            typing.compose(id, nil, '')
        end
    end
    if net and store.enabled(net) then
        typing.compose(net, target, text)
    end
end

return M
