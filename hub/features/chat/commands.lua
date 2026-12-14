-- Chat's commands: opening, parting and closing buffers (/talk, /part,
-- /close), talking (/msg, /notice, /ctcp, and /wmsg, a private message
-- shown in a channel), a channel's, nick's or server's information
-- (/chaninfo, /nickinfo, /serverinfo), inviting to a channel (/invite),
-- setting a channel's topic (/topic) and our away message (/away). The channel operator commands
-- are in chat/modes.lua.

local bus       <const> = require 'hub.runtime.bus'
local chat      <const> = require 'hub.features.chat'
local common    <const> = require 'hub.features.common'
local completion <const> = require 'hub.lib.complete'
local fail      <const> = require 'hub.lib.fail'
local intent    <const> = require 'hub.net.intent'
local irc_model <const> = require 'hub.net.irc'
local modes     <const> = require 'hub.features.chat.modes'
local send      <const> = require 'hub.net.send'

local M = {}

local command <const> = common.net_command(chat.name)

-- The CTCP requests clients commonly answer
local ctcp_requests <const> = {'CLIENTINFO', 'FINGER', 'PING', 'SOURCE', 'TIME', 'USERINFO', 'VERSION'}

local function model(net)
    local rec = HUB.state.nets[net]
    return rec and rec.irc
end

-- Tab on /close's target: the network's open buffers, sorted as the
-- network folds them
local function complete_buffer(ctx, before, seed)
    if before:find '%S' then return {} end
    local t = {}
    local folded = {}
    local starts = chat.name_matcher(ctx.net, seed)
    for _, buffer in pairs(chat.get(ctx.net).buffers) do
        if starts(buffer.name) then
            table.insert(t, buffer.name)
            folded[buffer.name] = chat.fold(ctx.net, buffer.name)
        end
    end
    table.sort(t, function(a, b) return folded[a] < folded[b] end)
    return t
end

-- Tab on /topic with nothing typed yet: the current topic, to edit
local function complete_topic(ctx, before, seed)
    if before:find '%S' or seed ~= '' then return nil end
    local irc = model(ctx.net)
    local channel = irc and ctx.target and irc_model.known_channel(irc, ctx.target)
    if channel and channel.topic and channel.topic ~= '' then
        return {channel.topic}
    end
end

-- Tab on /wmsg: the channel by default, then its members, then the text
-- by default
local function complete_wmsg(ctx, before, seed)
    if completion.words_before(before) ~= 1 then return nil end
    local irc = model(ctx.net)
    local channel = irc and irc_model.get_channel(irc, before:match '%S+')
    if not channel then return {} end
    ---@cast irc -nil the channel came from it
    local t = {}
    local starts = chat.name_matcher(ctx.net, seed)
    for _, member in pairs(channel.members) do
        if starts(member.user.nick) then table.insert(t, member.user.nick) end
    end
    table.sort(t, function(a, b) return irc_model.fold(irc, a) < irc_model.fold(irc, b) end)
    return t
end

-- Tab on /invite: the default for the nick, then the channels we are in
local function complete_invite(ctx, before, seed)
    local n = completion.words_before(before)
    if n == 0 then return nil end
    local irc = model(ctx.net)
    if n > 1 or not irc then return {} end
    local t = {}
    local starts = chat.name_matcher(ctx.net, seed)
    for _, channel in pairs(irc.channels) do
        if starts(channel.name) then table.insert(t, channel.name) end
    end
    table.sort(t, function(a, b) return irc_model.fold(irc, a) < irc_model.fold(irc, b) end)
    return t
end

