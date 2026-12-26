-- What a chat buffer holds: putting messages in and finding them, and
-- choosing among buffers.

local common     <const> = require 'hub.features.common'
local hide       <const> = require 'hub.features.chat.hide'
local irc_model  <const> = require 'hub.net.irc'
local message_text <const> = require 'hub.lib.message_text'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local store      <const> = require 'hub.features.chat.store'

local M = {}

--- Unseen chat on a network: 'mention' when a buffer with unseen
--- messages mentions us, 'activity' for unseen messages otherwise, nil
--- when all is seen or the network has no chat state.
---@param net string
---@return 'mention'|'activity'|nil
function M.unseen(net)
    local C = common.get_state(store.name, net)
    local seen
    for _, buffer in pairs(C and C.buffers or {}) do
        if buffer.mention and buffer.activity > 0 then return 'mention' end
        if buffer.activity > 0 then seen = 'activity' end
    end
    return seen
end

--- The buffer to move to from the one with folded name `from`: one with
--- a mention, else one with activity, else (unless `active`) any; among
--- equals the next by folded name after `from`, wrapping round, and
--- `from` itself last. Never the one with folded name `except`. Nil when
--- there is none.
---@param net string
---@param from string
---@param active boolean|nil
---@param except string|nil
function M.next_buffer(net, from, active, except)
    local function rank(buffer)
        if buffer.activity == 0 then return 0 end
        return buffer.mention and 2 or 1
    end
    -- 0 after `from`, 1 wrapped round before it, 2 for `from` itself
    local function lap(key)
        return key > from and 0 or key < from and 1 or 2
    end
    local best, best_key
    for key, buffer in pairs(store.get(net).buffers) do
        if key ~= except and (not active or buffer.activity > 0) then
            local better = not best
                or rank(buffer) > rank(best)
                or rank(buffer) == rank(best)
                   and (lap(key) < lap(best_key)
                        or lap(key) == lap(best_key) and key < best_key)
            if better then
                best, best_key = buffer, key
            end
        end
    end
    return best
end

--- Mark a buffer as seen.
---@param buffer hub.ChatBuffer
function M.look(buffer)
    buffer.activity = 0
    buffer.mention = false
    buffer.first_unseen = nil
    buffer.counted = nil
end

--- Dismiss a buffer's unseen messages without looking at it: it no
--- longer counts as unseen, but keeps its first_unseen, so its line
--- still marks where reading left off.
---@param buffer hub.ChatBuffer
function M.dismiss(buffer)
    buffer.activity = 0
    buffer.mention = false
    buffer.counted = nil
end

--- A message's msgid, when it has one.
---@param msg hub.Message
---@return string|nil
function M.msgid(msg)
    return msg.tags and msg.tags.msgid
end

--- A line for a buffer: a message, and what chat makes of it.
---@param msg hub.Message
---@param marks table|nil more of the line's fields (hub.ChatLine)
---@return hub.ChatLine
function M.line(msg, marks)
    local line = {msg = msg, time = msg.time, epoch = msg.epoch, timestamp = msg.timestamp}
    for k, v in pairs(marks or {}) do line[k] = v end
    return line
end

--- Put a line in a buffer. It is keyed by its msgid; ours, until its
--- echo brings one, by itself. Others are reached only by iteration. The
--- hide rules classify it first (chat/hide.lua), since the map asks the
--- view's predicate whether it is shown as it goes in, and the buffer
--- keeps where the newest hidden one is, how many were hidden since the
--- newest shown one, and how many were shown since, for the view's divider
--- to tell without searching.
---@param net string
---@param buffer hub.ChatBuffer
---@param line hub.ChatLine
function M.insert(net, buffer, line)
    hide.classify(net, buffer, line)
    ---@type string|hub.ChatLine|nil
    local key = M.msgid(line.msg)
    if key == nil and line.receipt == 'awaiting' then key = line end
    OrderedMap.insert(buffer.lines, key, line)
    if hide.hidden(line) then
        buffer.newest_hidden = OrderedMap.last(buffer.lines)
        buffer.hidden_run = (buffer.hidden_run or 0) + 1
        buffer.shown_since_hidden = 0
    else
        buffer.hidden_run = 0
        buffer.shown_since_hidden = (buffer.shown_since_hidden or 0) + 1
    end
end

--- Empty a buffer of its lines, to put them in again in order.
---@param buffer hub.ChatBuffer
function M.clear(buffer)
    OrderedMap.reset(buffer.lines)
    buffer.newest_hidden, buffer.hidden_run, buffer.shown_since_hidden = nil, nil, nil
end

--- The line with a msgid in a buffer, while the buffer holds it.
---@param buffer hub.ChatBuffer
---@param id string
---@return hub.ChatLine|nil
function M.find(buffer, id)
    return OrderedMap.lookup(buffer.lines, id)
end

--- The newest line in a buffer.
---@param buffer hub.ChatBuffer
---@return hub.ChatLine|nil
function M.newest(buffer)
    return (OrderedMap.get(buffer.lines, OrderedMap.last(buffer.lines)))
end

--- The line holding a message in a buffer, or nil: by its msgid when it
--- has one, else by searching.
---@param buffer hub.ChatBuffer
---@param msg hub.Message
---@return hub.ChatLine|nil
function M.line_of(buffer, msg)
    local id = M.msgid(msg)
    local line = id and M.find(buffer, id)
    if line and line.msg == msg then return line end
    return OrderedMap.find(buffer.lines, function(other) return other.msg == msg end)
end

--- A buffer of a network that holds a message: the one named `prefer`
--- when it does, else the first by name; and its line there. Nil when
--- none does.
---@param net string
---@param msg hub.Message
---@param prefer string|nil
---@return hub.ChatBuffer|nil
---@return hub.ChatLine|nil
function M.holder(net, msg, prefer)
    if not store.enabled(net) then return nil end
    local preferred = prefer and store.buffer(net, prefer)
    if preferred then
        local line = M.line_of(preferred, msg)
        if line then return preferred, line end
    end
    local best, best_key, best_line
    for key, buffer in pairs(store.get(net).buffers) do
        if buffer ~= preferred and (not best_key or key < best_key) then
            local line = M.line_of(buffer, msg)
            if line then best, best_key, best_line = buffer, key, line end
        end
    end
    return best, best_line
end

--- Whom of some nicks spoke last in a buffer, not counting us.
---@generic T
---@param net string
---@param target string
---@param nicks table<string, T> by folded nick
---@return T|nil # the value of the nick found
function M.last_speaker(net, target, nicks)
    local buffer = store.enabled(net) and store.buffer(net, target)
    if not buffer then return nil end
    local irc = irc_model.of(net)
    for line in OrderedMap.each(buffer.lines) do
        local msg = line.msg
        if msg.nick and message_text.is_chat(msg.command) then
            local found = nicks[store.fold(net, msg.nick)]
            if found and not (irc and irc_model.is_me(irc, msg.nick)) then return found end
        end
    end
    return nil
end

return M
