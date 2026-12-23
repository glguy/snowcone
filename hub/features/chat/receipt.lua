-- Our own PRIVMSG and NOTICE lines in chat's buffers, and their receipt.
--
-- With labeled-response (net/send.lua labels chat lines) our message in a
-- buffer has line.receipt: 'awaiting' until the reply, then 'received' on
-- its echo (whose msgid and time it takes) or ACK, 'rejected' on an error
-- (line.rejection holds its text), or 'unknown' if the reply never settled
-- it. The echo itself isn't shown again. Without labeled-response, an
-- error refusing a line (ERR_CANNOTSENDTOCHAN) still marks it 'rejected'.
--
-- Lines awaiting their reply live in C.pending (hub.ChatState). Chat
-- calls on_reply on each message before anything else.

local buffers    <const> = require 'hub.features.chat.buffers'
local irc_model  <const> = require 'hub.net.irc'
local message_text <const> = require 'hub.lib.message_text'
local N          <const> = require 'hub.lib.numerics'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local store      <const> = require 'hub.features.chat.store'

local M = {}

-- An echo is the message as the server delivered it, perhaps edited
-- (colors stripped, say): our copy takes its parameters and tags, keeping
-- its own source so it is still drawn as ours
local function received(entry, echo)
    local line = entry.line
    if line.receipt ~= 'awaiting' then return end
    line.receipt = 'received'
    if not echo then return end
    local msg = line.msg
    for i = 1, math.max(#msg, #echo) do
        msg[i] = echo[i]
    end
    msg.tags = echo.tags
    local id = echo.tags and echo.tags.msgid
    if id and entry.buffer then
        OrderedMap.rekey(entry.buffer.lines, line, id)
    end
end

local function rejected(entry, reason)
    local line = entry.line
    if line.receipt ~= 'awaiting' then return end
    line.receipt = 'rejected'
    line.rejection = reason
end

-- A reply refusing the line: an error numeric (4xx, 5xx, or one of the
-- 7xx errors that block a message), or FAIL. Others, such as an away
-- reply (301) or a notice that the target was told (717), only inform.
local refusing_7xx <const> = {
    [N.ERR_TARGCHANGE] = true,
    [N.ERR_TARGUMODEG] = true,
}
local function refuses(command)
    if command == 'FAIL' then return true end
    local n = math.tointeger(tonumber(command))
    return n ~= nil and (n >= 400 and n < 600 or refusing_7xx[n] ~= nil)
end

-- The reply is over: what it didn't settle stays unknown
local function settle(C, label)
    for _, entry in pairs(C.pending[label]) do
        if entry.line.receipt == 'awaiting' then
            entry.line.receipt = 'unknown'
        end
    end
    C.pending[label] = nil
end

--- A message of the reply to one of our labeled lines: an echo, ACK or
--- error, alone or in a labeled batch. True for an echo, which is shown
--- already.
---@param net string
---@param irc hub.Irc
---@param msg hub.Message
---@return boolean
function M.on_reply(net, irc, msg)
    local C = store.get(net)
    ---@type string|nil, boolean
    local label, batched = msg.tags.label, false
    if label == nil then
        local batch = irc.batches[msg.tags.batch]
        label, batched = batch and batch.label, true
    end
    local entries = label and C.pending[label]
    if not entries then return false end

    local command = msg.command
    local echo = false
    if command == 'BATCH' then
        return false -- its end settles the reply (on_batch_end)
    elseif message_text.is_chat(command) and irc_model.is_me(irc, msg.nick) then
        echo = true
        local entry = msg[1] and entries[store.fold(net, msg[1])]
        if entry then received(entry, msg) end
    elseif command == 'ACK' then
        for _, entry in pairs(entries) do received(entry) end
    elseif refuses(command) then
        -- an error about one target (ERR_NOSUCHNICK), or about them all
        local entry = msg[2] and entries[store.fold(net, msg[2])]
        local reason = msg[#msg]
        if entry then
            rejected(entry, reason)
        else
            for _, each in pairs(entries) do rejected(each, reason) end
        end
    end
    if not batched then
        settle(C, label)
    end
    return echo
end

--- An error refusing our line to a target, when it has no label. The
--- server refuses a line as it reads it, so the error is about the newest
--- of ours in the target's buffer that it hasn't answered; one already
--- refused is passed over, so a second error reaches the line before.
---@param net string
---@param irc hub.Irc
---@param msg hub.Message
function M.on_refusal(net, irc, msg)
    local batch = irc.batches[msg.tags.batch]
    if msg.tags.label or batch and batch.label then return end -- on_reply's
    local buffer = msg[2] and store.buffer(net, msg[2])
    if not buffer then return end
    for line in OrderedMap.each(buffer.lines) do
        local ours = line.msg
        local state = ours.delivery and ours.delivery.state
        if ours.source == '>>>' and message_text.is_chat(ours.command)
        and line.receipt == nil and state ~= 'queued' and state ~= 'dropped'
        then
            line.receipt = 'rejected'
            line.rejection = msg[#msg]
            return
        end
    end
end

--- Our own PRIVMSG or NOTICE (irc.sent), shown where it went; a labeled
--- one awaits its reply.
---@param net string
---@param irc hub.Irc
---@param msg hub.Message
function M.on_sent(net, irc, msg)
    if not msg[1] then return end
    local label = msg.tags.label
    local entries = {}
    local targets = {}
    for target in msg[1]:gmatch '[^,]+' do table.insert(targets, target) end
    for _, target in ipairs(targets) do
        local prefix, name = irc_model.split_statusmsg(irc, target)
        -- a private message meant for a channel (channel-context) is
        -- shown there; one to a nick at its server (NickServ@services.)
        -- in the nick's buffer
        local context = not prefix and irc_model.channel_context(irc, name, msg.tags)
        local buffer = store.buffer(net, context or irc_model.target_name(irc, name))
        local copy = msg
        -- the console keeps the message as sent, and each target's echo
        -- brings its own msgid and text; each buffer's copy names only
        -- its own target
        if label or #targets > 1 then
            ---@diagnostic disable-next-line: missing-fields filled in below
            copy = {} --[[@as hub.Message]]
            for k, v in pairs(msg) do copy[k] = v end
            copy.tags = {}
            for k, v in pairs(msg.tags) do copy.tags[k] = v end
            copy[1] = target
            copy.statusmsg = prefix
        end
        if irc_model.is_channel_name(irc, name) and irc.nick then
            copy.member_modes = irc_model.member_modes(irc, name, irc.nick)
        end
        local line = buffers.line(copy, {
            context = context and '<' or nil,
            receipt = label and 'awaiting' or nil,
        })
        if label then
            -- without a buffer it is still awaited, so its echo is known
            entries[store.fold(net, target)] = {line = line, buffer = buffer}
        end
        if buffer then
            buffers.insert(net, buffer, line)
        end
    end
    if label then
        store.get(net).pending[label] = entries
    end
end

--- A labeled batch (irc.batch) has ended: its reply is over.
---@param net string
---@param label string|nil
function M.on_batch_end(net, label)
    local C = store.get(net)
    if label and C.pending[label] then
        settle(C, label)
    end
end

--- The connection is over, and so is every reply; labels start again on
--- the next one.
---@param C hub.ChatState
function M.settle_all(C)
    for label in pairs(C.pending) do settle(C, label) end
end

return M