-- Open the buffer of each of a line's targets (a,b), without its
-- STATUSMSG prefix (@#chan) or a nick's server (NickServ@services.)
local function open_targets(net, targets)
    local irc = model(net)
    for target in targets:gmatch '[^,]+' do
        local name = target
        if irc then
            local _, bare = irc_model.split_statusmsg(irc, target)
            name = irc_model.target_name(irc, bare)
        end
        chat.open(net, name)
    end
end

M.commands = {
    -- with text, as /query does elsewhere: /talk NickServ HELP
    command('talk', '$a $T', 'target [text]',
        'Talk to a channel or nick: opens a buffer, joins or monitors, and sends the text if any',
    function(ctx, target, text)
        if text ~= '' then
            if chat.is_inbox(target) then
                fail.raise('the inbox takes no messages')
            elseif chat.is_server_name(ctx.net, target) then
                fail.raise(target .. ' is a server, which takes no messages')
            end
        end
        chat.talk(ctx.net, target)
        bus.emit('chat.focus', {net = ctx.net, target = target})
        if text ~= '' then chat.say(ctx.net, target, text) end
    end),
    command('close', '$R', '[target]', 'Close a buffer, the shown one by default, parting its channel',
    function(ctx, target)
        if target == '' then
            target = ctx.target
        end
        if not target then
            fail.raise('no buffer to close')
        end
        chat.close(ctx.net, target)
    end, complete_buffer),
    -- each opens its targets' buffers, so the line shows there
    command('msg', '$a $t', 'target text', 'Send a message', function(ctx, target, text)
        open_targets(ctx.net, target)
        chat.say(ctx.net, target, text)
    end),
    command('notice', '$a $t', 'target text', 'Send a notice', function(ctx, target, text)
        open_targets(ctx.net, target)
        chat.notice(ctx.net, target, text)
    end),
    command('wmsg', '$a $a $t', 'channel nick text',
        "Whisper to a nick: a message shown to them in a channel (channel-context)",
    function(ctx, channel, nick, text)
        local irc = model(ctx.net) --[[@as hub.Irc]]
        if not irc_model.is_channel_name(irc, channel) then
            fail.raise('not a channel: ' .. channel)
        elseif irc_model.is_channel_name(irc, nick) then
            fail.raise('not a nick: ' .. nick)
        elseif not irc_model.get_channel(irc, channel) then
            fail.raise('not in ' .. channel)
        end
        local refusal = chat.client_tag_refusal(ctx.net, irc_model.channel_context_tag)
        if refusal then fail.raise(refusal) end
        send.send_typed(ctx.net, {[irc_model.channel_context_tag] = channel}, 'PRIVMSG', nick, text)
    end, complete_wmsg),
    command('ctcp', '$a $r', 'target request', 'Send a CTCP request', function(ctx, target, text)
        open_targets(ctx.net, target)
        send.send_typed(ctx.net, nil, 'PRIVMSG', target, '\x01' .. text .. '\x01')
    end, completion.default_first(ctcp_requests)),
    command('chaninfo', '$R', '[channel]',
        "Show a channel's topic, modes and members",
    function(ctx, target)
        if target == '' then target = ctx.target end
        local irc = model(ctx.net)
        if not (target and irc and irc_model.is_channel_name(irc, target)) then
            fail.raise('not a channel: ' .. tostring(target or 'no buffer'))
        end
        chat.channel_info(ctx.net, target)
        bus.emit('chat.show_channel', {net = ctx.net, target = target})
    end, completion.default_first()),
    command('nickinfo', '$R', '[nick]',
        "Show what we know of a nick: its presence, shared channels and last message",
    function(ctx, target)
        if target == '' then target = ctx.target end
        if not target or chat.is_channel(ctx.net, target) or chat.is_server(ctx.net, target) then
            fail.raise('not a nick: ' .. tostring(target or 'no buffer'))
        end
        bus.emit('chat.show_nick', {net = ctx.net, target = target})
    end, completion.default_first()),
    command('serverinfo', '$R', '[server]',
        "Show what we know of a server and ask it for its version, MOTD and more",
    function(ctx, target)
        if target:find ' ' then fail.raise('one server: ' .. target) end
        if target == '' then target = ctx.target end
        if not (target and chat.is_server_name(ctx.net, target)) then
            fail.raise('not a server: ' .. tostring(target or 'no buffer'))
        end
        -- as the servers file and the topology spell it
        local key = chat.fold(ctx.net, target)
        for _, name in ipairs(common.server_names(ctx.net)) do
            if chat.fold(ctx.net, name) == key then target = name end
        end
        bus.emit('chat.show_server', {net = ctx.net, target = target})
    end, common.server_at(0)),
    command('part', '$T', '[reason]', 'Part the shown channel, keeping its buffer; offline, not to rejoin it',
    function(ctx, reason)
        local channel = ctx.target
        if not (channel and chat.is_channel(ctx.net, channel)) then
            fail.raise('not a channel: ' .. tostring(channel or 'no buffer'))
        elseif not chat.joined(ctx.net, channel) then
            fail.raise('not in ' .. channel)
        end
        local why = send.too_long(ctx.net, nil, 'PART', channel, reason)
        if why then fail.raise(why) end
        chat.part(ctx.net, channel, reason)
    end),
    command('invite', '$a $R', 'nick [channel]', 'Invite a nick to the shown channel, or the one named',
    function(ctx, nick, channel)
        if channel:find ' ' then fail.raise('one channel: ' .. channel) end
        if channel == '' then
            channel = modes.shown_channel(ctx)
        elseif not chat.is_channel(ctx.net, channel) then
            fail.raise('not a channel: ' .. channel)
        end
        if chat.is_channel(ctx.net, nick) then fail.raise('not a nick: ' .. nick) end
        chat.invite(ctx.net, nick, channel)
    end, complete_invite),
    command('topic', '$T', '[text]', "Set the shown channel's topic, or clear it", function(ctx, text)
        local channel = modes.shown_channel(ctx)
        send.send_typed(ctx.net, nil, 'TOPIC', channel, text)
        chat.refetch_observed(ctx.net, channel)
    end, complete_topic),
    -- the line, sent or not, is what the next registration sets
    -- (net/intent.lua); before registering, only that
    command('away', '$T', '[message]', 'Go away with a message, or come back', function(ctx, text)
        local rec = HUB.state.nets[ctx.net]
        if rec.phase ~= 'registering' and rec.phase ~= 'connected' then
            intent.sent(rec, 'AWAY', {text})
        elseif text ~= '' then
            send.send_typed(ctx.net, nil, 'AWAY', text)
        else
            send.send(ctx.net, 'AWAY')
        end
    end),
}

return M
