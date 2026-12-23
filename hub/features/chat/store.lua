-- Chat's state: its buffers by network and folded target, and looking
-- them up. Every part of chat that holds state builds on this one.

local casemap    <const> = require 'hub.lib.casemap'
local common     <const> = require 'hub.features.common'
local irc_model  <const> = require 'hub.net.irc'
local manager    <const> = require 'hub.net.manager'

local M = {}

M.name = 'chat'
M.buffer_size = 1000

--- A network's chat, state.features.chat[net].
---@class hub.ChatState
---@field buffers table<string, hub.ChatBuffer> by folded target
---@field pending table<string, table<string, {line: hub.ChatLine, buffer: hub.ChatBuffer|nil}>>
--- by label, then by folded target; for the current connection
---@field closing table<string, true> channels /close parted, by folded name;
--- for the current connection
---@field composing hub.ChatComposing|nil what we are writing and where
---@field history_bucket number|nil pacing of new buffers' history requests (lib/ratelimit)
---@field ctcp_bucket number|nil pacing of CTCP replies to non-staff (lib/ratelimit)
---@field casemapping string|nil what the keys are folded with: the
--- network's, as last announced; rfc1459 before any

---@return hub.ChatState
local function new_state()
    return {buffers = {}, pending = {}, closing = {}}
end

---@param net string
---@return hub.ChatState
function M.get(net)
    return common.net_state(M.name, net, new_state)
end

---@class hub.ChatBuffer
---@field name string the target, as last seen
---@field lines hub.OrderedMap of hub.ChatLine, keyed by msgid, when there is one
---@field activity integer messages since it was last seen
---@field mention boolean
---@field first_unseen hub.ChatLine|nil the line that made it unseen:
--- the first to count as activity or a mention since it was last seen
--- (dismissing a buffer's unseen messages keeps it: chat/buffers.lua M.dismiss)
---@field typing table<string, hub.ChatTyping>|nil by folded nick; nil
--- while nobody is typing there (chat/typing.lua)
---@field newest_hidden integer|nil the number in lines of the newest
--- hidden message, which may have left the map since
---@field hidden_run integer|nil how many messages in a row were hidden
--- since the newest shown one
---@field shown_since_hidden integer|nil how many shown messages came
--- after the newest hidden one
---@field counted table<hub.ChatLine, 'mention'|'activity'>|nil the inbox's:
--- its lines that counted since it was last seen, which go with them
--- to their sender's buffer; weak-keyed, and apart from the lines so that
--- seeing the buffer forgets them all at once

--- A message in a buffer, with what chat makes of it there. The message
--- is as the connection received or sent it: the network's console holds
--- the same one, and a QUIT or NICK is in several buffers, so what is
--- chat's or one buffer's goes here, and what stays true of it without
--- the buffer goes on the message. Made by chat/buffers.lua M.line.
---@class hub.ChatLine
---@field msg hub.Message
---@field time string the message's
---@field timestamp number|nil the message's; nil for history, so it is
--- drawn as old and not as just received
---@field context '>'|'<'|nil of a private PRIVMSG or NOTICE shown in the
--- channel its channel-context tag names: '>' to us, '<' from us
---@field peer string|nil in the inbox, a private message's sender by their
--- current nick: the buffer it moves to when one opens
---@field mention true|nil its text matched the mention settings when it
--- arrived; not every private message to us, though each is a mention of
--- its buffer
---@field receipt 'awaiting'|'received'|'rejected'|'unknown'|nil of a line
--- of ours, by the server's reply (chat/receipt.lua)
---@field rejection string|nil the error text when rejected
---@field hide hub.HideDecision|false|nil how the hide rules classified it
--- (chat/hide.lua), false when none did; nil until it is put in a buffer

--- Whether a network has chat.
---@param net string
---@return boolean
function M.enabled(net)
    return manager.enabled(net, M.name)
end

--- The protocol model of a network's connection, if any.
---@param net string
---@return hub.Irc|nil
function M.model(net)
    local rec = HUB.state.nets[net]
    return rec and rec.irc
end

--- Whether a name is a channel's: by the connection's CHANTYPES, or the
--- default sigils without a connection.
---@param net string
---@param name string
---@return boolean
function M.is_channel(net, name)
    local rec = HUB.state.nets[net]
    return irc_model.is_channel_name(rec and rec.irc, name)
end

--- A buffer named for a server, which sends WALLOPS and messages to
--- broadcast masks; such a buffer has no history, typing or MONITOR.
---@param net string
---@param name string
---@return boolean
function M.is_server(net, name)
    return not M.is_channel(net, name) and name:find('.', 1, true) ~= nil
end

--- The buffer of private messages from senders without a buffer of
--- their own; a name no nick, channel or server has. Its messages each
--- name their sender in line.peer.
M.inbox = '*inbox*'

--- Whether a name is the inbox's, in any case.
---@param name string
---@return boolean
function M.is_inbox(name)
    return name:lower() == M.inbox
end

--- Whether a name is a server's own, not a broadcast mask ($$*.example,
--- $#*.example) that is_server also takes: one to ask things of, and
--- that takes no messages.
---@param net string
---@param name string
---@return boolean
function M.is_server_name(net, name)
    return M.is_server(net, name) and not name:find '[$*?]'
end

--- Fold a target with the network's casemapping: the one the server
--- announced, or the one last announced while it hasn't (between
--- connections, and while registering), so keys stay the same.
function M.fold(net, target)
    local irc = M.model(net)
    if irc and irc.isupport.CASEMAPPING ~= nil then
        return irc_model.fold(irc, target)
    end
    local C = common.get_state(M.name, net)
    return casemap.fold(C and C.casemapping or 'rfc1459', target)
end

--- A test for names that start with seed, as the network folds them.
---@param net string
---@param seed string
---@return fun(name: string): boolean
function M.name_matcher(net, seed)
    local prefix = M.fold(net, seed)
    return function(name)
        return M.fold(net, name):sub(1, #prefix) == prefix
    end
end

--- A buffer, if it exists.
function M.buffer(net, target)
    return M.get(net).buffers[M.fold(net, target)]
end

return M
