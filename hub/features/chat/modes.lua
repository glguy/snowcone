-- Channel operator commands: /mode, quiets and bans, kick and kickban,
-- and op and voice. They act on the shown channel; whether we may is the
-- server's to say.

local ban_mask  <const> = require 'hub.features.chat.masks'
local bus       <const> = require 'hub.runtime.bus'
local chat      <const> = require 'hub.features.chat'
local common    <const> = require 'hub.features.common'
local completion <const> = require 'hub.lib.complete'
local fail      <const> = require 'hub.lib.fail'
local irc_model <const> = require 'hub.net.irc'
local lookup    <const> = require 'hub.features.queries.lookup'
local send      <const> = require 'hub.net.send'
local task      <const> = require 'hub.runtime.task'

local M = {}

local command <const> = common.net_command(chat.name)

--- The shown channel, for a command that acts on it. Whether we may is
--- the server's to say: halfops and opers with override can, unopped.
function M.shown_channel(ctx)
    local irc = irc_model.of(ctx.net)
    local target = ctx.target
    if not (target and irc and irc_model.is_channel_name(irc, target)) then
        fail.raise('not a channel: ' .. tostring(target or 'no buffer'))
    end
    return target
end

-- Refuse a list command whose letter isn't one of the network's lists
-- (CHANMODES type A): where q is the owner prefix, a quiet would be an
-- owner change
local function check_list(ctx, mode)
    local irc = irc_model.of(ctx.net)
    if not (irc and irc.modes_A:find(mode, 1, true)) then
        fail.raise(string.format('%s has no +%s list (CHANMODES)', ctx.net, mode))
    end
end

-- A mask given as one, or a nick to look up
local function is_mask(text)
    return text:find '[!@$]' ~= nil
end

-- Set or unset (change is +b, -q, ...) a list mode on the ban mask of a
-- nick, looking it up first, and kick it when kick is a reason
---@param t hub.Task
local function ban_nick(t, channel, nick, change, kick)
    local found, err = lookup(t, nick)
    if not found then return t:log('chat', '%s', err) end
    t:send('MODE', channel, change, '*!' .. ban_mask(found.user, found.ip, found.host))
    if kick == '' then
        t:send('KICK', channel, found.nick)
    elseif kick then
        t:send('KICK', channel, found.nick, kick)
    end
    chat.refetch_observed(t.net, channel)
end

-- Tab on what to unset: the list's masks and the channel's nicks; a list
-- not yet fetched is asked for, for the next Tab
local function complete_unset(mode)
    return function(ctx, before, seed)
        if before:find '%S' then return {} end
        local irc = irc_model.of(ctx.net)
        local channel = irc and ctx.target and irc_model.known_channel(irc, ctx.target)
        if not channel then return nil end
        local entries = channel.list_modes[mode]
        if not entries then
            chat.fetch_list(ctx.net, channel.name, mode)
            return nil
        end
        local t = {}
        local starts = chat.name_matcher(ctx.net, seed)
        local function offer(s)
            if starts(s) then table.insert(t, s) end
        end
        for mask in pairs(entries) do offer(mask) end
        for _, member in pairs(channel.members) do offer(member.user.nick) end
        table.sort(t)
        return t[1] and t or nil
    end
end

-- A command that sets (sign +) or unsets (-) a list mode: on a mask as
-- given (an extban too), or a nick's ban mask
local function list_command(name, sign, mode, help, manual)
    return command(name, '$g', 'mask|nick', help, function(ctx, arg)
        local channel = M.shown_channel(ctx)
        check_list(ctx, mode)
        if is_mask(arg) then
            send.send(ctx.net, 'MODE', channel, sign .. mode, arg)
            chat.refetch_observed(ctx.net, channel)
        else
            task.spawn(name, {net = ctx.net, owner = chat.name}, ban_nick, channel, arg, sign .. mode)
        end
    end, sign == '+' and completion.default_first() or complete_unset(mode), manual)
end

