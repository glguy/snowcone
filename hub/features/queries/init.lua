-- Queries: what a user asks of the server and reads as a reply, on any
-- network, whatever features it has. Each runs as a network task, logs
-- one line that opens the reply, and emits it for the UI to show:
--
--   who.lua       WHO
--   whois.lua     WHOIS
--   whowas.lua    WHOWAS
--   listing.lua   the replies that list things: STATS, TRACE, MOTD, LIST
--                 (its filters in list.lua) and the rest it names
--   accept.lua    ACCEPT's list, after each change to it too
--
-- FINDFORWARDS and services' INFO about a nick or a channel
-- (M.services_info) are answered by notices, which show as any other.
--
-- For features to ask on the way to something else:
--
--   lookup.lua    a user's username, host and address, for a ban
--   testmask.lua  reading TESTMASK's count
--   ip_org.lua    the organization of an address (a local database)
--
-- This module holds their commands. Not a feature of a network but always
-- loaded; any feature may require these modules, and they require no
-- feature's.

local accept    <const> = require 'hub.features.queries.accept'
local common    <const> = require 'hub.features.common'
local completion <const> = require 'hub.lib.complete'
local fail      <const> = require 'hub.lib.fail'
local irc_model <const> = require 'hub.net.irc'
local ircd      <const> = require 'hub.net.ircd'
local list      <const> = require 'hub.features.queries.list'
local listing   <const> = require 'hub.features.queries.listing'
local log       <const> = require 'hub.runtime.log'
local manager   <const> = require 'hub.net.manager'
local send      <const> = require 'hub.net.send'
local task      <const> = require 'hub.runtime.task'
local who       <const> = require 'hub.features.queries.who'
local whois     <const> = require 'hub.features.queries.whois'
local whowas    <const> = require 'hub.features.queries.whowas'

local M = {}

M.name = 'queries'

-- A command on a network, whatever its features
---@param name string
---@param spec string
---@param usage string|nil
---@param help string
---@param fn function
---@param complete hub.Complete|nil
---@param manual hub.CommandManual|nil
---@return table
local function command(name, spec, usage, help, fn, complete, manual)
    return {name = name, spec = spec, usage = usage, scope = 'net', group = M.name, help = help, fn = fn,
        complete = complete, manual = manual}
end

--- Change the accept list, each word a nick to add or -nick to take off,
--- then show it as it is, in the detail pane. Not connected, it logs so.
---@param net string
---@param words string[] none only shows it
function M.accept(net, words)
    local rec = HUB.state.nets[net]
    if not (rec and rec.phase == 'connected') then
        return log.add_net(net, accept.name, '%s is not connected', net)
    end
    if words[1] then send.send(net, 'ACCEPT', table.concat(words, ',')) end
    accept.fetch(net)
end

--- WHOIS a nick, on its server (with idle time) if `remote`; the reply
--- opens in the detail pane.
---@param net string
---@param nick string
---@param remote boolean|nil
---@return hub.Task task the task asking, whose id the reply carries (hub.Whois.task)
function M.whois(net, nick, remote)
    return task.spawn('whois', {net = net, owner = M.name}, whois, nick, remote or false)
end

--- WHOWAS a nick, at most `count` entries if given; the reply opens in
--- the detail pane.
---@param net string
---@param nick string
---@param count integer|nil
---@return hub.Task task the task asking, whose id the reply carries (hub.Whowas.task)
function M.whowas(net, nick, count)
    return task.spawn('whowas', {net = net, owner = M.name}, whowas, nick, count)
end

--- Ask services about a nick (NickServ INFO, of the nick: =name) or a
--- channel (ChanServ INFO). The answer comes as notices, shown as any
--- other.
---@param net string
---@param name string
function M.services_info(net, name)
    local irc = irc_model.of(net)
    if irc and irc_model.is_channel_name(irc, name) then
        send.send(net, 'PRIVMSG', 'ChanServ', 'INFO ' .. name)
    else
        send.send(net, 'PRIVMSG', 'NickServ', 'INFO =' .. name)
    end
end

--- Ask a server for a listing as the command of the same name does: its
--- MOTD, INFO, LUSERS, VERSION, ADMIN or TIME; all but LUSERS of a nick's
--- server too. The listing that comes names the task (hub.Listing.task).
---@param net string
---@param kind 'motd'|'info'|'lusers'|'version'|'admin'|'time'
---@param target string|nil ours when nil
---@return hub.Task
function M.listing(net, kind, target)
    return task.spawn(kind, {net = net, owner = M.name}, listing[kind], target)
