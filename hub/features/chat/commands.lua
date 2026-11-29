-- Chat's commands: opening, parting and closing buffers (/talk, /part,
-- /close), talking (/msg, /notice, /ctcp, and /cmsg, a private message
-- shown in a channel), a channel's or nick's information (/chaninfo,
-- /nickinfo) and setting a channel's topic (/topic). The channel
-- operator commands are in chat/modes.lua.

local bus       <const> = require 'hub.runtime.bus'
local chat      <const> = require 'hub.features.chat'
local common    <const> = require 'hub.features.common'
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

-- Open the buffer of each of a line's targets (a,b), without its
-- STATUSMSG prefix (@#chan)
local function open_targets(net, targets)
    local irc = model(net)
    for target in targets:gmatch '[^,]+' do
        local _, name = target, target
        if irc then _, name = irc_model.split_statusmsg(irc, target) end
        chat.open(net, name)
    end
end

M.commands = {
    command('talk', '$g', 'target', 'Talk to a channel or nick: opens a buffer, joins or monitors',
    function(ctx, target)
        chat.talk(ctx.net, target)
        bus.emit('chat.focus', {net = ctx.net, target = target})
    end, common.default_first()),
    command('close', '$R', '[target]', 'Close a buffer, the shown one by default, parting its channel',
    function(ctx, target)
        if target == '' then
            target = ctx.target
        end
        if not target then
            error('no buffer to close', 0)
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
    command('cmsg', '$a $t', 'nick text',
        "Send a message to a nick, shown to them in the shown channel (channel-context)",
    function(ctx, nick, text)
        local channel = modes.shown_channel(ctx)
        local irc = model(ctx.net) --[[@as hub.Irc]]
        if irc_model.is_channel_name(irc, nick) then
            error('not a nick: ' .. nick, 0)
        end
        if not irc_model.get_channel(irc, channel) then
            error('not in ' .. channel, 0)
        end
        local tag = irc_model.channel_context_tag:sub(2)
        if not irc.caps_enabled['message-tags'] then
            error(ctx.net .. ' has not enabled message-tags, which client tags need', 0)
        elseif not irc_model.client_tag_allowed(irc, tag) then
            error(string.format('%s refuses the %s tag (CLIENTTAGDENY=%s)',
                ctx.net, tag, tostring(irc.isupport.CLIENTTAGDENY)), 0)
        end
        send.send_tagged(ctx.net, {[irc_model.channel_context_tag] = channel}, 'PRIVMSG', nick, text)
    end),
    command('ctcp', '$a $r', 'target request', 'Send a CTCP request', function(ctx, target, text)
        open_targets(ctx.net, target)
        send.send(ctx.net, 'PRIVMSG', target, '\x01' .. text .. '\x01')
    end, common.default_first(ctcp_requests)),
    command('chaninfo', '$R', '[channel]',
        "Show a channel's topic, modes and members",
    function(ctx, target)
        if target == '' then target = ctx.target end
        local irc = model(ctx.net)
        if not (target and irc and irc_model.is_channel_name(irc, target)) then
            error('not a channel: ' .. tostring(target or 'no buffer'), 0)
        end
        chat.channel_info(ctx.net, target)
        bus.emit('chat.show_channel', {net = ctx.net, target = target})
    end, common.default_first()),
    command('nickinfo', '$R', '[nick]',
        "Show what we know of a nick: its presence, shared channels and last message",
    function(ctx, target)
        if target == '' then target = ctx.target end
        if not target or chat.is_channel(ctx.net, target) or chat.is_server(ctx.net, target) then
            error('not a nick: ' .. tostring(target or 'no buffer'), 0)
        end
        bus.emit('chat.show_nick', {net = ctx.net, target = target})
    end, common.default_first()),
    command('part', '$T', '[reason]', 'Part the shown channel, keeping its buffer; offline, not to rejoin it',
    function(ctx, reason)
        local channel = ctx.target
        if not (channel and chat.is_channel(ctx.net, channel)) then
            error('not a channel: ' .. tostring(channel or 'no buffer'), 0)
        elseif not chat.joined(ctx.net, channel) then
            error('not in ' .. channel, 0)
        end
        chat.part(ctx.net, channel, reason)
    end),
    command('topic', '$T', '[text]', "Set the shown channel's topic, or clear it", function(ctx, text)
        local channel = modes.shown_channel(ctx)
        send.send(ctx.net, 'TOPIC', channel, text)
        chat.refetch_observed(ctx.net, channel)
    end, complete_topic),
}

return M