-- Send changes to a channel's modes, in order, in as few MODE lines as
-- the server's MODES allows arguments
---@param changes {sign: string, flag: string, arg: string|nil}[]
local function send_changes(net, irc, channel, changes)
    -- MODES with no value sets no limit
    local limit = irc.isupport.MODES
    local per = limit == true and math.huge or math.tointeger(tonumber(limit)) or 3
    per = math.max(per, 1)
    local line = {changes = {}, args = {}}
    local lines = {line}
    for _, change in ipairs(changes) do
        if change.arg then
            if #line.args == per then
                line = {changes = {}, args = {}}
                table.insert(lines, line)
            end
            table.insert(line.args, change.arg)
        end
        table.insert(line.changes, change)
    end
    for _, l in ipairs(lines) do
        local modestring, sign = {}, nil
        for _, change in ipairs(l.changes) do
            if change.sign ~= sign then
                sign = change.sign
                table.insert(modestring, sign)
            end
            table.insert(modestring, change.flag)
        end
        send.send(net, 'MODE', channel, table.concat(modestring), table.unpack(l.args))
    end
end

-- Tab on the nicks to change: the channel's members the change would
-- change, but for those already named
local function complete_prefix(change)
    return function(ctx, before, seed)
        local irc = irc_model.of(ctx.net)
        local channel = irc and ctx.target and irc_model.known_channel(irc, ctx.target)
        if not channel then return nil end
        ---@cast irc -nil the channel came from it
        local sign, mode = change:sub(1, 1), change:sub(2)
        local named = {}
        for nick in before:gmatch '[^ ]+' do named[irc_model.fold(irc, nick)] = true end
        local t = {}
        local starts = chat.name_matcher(ctx.net, seed)
        for key, member in pairs(channel.members) do
            local nick = member.user.nick
            if not named[key] and (member.modes[mode] == true) == (sign == '-') and starts(nick) then
                table.insert(t, nick)
            end
        end
        -- names, cycled from whoever spoke last
        return t, true
    end
end

-- Give (+o) or take (-o) a prefix mode for nicks in the shown channel, in
-- as few MODE lines as the server's MODES allows; with no nicks, bare()
local function prefix_command(name, change, help, bare, manual)
    return command(name, '$R', '[nick...]', help, function(ctx, args)
        local channel = M.shown_channel(ctx)
        local changes = {}
        local sign, mode = change:sub(1, 1), change:sub(2)
        for nick in args:gmatch '[^ ]+' do table.insert(changes, {sign = sign, flag = mode, arg = nick}) end
        if not changes[1] then return bare(ctx.net, channel) end
        local irc = irc_model.of(ctx.net)
        ---@cast irc -nil shown_channel needs it
        send_changes(ctx.net, irc, channel, changes)
    end, complete_prefix(change), manual)
end

-- The changes a modestring makes, taking args from the first, by the
-- network's modes; a letter it doesn't have is an error
---@param irc hub.Irc
---@param modestring string
---@param args string[]|nil
---@return hub.ModeChange[]
local function parse_modestring(irc, modestring, args)
    local changes = irc_model.mode_changes(irc, modestring, args)
    for _, change in ipairs(changes) do
        if change.kind == nil then fail.raise('not a channel mode here: ' .. change.flag) end
    end
    return changes
end

-- What a mode's argument is, for its placeholder; another mode's shows
-- as the change, such as +j
local argument_names <const> = {k = 'key', l = 'limit'}

