-- Chat history (CHATHISTORY) for chat's buffers: asked for when a buffer
-- opens and for every buffer after registration, and merged into the
-- buffer when its chathistory batch ends.
--
-- Server times are never compared: the history goes, in the server's
-- order, before the messages that arrived on the current connection
-- (those received since its registration), which puts it before
-- everything when a buffer opens and between the old and new messages
-- after a reconnect. Messages a buffer already has are skipped.
-- A private message a channel's history holds for its channel-context
-- tag is marked as it is live (msg.context).

local buffers    <const> = require 'hub.features.chat.buffers'
local common     <const> = require 'hub.features.common'
local hide       <const> = require 'hub.features.chat.hide'
local irc_model  <const> = require 'hub.net.irc'
local message_text <const> = require 'hub.lib.message_text'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local store      <const> = require 'hub.features.chat.store'

local M = {}

local query <const> = common.sender 'chat'

--- Ask for a buffer's history, when the server has it and we are
--- registered: the messages BEFORE or the LATEST since `time` (a server
--- time tag), or without one the latest. At most a buffer's worth.
---@param net string
---@param name string the buffer's target
---@param subcommand 'BEFORE'|'LATEST'
---@param time string|nil
function M.request(net, name, subcommand, time)
    local rec = HUB.state.nets[net]
    local irc = rec and rec.irc
    if not (irc and irc_model.has_chathistory(irc)) then return end
    if rec.phase ~= 'connected' then return end
    local amount = store.buffer_size
    if irc.max_chat_history and irc.max_chat_history < amount then
        amount = irc.max_chat_history
    end
    query(net, 'CHATHISTORY', subcommand, name, time and 'timestamp=' .. time or '*', amount)
end

-- The server time of the newest message that has one: our own lines,
-- unconfirmed without labeled-response, have none
local function newest_time(buffer)
    for msg in OrderedMap.each(buffer.messages) do
        local time = msg.tags and msg.tags.time
        if time then return time end
    end
end

--- After registration: the LATEST since the newest message of every
--- buffer but those named for servers and the inbox.
---@param net string
function M.after_registration(net)
    for _, buffer in pairs(store.get(net).buffers) do
        if not (store.is_server(net, buffer.name) or store.is_inbox(buffer.name)) then
            M.request(net, buffer.name, 'LATEST', newest_time(buffer))
        end
    end
end

-- Identity of a message, to spot one that history repeats. The server's
-- time is compared only as text.
local function message_key(msg)
    local id = msg.tags and msg.tags.msgid
    if id then return 'id ' .. id end
    local tags = msg.tags or {}
    return table.concat({tags.time or '', tostring(msg.source), tostring(msg.command), table.concat(msg, ' ')}, '\0')
end

-- What our own line says, to match it with history's copy of it, which
-- has our source and a msgid where ours has neither
local function own_key(msg)
    return table.concat({tostring(msg.command), tostring(msg[1]), tostring(msg[2])}, '\0')
end

--- Merge history into a buffer: before the messages received since
--- `since`, skipping those it has. Our lines that no echo confirmed
--- (no labeled-response) each absorb one copy from history, taking its
--- msgid and time.
---@param net string
---@param buffer hub.ChatBuffer
---@param messages hub.Message[]
---@param since number|nil clock.now() at registration
---@param irc hub.Irc|nil to know our nick
function M.merge(net, buffer, messages, since, irc)
    local older, newer, seen = {}, {}, {}
    local unconfirmed = {}
    for msg in OrderedMap.reveach(buffer.messages) do
        local ts = msg.timestamp
        table.insert(since and ts and ts >= since and newer or older, msg)
        seen[message_key(msg)] = true
        if msg.source == '>>>' and not (msg.tags and msg.tags.msgid) then
            local key = own_key(msg)
            unconfirmed[key] = unconfirmed[key] or {}
            table.insert(unconfirmed[key], msg)
        end
    end
    for _, msg in ipairs(messages) do
        local key = message_key(msg)
        local mine = irc and msg.nick and irc_model.is_me(irc, msg.nick) and unconfirmed[own_key(msg)]
        if hide.discards(net, buffer.name, msg) then
            -- the hide rules discard it from history, as when it arrives
            seen[key] = true
        elseif mine and #mine > 0 then
            local line = table.remove(mine, 1)
            line.tags = line.tags or {}
            line.tags.msgid = msg.tags.msgid
            line.tags.time = line.tags.time or msg.tags.time
            seen[key] = true
        elseif not seen[key] then
            seen[key] = true
            msg.history = true
            -- drawn as old, not as just received
            msg.timestamp = nil
            table.insert(older, msg)
        end
    end
    buffers.clear(buffer)
    for _, list in ipairs {older, newer} do
        for _, msg in ipairs(list) do
            buffers.insert(net, buffer, msg)
        end
    end
end

--- A chathistory batch (irc.batch), merged into the buffer it is for.
---@param ev table the irc.batch event
function M.on_batch(ev)
    local rec = HUB.state.nets[ev.net]
    local irc = rec and rec.irc
    local name = ev.params[1] or ''
    local buffer = not store.is_inbox(name) and store.buffer(ev.net, name)
    if not (irc and buffer) then return end
    local key = store.fold(ev.net, buffer.name)
    for _, msg in ipairs(ev.messages) do
        if message_text.is_chat(msg.command) then
            msg.statusmsg = irc_model.split_statusmsg(irc, msg[1])
            -- a private message the server keeps with the channel it was
            -- shown in (channel-context) is marked as it was live: >
            -- from its sender, < from us. The tag is compared with the
            -- buffer, since history can come before we rejoin.
            local context = not msg.statusmsg and msg[1] and not irc_model.is_channel_name(irc, msg[1])
                and irc_model.channel_context_name(irc, msg.tags)
            if context and store.fold(ev.net, context) == key then
                msg.context = msg.nick and irc_model.is_me(irc, msg.nick) and '<' or '>'
            end
        end
    end
    M.merge(ev.net, buffer, ev.messages, rec.registered_at, irc)
end

return M