end

--- Whether a network can MASKTRACE: connected as an operator, on an
--- ircd that has it (OFTC hybrid doesn't).
---@param net string
---@return boolean
function M.can_masktrace(net)
    local irc = manager.connected(net)
    return irc ~= nil and irc.oper == true and not ircd.hybrid(net)
end

--- MASKTRACE the users a [nick!]user@host mask matches, and a realname
--- mask; the reply opens in the detail pane.
---@param net string
---@param mask string
---@param gecos string|nil
---@return hub.Task
function M.masktrace(net, mask, gecos)
    return task.spawn('masktrace', {net = net, owner = M.name}, listing.masktrace, mask, gecos)
end

-- Tab on the options offers formats for what a WHO is mostly for:
-- every field (bar the token and oplevel), who's who and addresses;
-- and o, alone or with every field, for operators only. The address is asked for only while
-- we're opered, as the server hides it from the rest, and the
-- channel not for a channel's WHO, as it would be the same on every
-- row. A server without WHOX takes o only after the mask 0.
local function complete_who(ctx, before, seed)
    local words = {}
    for word in before:gmatch '[^ ]+' do table.insert(words, word) end
    if #words == 0 then return nil end -- the mask: nicks and channels
    if #words > 1 then return {} end
    local irc = irc_model.of(ctx.net)
    if not irc then return {} end
    local mask = words[1]
    local offered
    if not irc.isupport.WHOX then
        offered = mask == '0' and {'o'} or {}
    else
        local channel = irc_model.is_channel_name(irc, mask:match '^!(.+)$' or mask)
        local function format(letters)
            if channel then letters = letters:gsub('c', '') end
            if not irc.mode.o then letters = letters:gsub('i', '') end
            return '%' .. letters
        end
        local all = format 'cuihsnfdlar'
        offered = {all, format 'cnfar', format 'nuihar', 'o', 'o' .. all}
    end
    local t = {}
    for _, option in ipairs(offered) do
        if option:sub(1, #seed) == seed then table.insert(t, option) end
    end
    return t
end

local function who_command()
    return command('who', '$a $g?', 'mask [options]',
        'WHO a channel, nick or mask; options are o for operators only, then a WHOX %format',
    function(ctx, mask, options)
        -- a server without WHOX would answer a format with the plain
        -- reply, not the one asked for, and reads a +flags or -flags
        -- mask as a search whose end the task can't tell
        local irc = irc_model.of(ctx.net)
        if irc and not irc.isupport.WHOX then
            if options and select(2, who.parse_options(options)) then
                fail.raise(ctx.net .. ' does not support WHOX formats')
            elseif mask:find '^[+-]' then
                fail.raise(ctx.net .. ' reads ' .. mask .. ' as a search by flags; send it with /quote WHO')
            end
        end
        task.spawn('who', {net = ctx.net, owner = M.name}, who.run, mask, options)
    end, complete_who, {
        text = {
            'A mask is matched against the nick, username, host, server and realname. Invisible users are '
                .. "left out unless you share a channel; an operator's !mask finds them (operspy).",
            'A server may stop at a limit, and then the reply says so.',
        },
        examples = {
            {'/who #snowcone', 'the users in a channel'},
            {'/who *.example.net', 'users from those hosts, or on those servers'},
            {'/who 0 o', "the network's operators"},
            {'/who #snowcone %nuhar', 'choose the columns: nick, username, host, account, realname'},
            {'/who *.example.net o%ns', 'operators only, by nick and server'},
        },
        sections = {
            {
                title = 'Masks',
                {'#channel, nick', 'that channel, or that user'},
                {'*, ?', 'in a mask, any text, and any one character'},
                {'0', 'everyone'},
                {'*', 'alone, on Solanum: only the first channel you are in'},
            },
            {
                title = 'Columns after %, where the server has WHOX',
                {'n u h r', 'nick, username, host, realname'},
                {'i a s', 'IP address, account, server'},
                {'c f o', 'a channel, status (away, operator, op or voice), op level'},
                {'l d', 'idle seconds, hops away'},
                {'t', 'a token of up to 3 characters you give after a comma: %tna,42'},
            },
        },
        see = {'whois', 'scan', 'masktrace', 'chantrace'},
    })
end

-- SCAN's options, as Solanum reads them, each true when it takes a value
local scan_options <const> = {['no-list'] = false, list = false, global = false, ['list-max'] = true, mask = true}

local function complete_scan(_, before, seed)
    if not before:find '%S' then return {} end
    local options = {}
    for option in pairs(scan_options) do table.insert(options, option) end
    return completion.starting(options, seed)
end

local function scan_command()
    return command('scan', '$a $R', '+modes[-modes] [option...]',
        'SCAN UMODES: the users with some user modes and without others, shown as a table',
    function(ctx, modes, rest)
        if ircd.hybrid(ctx.net) then fail.raise('OFTC hybrid has no SCAN') end
        if not modes:find '^[+-]' then fail.raise('modes start with + or -: ' .. modes) end
        local args = {modes}
        local words = {}
        for w in rest:gmatch '%S+' do table.insert(words, w) end
        local i = 1
        while i <= #words do
            local option = words[i]:lower()
            local takes = scan_options[option]
            if takes == nil then fail.raise('not a SCAN option: ' .. words[i]) end
            table.insert(args, option)
            if takes then
                local value = words[i + 1]
                if not value then fail.raise(option .. ' takes a value') end
                if option == 'list-max' and not math.tointeger(tonumber(value)) then
                    fail.raise('list-max takes a number: ' .. value)
                end
                table.insert(args, value)
                i = i + 1
            end
            i = i + 1
        end
        task.spawn('scan', {net = ctx.net, owner = M.name}, listing.scan, args)
    end, complete_scan, {
        text = {
            'Finds the users of your server who have every mode after + and none of those after -. '
                .. 'It needs operator access, and OFTC hybrid has no SCAN.',
        },
        sections = {{
            title = 'Options',
            {'global', 'search the whole network; listing its users takes operspy'},
            {'no-list', 'only count them'},
            {'list-max n', 'list at most n, in place of 500; 0 lists them all'},
            {'mask nick!user@host', 'only those the mask matches'},
        }},
        examples = {
            {'/scan +o', 'the operators on your server'},
            {'/scan -i', 'users who are not invisible'},
            {'/scan +o global no-list', 'how many operators the network has'},
            {'/scan +i-w mask *!*@*.example.net', 'invisible, without wallops, from those hosts'},
        },
        see = {'who', 'masktrace', 'etrace'},
    })
end

-- A LIST running on a network: another would stop it, and list nothing
local function listing_channels(net)
    return task.find('list', net) ~= nil
end

local function list_command()
    return command('list', '$R', '[filter...]',
        'LIST the channels, shown as a table; filters go by name, users or age',
    function(ctx, rest)
        local irc = irc_model.of(ctx.net)
        if not irc then fail.raise(ctx.net .. ' is not connected') end
        ---@cast irc -nil fail.raise raised otherwise
        if listing_channels(ctx.net) then fail.raise('a LIST is running on ' .. ctx.net) end
        local words = {}
        for w in rest:gmatch '[^%s,]+' do table.insert(words, w) end
        local filter = list.parse(ctx.net, irc, words)
        task.spawn('list', {net = ctx.net, owner = M.name}, listing.list, filter)
    end, nil, {
        text = {
            'Without a filter, a server may leave out its smallest channels; >0 lists those too.',
            'A channel must pass every filter. They go in any order, one of each kind, and a network '
                .. 'takes the kinds its ELIST names.',
        },
        sections = {{
            title = 'Filters',
            {'#channel', 'that channel alone'},
            {'*mask*', 'names that match: * is any text and ? any one character'},
            {'!*mask*', "names that don't match"},
            {'>n, <n', 'more, or fewer, than n users'},
            {'C<n, C>n', 'created less, or more, than n minutes ago'},
            {'T<n, T>n', 'topic set less, or more, than n minutes ago'},
        }},
        examples = {
            {'/list >100', 'channels with more than 100 users'},
            {'/list *linux* >10', 'names with linux in them, and more than 10 users'},
            {'/list #python* !*-ops', 'names starting with #python, but not ending with -ops'},
            {'/list C<60', 'channels created in the last hour'},
        },
        see = {'chaninfo', 'findforwards'},
    })
end

function M.subscribe(sub)
    sub.on('net.discarded', function(ev)
        common.drop_state(M.name, ev.net)
        accept.drop(ev.net)
    end)
end

-- Tab on a command's lone argument, a server or nick: the servers
-- starting with it, or else the default
local function server_or_nick(ctx, before, seed)
    if before:find '%S' then return {} end
    local t = common.complete_server(ctx.net, seed)
    return t[1] and t or nil
end

-- A command that asks a server for the listing of its name
local function listing_command(name)
    return command(name, '$g?', '[target]',
        string.format("The %s of a server, a nick's server or your own, shown as a table", name:upper()),
    function(ctx, target)
        M.listing(ctx.net, name, target)
    end, server_or_nick)
end

-- ETRACE's options, as Solanum reads them
local etrace_options <const> = {'-full', '-v4', '-v6'}

-- The letters are those of Solanum's modules/m_stats.c and OFTC hybrid's
---@type hub.CommandManual
local stats_manual <const> = {
    text = {
        'Each server software has letters of its own, and a server may keep more of them for operators than '
            .. 'these lists say. The case matters where both are listed.',
        'After l or L a nick may go in place of the server.',
    },
    examples = {
        {'/stats u', 'how long your server has been up'},
        {'/stats p', 'the operators online'},
        {'/stats P irc.example.net', 'the ports of another server'},
        {'/stats l alice', "one user's connection"},
    },
    sections = {
        {
            title = 'Letters on Solanum',
            {'u', 'how long the server has been up'},
            {'p', 'the operators online'},
            {'v', 'the servers linked to it'},
            {'?', 'the same, with their queues and traffic'},
            {'l, L', 'connections, with their queues and traffic, by hostname or address'},
            {'P', 'the ports it listens on'},
            {'i', 'auth blocks: who may connect, and as what class'},
            {'y', 'connection classes'},
            {'o', 'operator blocks'},
            {'c', 'connect blocks: the servers it may link to'},
            {'k, K', 'temporary, or permanent, K-Lines'},
            {'n', 'DNS blacklists'},
            {'m', 'how often each command was used'},
        },
        {
            title = 'For operators',
            {'g', 'K-Lines set on the whole network'},
            {'d, D', 'temporary, or permanent, D-Lines'},
            {'e', 'addresses exempt from D-Lines'},
            {'x, X', 'temporary and network-wide, or permanent, X-Lines'},
            {'q, Q', 'temporary and network-wide, or permanent, RESVs'},
            {'O', 'privilege sets'},
            {'C', 'capabilities of clients and servers'},
            {'s', 'secure blocks'},
            {'r', 'CPU time and other resources used'},
            {'t', 'counts of connections and traffic'},
            {'z', 'memory'},
        },
        {
            title = 'For server admins',
            {'A', 'the DNS servers it asks'},
            {'b', 'nicks held after a netsplit'},
            {'B', 'hash tables'},
            {'E', 'timed events'},
            {'f', 'open file descriptors'},
            {'S', 'TLS helper processes'},
        },
        {
            title = 'Different on OFTC hybrid, which has no b, B, s or S',
            {'C', 'connect blocks, as c'},
            {'O', 'operator blocks, as o'},
            {'g, G', 'pending, or active, G-Lines'},
            {'V', 'rules for the G-Lines it refuses'},
            {'h', 'hooks, for admins'},
            {'H', 'hub and leaf rules'},
            {'n', 'connection counts by address and range'},
            {'q', 'all the RESVs'},
            {'U', 'shared blocks'},
            {'x', 'all the X-Lines'},
            {'Z', 'compressed links'},
        },
    },
    see = {'trace', 'privs', 'lusers', 'testline'},
}

M.commands = {
    who_command(),
    command('stats', '$a $g?', 'letter [server]', "STATS a letter, of a server or your own, shown as tables",
    function(ctx, letter, server)
        -- the server takes the first byte, and names it in the end
        if not letter:match '^%g$' then fail.raise('a STATS letter is one ASCII character: ' .. letter) end
        task.spawn('stats', {net = ctx.net, owner = M.name}, listing.stats, letter, server)
    end, common.server_at(1), stats_manual),
    command('trace', '$g?', '[target]', 'TRACE a server or nick, or your server, shown as tables',
    function(ctx, target)
        task.spawn('trace', {net = ctx.net, owner = M.name}, listing.trace, target)
    end, server_or_nick, {
        text = {
            'A server answers with the servers linked to it, its operators and, for an operator, its users. '
                .. 'A nick gives one user, with their connection class. For either, each server on the way '
                .. 'adds a row, which shows the path there.',
        },
        examples = {
            {'/trace', 'your own server'},
            {'/trace irc.example.net', 'another server, and the path to it'},
            {'/trace alice', 'one user, and the path to their server'},
        },
        see = {'etrace', 'masktrace', 'chantrace', 'whois'},
    }),
    listing_command 'motd',
    listing_command 'info',
    listing_command 'version',
    listing_command 'admin',
    listing_command 'time',
    command('lusers', '$g?', '[server]', 'LUSERS: the counts of users, operators, channels and servers',
    function(ctx, server)
        M.listing(ctx.net, 'lusers', server)
    end, common.server_at(0)),
    command('privs', '$g?', '[nick]', "PRIVS: a nick's operator privileges, or yours, shown as a table",
    function(ctx, nick)
        if ircd.hybrid(ctx.net) then fail.raise('OFTC hybrid has no PRIVS') end
        task.spawn('privs', {net = ctx.net, owner = M.name}, listing.privs, nick)
    end, completion.default_first(), {
        text = {
            "Anyone may ask for their own. To see another user's you need the oper:privs privilege. OFTC "
                .. 'hybrid has no PRIVS.',
        },
        examples = {
            {'/privs', 'your own'},
            {'/privs alice', "another operator's"},
        },
        see = {'grant', 'oper', 'stats'},
    }),
    scan_command(),
    list_command(),
    command('findforwards', '$g', 'channel', 'FINDFORWARDS: the channels that forward (+f) to a channel',
    function(ctx, channel)
        if ircd.hybrid(ctx.net) then fail.raise('OFTC hybrid has no FINDFORWARDS') end
        local irc = irc_model.of(ctx.net)
        if irc and not irc_model.is_channel_name(irc, channel) then fail.raise('not a channel: ' .. channel) end
        send.send(ctx.net, 'FINDFORWARDS', channel)
    end, completion.default_first(), {
        text = {
            'Takes op in the channel, or operator access. It finds the channels whose +f names this one, but not '
                .. 'bans that forward here. The answer is a notice from the server. OFTC hybrid has no FINDFORWARDS.',
        },
        examples = {{'/findforwards #snowcone', 'the channels that send people to #snowcone'}},
        see = {'mode', 'chaninfo', 'list'},
    }),
    -- /help is ours
    -- the server's topics are its own
    command('serverhelp', '$g?', '[topic]', "The server's HELP on a topic, or its index, shown as a table",
    function(ctx, topic)
        task.spawn('help', {net = ctx.net, owner = M.name}, listing.help, topic)
    end, completion.nothing),
    command('whois', '$g', 'nick', 'WHOIS a nick, shown in the detail pane', function(ctx, nick)
        M.whois(ctx.net, nick)
    end, completion.default_first(), {
        text = {
            'Asks your own server, which may leave out the idle time of a user on another; /wii asks '
                .. "the user's server. /nickinfo shows what snowcone knows without asking.",
        },
        examples = {
            {'/whois alice', 'one user'},
            {'/whois !alice', 'with the channels hidden from you too, for an operator (operspy)'},
        },
        see = {'wii', 'nickinfo', 'whowas', 'who'},
    }),
    command('wii', '$a', 'nick', 'WHOIS a nick on its server (with idle time)', function(ctx, nick)
        M.whois(ctx.net, nick, true)
    end, completion.default_first(), {
        text = {
            "As /whois, but answered by the user's own server, which knows how long they have been idle. "
                .. 'It takes longer when that server is far away.',
        },
        examples = {{'/wii alice', 'the same as /quote WHOIS alice alice'}},
        see = {'whois', 'nickinfo', 'whowas'},
    }),
    command('whowas', '$a $i?', 'nick [count]', 'WHOWAS a nick, at most count entries',
    function(ctx, nick, count)
        if count and count < 1 then fail.raise('count must be a positive number: ' .. count) end
        M.whowas(ctx.net, nick, count)
    end, completion.default_first(), {
        text = {
            'Shows who used a nick lately, each with their address, realname and server, for those who have '
                .. 'left or changed nick. A server remembers only so many, so an old one may be gone.',
        },
        examples = {
            {'/whowas alice', 'everyone the server remembers'},
            {'/whowas alice 3', 'the last three'},
        },
        see = {'whois', 'nickinfo', 'who'},
    }),
    command('masktrace', '$a $R', '[nick!]user@host [realname]',
        'MASKTRACE the users a mask matches, shown as a table',
    function(ctx, mask, gecos)
        if ircd.hybrid(ctx.net) then fail.raise('OFTC hybrid has no MASKTRACE') end
        if not listing.masktrace_mask(mask) then fail.raise('not a [nick!]user@host mask: ' .. mask) end
        M.masktrace(ctx.net, mask, gecos ~= '' and gecos or nil)
    end, completion.default_first(), {
        text = {
            'Finds users on the whole network, with the server each is on. It needs operator access, and '
                .. 'OFTC hybrid has no MASKTRACE.',
            'In the mask, * is any text and ? any one character, and the host may also be an address or a '
                .. 'range. A realname after it must match too, and takes the wildcards of an X-Line.',
        },
        examples = {
            {'/masktrace *@192.0.2.0/24', 'everyone in a range'},
            {'/masktrace *!~web@*', 'everyone with a username'},
            {'/masktrace guest*!*@*.example.net', 'by nick and host'},
            {'/masktrace *@* *free*money*', 'by realname'},
        },
        see = {'who', 'scan', 'etrace', 'xline'},
    }),
    command('chantrace', '$g', '[!]channel',
        "CHANTRACE a channel's users, shown as a table; ! for one you aren't on (operspy)",
    function(ctx, channel)
        if ircd.hybrid(ctx.net) then fail.raise('OFTC hybrid has no CHANTRACE') end
        local irc = irc_model.of(ctx.net)
        if irc and not irc_model.is_channel_name(irc, channel:match '^!(.+)$' or channel) then
            fail.raise('not a channel: ' .. channel)
        end
        task.spawn('chantrace', {net = ctx.net, owner = M.name}, listing.chantrace, channel)
    end, completion.default_first(), {
        text = {
            "Shows each user's server, address and realname. You must be in the channel, or have operspy "
                .. 'and put ! before its name, which the network may report to other operators. OFTC hybrid has '
                .. 'no CHANTRACE.',
        },
        examples = {
            {'/chantrace #snowcone', 'a channel you are in'},
            {'/chantrace !#badplace', 'one you are not in (operspy)'},
        },
        see = {'chaninfo', 'masktrace', 'who'},
    }),
    command('etrace', '$g?', '[-full|-v4|-v6|nick]', "ETRACE your server's users, or a nick, shown as a table",
    function(ctx, arg)
        task.spawn('etrace', {net = ctx.net, owner = M.name}, listing.etrace, arg)
    end, function(_, before, seed)
        -- an option, or else a nick
        if before:find '%S' then return {} end
        if seed:sub(1, 1) ~= '-' then return nil end
        return completion.starting(etrace_options, seed)
    end, {
        text = {
            'Shows the class, address and realname of each user of your own server. It needs operator access. '
                .. 'On Solanum a nick may be on any server; OFTC hybrid shows nothing for one on another. '
                .. 'For users across the network, use /masktrace.',
        },
        examples = {
            {'/etrace', "your server's users"},
            {'/etrace -v6', 'only those connected over IPv6'},
            {'/etrace alice', 'one user'},
        },
        sections = {{
            title = 'Options',
            {'-full', "add the parts of each user's USER line that the server otherwise ignores"},
            {'-v4, -v6', 'only users connected over IPv4, or over IPv6, on Solanum'},
        }},
        see = {'masktrace', 'chantrace', 'trace', 'scan'},
    }),
    command('accept', '$R', '[[-]nick...]',
        'Let nicks message you past +g (caller ID), or with - no longer, then show the list; with none, show it',
    function(ctx, rest)
        local words = {}
        for word in rest:gmatch '%S+' do
            -- the server reads a , as between nicks and a * first as the list
            if not word:match '^%-?[^,*-][^,*]*$' then fail.raise('not a nick or -nick: ' .. word) end
            table.insert(words, word)
        end
        M.accept(ctx.net, words)
    end, nil, {
        text = {
            'With user mode g set (/umode +g), the server holds back private messages from anyone not on '
                .. 'this list. It keeps the list only while you are connected, and drops a user who leaves.',
        },
        examples = {
            {'/accept alice', 'let alice message you'},
            {'/accept bob -alice', 'add bob and take off alice'},
            {'/accept', 'show the list'},
        },
        see = {'umode'},
    }),
}

return M