-- /mode's line as the network's modes read it: the modestring, red in the
-- letters the network doesn't have and red whole without any letter,
-- then a word for each change that takes an argument, and any words past
-- those as one, red. Still to come, the modestring, then the arguments of
-- the changes not yet given, by what they are: nick for a prefix mode,
-- mask for a list. When every change sets a list, as +b does, and none is
-- given yet, they are optional: alone they show it.
local function mode_shape(ctx, rest, slot)
    local words = {}
    for lo, word in rest:gmatch '()([^ ]+)' do
        table.insert(words, {lo = lo, hi = lo + #word - 1, word = word})
    end
    if not words[1] then return {words = {}, ghosts = {slot[1]}} end

    local irc = irc_model.of(ctx.net)
    local shown = {}
    if not irc then
        for i, w in ipairs(words) do shown[i] = {lo = w.lo, hi = w.hi, ok = true} end
        return {words = shown, ghosts = {}}
    end

    -- the modestring, in runs of letters known and not
    local first = words[1]
    local parsed = irc_model.mode_changes(irc, first.word)
    local changes, unknown, lists = {}, {}, true
    for _, change in ipairs(parsed) do
        if change.kind == nil then
            unknown[change.at] = true
        elseif change.takes then
            table.insert(changes, change)
        end
        if not (change.sign == '+' and change.kind == 'A') then lists = false end
    end
    for i = 1, #first.word do
        local ok = not unknown[i]
        local last = shown[#shown]
        if last and last.ok == ok then
            last.hi = first.lo + i - 1
        else
            table.insert(shown, {lo = first.lo + i - 1, hi = first.lo + i - 1, ok = ok, final = true})
        end
    end
    if not parsed[1] then
        shown = {{lo = first.lo, hi = first.hi, ok = false}}
    end

    -- the arguments, and those left over as one
    for i = 2, math.min(#words, #changes + 1) do
        table.insert(shown, {lo = words[i].lo, hi = words[i].hi, ok = true})
    end
    if #words > #changes + 1 then
        table.insert(shown, {lo = words[#changes + 2].lo, hi = words[#words].hi, ok = false, final = true})
    end

    local ghosts = {}
    for i = #words, #changes do
        local change = changes[i]
        local label = change.kind == 'prefix' and 'nick'
            or change.kind == 'A' and 'mask'
            or argument_names[change.flag] or change.sign .. change.flag
        table.insert(ghosts, {label = label, optional = lists and #words == 1, repeats = false})
    end
    return {words = shown, ghosts = ghosts}
end

-- Tab on a change's argument offers what fits it: the channel's nicks
-- for a prefix mode, a list's masks to unset (fetching a list not yet
-- fetched, for the next Tab), the key to unset
local function complete_mode(ctx, before, seed)
    local irc = irc_model.of(ctx.net)
    local channel = irc and ctx.target and irc_model.known_channel(irc, ctx.target)
    if not channel then return nil end
    ---@cast irc -nil the channel came from it
    local words = {}
    for word in before:gmatch '[^ ]+' do table.insert(words, word) end
    if not words[1] then return nil end
    local ok, parsed = pcall(parse_modestring, irc, words[1])
    if not ok then return nil end

    -- the change whose argument is being typed
    local change, n = nil, 0
    for _, c in ipairs(parsed) do
        if c.takes then
            n = n + 1
            if n == #words then change = c break end
        end
    end
    if not change then return nil end
    local sign, flag = change.sign, change.flag

    local t = {}
    local starts = chat.name_matcher(ctx.net, seed)
    local function offer(s)
        if starts(s) then table.insert(t, s) end
    end
    if irc.mode_to_prefix[flag] then
        for _, member in pairs(channel.members) do offer(member.user.nick) end
        -- names, cycled from whoever spoke last
        return t[1] and t or nil, true
    elseif sign == '-' and irc.modes_A:find(flag, 1, true) then
        local entries = channel.list_modes[flag]
        if not entries then
            chat.fetch_list(ctx.net, channel.name, flag)
            return nil
        end
        for mask in pairs(entries) do offer(mask) end
    elseif sign == '-' and channel.modes and type(channel.modes[flag]) == 'string' then
        offer(channel.modes[flag])
    end
    table.sort(t)
    return t[1] and t or nil
end

-- /mode: changes checked against the network's modes, or the modes shown
local function mode_command()
    local cmd = command('mode', '$R', '[modes [arg...]]',
        "Change the shown channel's modes; with none, or only list modes such as +b, show them",
    function(ctx, args)
        local channel = M.shown_channel(ctx)
        local irc = irc_model.of(ctx.net)
        ---@cast irc -nil shown_channel needs it
        local words = {}
        for word in args:gmatch '[^ ]+' do table.insert(words, word) end
        local modestring = table.remove(words, 1)
        if not modestring then
            chat.refresh_modes(ctx.net, channel)
            bus.emit('chat.show_channel', {net = ctx.net, target = channel})
            return
        end

        local parsed = parse_modestring(irc, modestring, words)
        if not parsed[1] then fail.raise('no modes: ' .. modestring) end

        -- only lists asked for, such as +b or +bq: fetch them, to show
        if not words[1] then
            local lists = true
            for _, change in ipairs(parsed) do
                if not (change.sign == '+' and change.kind == 'A') then
                    lists = false
                end
            end
            if lists then
                for _, change in ipairs(parsed) do chat.fetch_list(ctx.net, channel, change.flag) end
                bus.emit('chat.show_channel', {net = ctx.net, target = channel})
                return
            end
        end

        local n = 0
        for _, change in ipairs(parsed) do
            if change.takes then
                n = n + 1
                if not change.arg then fail.raise(change.sign .. change.flag .. ' needs an argument') end
            end
        end
        if words[n + 1] then
            fail.raise('more arguments than the modes take: ' .. words[n + 1])
        end
        send_changes(ctx.net, irc, channel, parsed)
        chat.refetch_observed(ctx.net, channel)
    end, complete_mode, {
        text = {
            'The modes go together in the first word, and their arguments follow in the same order. '
                .. 'The letters are those the network has.',
            'It changes channels only; /umode changes your own modes.',
        },
        examples = {
            {'/mode', "show the channel's modes, topic and members"},
            {'/mode +b', 'show its bans'},
            {'/mode +nt-s', 'set n and t, and unset s'},
            {'/mode +k secret', 'set a key'},
            {'/mode +vv alice bob', 'voice two nicks'},
            {'/mode +v-o alice alice', 'take op from a nick and leave it voiced'},
            {'/mode +b *!*@192.0.2.7', 'ban a mask'},
        },
        see = {'op', 'voice', 'ban', 'quiet', 'chaninfo', 'umode'},
    })

    cmd.shape = mode_shape
    return cmd
end

-- Ask ChanServ (Atheme) for a prefix mode of our own
local function from_chanserv(request)
    return function(net, channel)
        send.send(net, 'PRIVMSG', 'ChanServ', request .. ' ' .. channel)
    end
end

-- Drop a prefix mode of our own, which needs no services
local function drop_own(change)
    return function(net, channel)
        send.send(net, 'MODE', channel, change, irc_model.of(net).nick)
    end
end

-- How /quiet and /ban read what they are given, which /unquiet and
-- /unban read the same way
local mask_text <const> = 'Anything with !, @ or $ in it is a mask and goes to the server as you typed it. Anything '
    .. 'else is a nick: snowcone looks the user up and makes the mask from their host if it is a cloak, or '
    .. 'else from their address, with their username if ident vouched for it.'

M.commands = {
    mode_command(),
    list_command('quiet', '+', 'q', 'Quiet a mask, or a nick by its ban mask, in the shown channel', {
        text = {
            'Someone quieted may stay in the channel but not speak there, unless they have voice or op. A '
                .. 'network without a +q list refuses it.',
            mask_text,
        },
        examples = {
            {'/quiet alice', 'a nick, by the mask of their address or cloak'},
            {'/quiet *!*@192.0.2.7', 'a mask'},
            {'/quiet $~a', 'everyone not logged in to an account, on Solanum'},
        },
        see = {'unquiet', 'ban', 'voice', 'mode'},
    }),
    list_command('ban', '+', 'b', 'Ban a mask, or a nick by its ban mask, from the shown channel', {
        text = {
            'A ban keeps people from joining and, on Solanum, from speaking without voice or op. It does not '
                .. 'remove anyone already there; /kickban does.',
            mask_text,
        },
        examples = {
            {'/ban alice', 'a nick, by the mask of their address or cloak'},
            {'/ban *!*@192.0.2.7', 'a mask'},
            {'/ban $a:alice', 'an account, whatever its nick or address, on Solanum'},
        },
        see = {'unban', 'kickban', 'quiet', 'mode'},
    }),
    command('kick', '$a $T', 'nick [reason]', 'Kick a nick from the shown channel', function(ctx, nick, reason)
        local channel = M.shown_channel(ctx)
        if reason ~= '' then
            send.send_typed(ctx.net, nil, 'KICK', channel, nick, reason)
        else
            send.send(ctx.net, 'KICK', channel, nick)
        end
    end),
    command('kickban', '$a $T', 'nick [reason]', 'Ban a nick from the shown channel and kick it',
    function(ctx, nick, reason)
        local channel = M.shown_channel(ctx)
        check_list(ctx, 'b')
        -- the reason is typed: too long, refused before the ban is set
        local why = send.too_long(ctx.net, nil, 'KICK', channel, nick, reason)
        if why then fail.raise(why) end
        task.spawn('kickban', {net = ctx.net, owner = chat.name}, ban_nick, channel, nick, '+b', reason)
    end, nil, {
        text = {'Bans the mask /ban would use for the nick, then kicks them. It takes a nick, not a mask.'},
        examples = {
            {'/kickban alice', 'without a reason'},
            {'/kickban alice please stop', 'with one, which the channel sees'},
        },
        see = {'ban', 'kick', 'unban', 'quiet'},
    }),
    list_command('unquiet', '-', 'q', 'Unquiet a mask, or a nick by its ban mask, in the shown channel', {
        text = {
            'The mask must be the one on the list; Tab offers those, and /mode +q shows them. A nick removes '
                .. 'only the mask /quiet would set for them now, so a quiet set another way stays.',
        },
        examples = {
            {'/unquiet *!*@192.0.2.7', 'a mask on the list'},
            {'/unquiet alice', 'a nick, by the mask of their address or cloak'},
        },
        see = {'quiet', 'unban', 'mode'},
    }),
    list_command('unban', '-', 'b', 'Unban a mask, or a nick by its ban mask, from the shown channel', {
        text = {
            'The mask must be the one on the list; Tab offers those, and /mode +b shows them. A nick removes '
                .. 'only the mask /ban would set for them now, so a ban set another way stays.',
        },
        examples = {
            {'/unban *!*@192.0.2.7', 'a mask on the list'},
            {'/unban alice', 'a nick, by the mask of their address or cloak'},
        },
        see = {'ban', 'unquiet', 'mode'},
    }),
    prefix_command('op', '+o', 'Op nicks in the shown channel, or yourself through ChanServ',
        from_chanserv 'OP', {
            text = {'With no nick it asks ChanServ, so the channel must be registered and let you be an op.'},
            examples = {
                {'/op alice bob', 'op two nicks'},
                {'/op', 'ask ChanServ to op you'},
            },
            see = {'deop', 'voice', 'mode'},
        }),
    prefix_command('deop', '-o', 'Deop nicks in the shown channel, or yourself', drop_own '-o', {
        examples = {
            {'/deop alice', 'take op from a nick'},
            {'/deop', 'drop your own'},
        },
        see = {'op', 'devoice', 'mode'},
    }),
    prefix_command('voice', '+v', 'Voice nicks in the shown channel, or yourself through ChanServ',
        from_chanserv 'VOICE', {
            text = {'With no nick it asks ChanServ, so the channel must be registered and let you have voice.'},
            examples = {
                {'/voice alice bob', 'voice two nicks'},
                {'/voice', 'ask ChanServ to voice you'},
            },
            see = {'devoice', 'op', 'mode'},
        }),
    prefix_command('devoice', '-v', 'Devoice nicks in the shown channel, or yourself', drop_own '-v', {
        examples = {
            {'/devoice alice', 'take voice from a nick'},
            {'/devoice', 'drop your own'},
        },
        see = {'voice', 'deop', 'mode'},
    }),
}

return M
