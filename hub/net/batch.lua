-- IRCv3 batches.
--
-- Messages tagged with an open batch are collected, and when the batch
-- closes it is emitted whole as `irc.batch`. Most batches (a netsplit's
-- QUITs, say) are also handled message by message as they arrive, so the
-- protocol model stays current. A replay batch (chat history) is not: it
-- tells of the past and must not change the connection's state, so its
-- messages reach only `irc.batch`, for the chat buffers. A batch nested in
-- a replay is a replay too.

local bus <const> = require 'hub.runtime.bus'

local M = {}

--- Batch types that replay the past
M.replay_types = {
    ['chathistory'] = true,
    ['draft/chathistory-targets'] = true,
}

-- Batch types the protocol model consumes
local consumers = {}

consumers['soju.im/bouncer-networks'] = function(irc, _, messages)
    local networks = {}
    for _, msg in ipairs(messages) do
        -- BOUNCER NETWORK <netid> <tag-encoded attributes>
        if 'BOUNCER' == msg.command and 'NETWORK' == msg[1] and msg[2] and msg[3] then
            networks[msg[2]] = snowcone.parse_irc_tags(msg[3])
        end
    end
    irc.bouncer_networks = networks
end

---@class hub.Batch
---@field type string
---@field params string[]
---@field messages hub.Message[]
---@field n integer messages so far
---@field replay boolean tells of the past (M.replay_types), or nested in such a batch
---@field label string|nil the label of the request it answers (labeled-response)

--- What is wrong with a message's batching, nil when nothing is: a
--- batch tag naming no open batch, or a BATCH without a reference, of a
--- polarity other than + or -, opening without a type or a batch open
--- already, or closing one not open. Its session ends (net/manager.lua).
---@param irc hub.Irc
---@param msg hub.Message
---@return string|nil
function M.check(irc, msg)
    local tag = msg.tags.batch
    if tag and not irc.batches[tag] then
        return string.format('batch tag %s names no open batch', tag)
    end
    if msg.command ~= 'BATCH' then return nil end
    local ref = msg[1]
    if not ref then return 'BATCH without a reference' end
    local polarity, name = ref:match '^([+-])(.+)$'
    if not polarity then return 'BATCH reference ' .. ref .. ' is not +name or -name' end
    if polarity == '+' then
        if not msg[2] then return 'BATCH ' .. ref .. ' without a type' end
        if irc.batches[name] then return 'BATCH ' .. ref .. ' opens a batch already open' end
    elseif not irc.batches[name] then
        return 'BATCH ' .. ref .. ' closes no open batch'
    end
    return nil
end

--- Collect a message into its open batch.
---@param irc hub.Irc
---@param msg hub.Message
---@return hub.Batch|nil # the batch the message belongs to
function M.collect(irc, msg)
    local batch = irc.batches[msg.tags.batch]
    if batch then
        local n = batch.n + 1
        batch.n = n
        batch.messages[n] = msg
    end
    return batch
end

--- Handle a BATCH command, which M.check passed.
---@return hub.Batch|nil # the batch it closed
function M.BATCH(net, irc, msg)
    local polarity, name = msg[1]:match '^([+-])(.+)$'

    if '+' == polarity then
        local parent = irc.batches[msg.tags.batch]
        irc.batches[name] = {
            type = msg[2],
            params = table.move(msg, 3, #msg, 1, {}),
            messages = {},
            n = 0,
            replay = M.replay_types[msg[2]] or (parent ~= nil and parent.replay),
            label = msg.tags.label,
        }
    elseif '-' == polarity then
        local batch = irc.batches[name]
        irc.batches[name] = nil
        local consume = consumers[batch.type]
        if consume then
            consume(irc, batch.params, batch.messages)
        end
        bus.emit('irc.batch', {
            net = net,
            type = batch.type,
            params = batch.params,
            messages = batch.messages,
            label = batch.label,
        })
        return batch
    end
end

return M
