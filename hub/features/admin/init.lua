-- Server administration: the commands for running the servers, which
-- most opers have no privileges for, with the arguments as Solanum's
-- handlers read them:
--
--   /modlist [pattern] [server]   the modules loaded, shown as a table
--   /modload [path/]module [server]                  (modules/core/m_modules.c)
--   /modunload module [server]
--   /modreload module [server]
--   /modrestart [server]          unload every module, then load autoload's
--   /serverconnect server [port] [from]   CONNECT     (modules/m_connect.c)
--   /serverquit server [reason]           SQUIT       (modules/core/m_squit.c)
--   /serverrehash [option] [server]       REHASH      (modules/m_rehash.c)
--   /serverdie server                     DIE         (modules/core/m_die.c)
--   /serverrestart server                 RESTART     (modules/m_restart.c)
--   /grant nick privset|deoper            GRANT       (modules/m_grant.c)
--   /dehelper nick                        DEHELPER    (extensions/helpops.c)
--   /shedding server rate reason          SHEDDING    (extensions/m_shedding.c)
--   /shedding server OFF
--
-- A module command's server may be a mask, sent on to each server it
-- matches, but for MODLIST: its listing takes the first end, so it asks
-- one server, named without wildcards. As REHASH's: a lone word is a
-- server when it has a dot or a wildcard, else an option. DIE and
-- RESTART name the server to stop, which must be its name in full: the
-- server checks it, as the confirmation. SHEDDING's server is a name
-- without wildcards, and its rate seconds between users shed, at least
-- 5. These but MODLIST have no numeric reply: the server says what it did
-- in a notice, and in server notices to opers with +s.
--
-- OFTC hybrid has CONNECT, SQUIT, DIE and RESTART alike, but only of our
-- server for the last two, and REHASH of its own options and only ours. It
-- manages modules with its MODULE command, which these don't cover, and
-- has no GRANT or DEHELPER. Its SHEDDING (modules/m_shedding.c) takes
-- whether to shed operators too before the reason, 0 or 1: we send 0.

local common  <const> = require 'hub.features.common'
local completion <const> = require 'hub.lib.complete'
local fail    <const> = require 'hub.lib.fail'
local ircd    <const> = require 'hub.net.ircd'
local listing <const> = require 'hub.features.queries.listing'
local send    <const> = require 'hub.net.send'
local task    <const> = require 'hub.runtime.task'

local M = {}

M.name = 'admin'

local admin_command <const> = common.net_command(M.name)

-- A command Solanum has and hybrid doesn't, refused on hybrid with a hint
local function solanum_command(hint)
    return function(name, spec, usage, help, fn, complete, manual)
        return admin_command(name, spec, usage, help, function(ctx, ...)
            if ircd.hybrid(ctx.net) then fail.raise('OFTC hybrid has no ' .. name:upper() .. hint) end
            return fn(ctx, ...)
        end, complete, manual)
    end
end

local module_command <const> = solanum_command '; use /quote MODULE'
local extension_command <const> = solanum_command ''

-- SHEDDING's least rate, in seconds, on both servers
local shed_rate_min <const> = 5

local function words_of(rest)
    local words = {}
    for w in rest:gmatch '[^ ]+' do table.insert(words, w) end
    return words
end

-- REHASH's options, as each server has them
local rehash_options <const> = {
    'BANS', 'DNS', 'HELP', 'MOTD', 'NICKDELAY', 'OMOTD', 'REJECTCACHE', 'SSLD', 'TDLINES', 'THROTTLES',
    'TKLINES', 'TRESVS', 'TXLINES',
}
local rehash_options_hybrid <const> = {'DNS', 'FDLIMIT', 'MOTD', 'OMOTD'}

local function options_of(net)
    return ircd.hybrid(net) and rehash_options_hybrid or rehash_options
end

local function is_option(net, word)
    for _, option in ipairs(options_of(net)) do
        if option == word:upper() then return true end
    end
    return false
end

-- Tab offers the options and servers, and a server after an option;
-- on hybrid, which rehashes only ours, just the options
local function complete_rehash(ctx, before, seed)
    local n = completion.words_before(before)
    local servers = ircd.hybrid(ctx.net) and {} or common.complete_server(ctx.net, seed)
    if n == 1 and is_option(ctx.net, before:match '[^ ]+') then return servers end
    if n > 0 then return {} end
    local t = completion.starting(options_of(ctx.net), seed)
    table.move(servers, 1, #servers, #t + 1, t)
    return t
end

local function rehash_command()
    return admin_command('serverrehash', '$a? $g?', '[option] [server]',
        'REHASH the config, or what an option names (BANS, MOTD, TKLINES ...), on a server or a mask of them',
    function(ctx, option, server)
        -- as the server reads one word
        if option and not server and option:find '[.*?]' then option, server = nil, option end
        if option and not is_option(ctx.net, option) then
            fail.raise(string.format('not a REHASH option: %s (%s)', option, table.concat(options_of(ctx.net), ', ')))
        end
        if server and ircd.hybrid(ctx.net) then fail.raise('OFTC hybrid rehashes only your server') end
        local args = {}
        if option then table.insert(args, option:upper()) end
        if server then table.insert(args, server) end
        send.send(ctx.net, 'REHASH', table.unpack(args))
    end, complete_rehash, {
        text = {
            'Alone, it rereads the configuration of your server. The server says what it did in a notice.',
            'A word with a dot or a wildcard is a server, and any other an option.',
        },
        examples = {
            {'/serverrehash', 'the configuration of your server'},
            {'/serverrehash MOTD', 'its message of the day alone'},
            {'/serverrehash irc.example.net', 'the configuration of another server'},
            {'/serverrehash BANS *', 'the bans, on every server'},
        },
        sections = {
            {
                title = 'Options on Solanum',
                {'BANS', 'reread the permanent bans'},
                {'MOTD, OMOTD, HELP', "reread the messages of the day, the operators' and the help files"},
                {'DNS', "reread the system's resolver configuration"},
                {'SSLD', 'restart the TLS processes'},
                {'TKLINES, TDLINES', "remove the server's own temporary K-Lines, or D-Lines"},
                {'TXLINES, TRESVS', "remove the server's own temporary X-Lines, or RESVs"},
                {'REJECTCACHE, THROTTLES', 'forget the addresses refused, or slowed down'},
                {'NICKDELAY', 'forget the nicks held after a split'},
            },
            {
                title = 'Options on OFTC hybrid, for your server only',
                {'DNS, MOTD, OMOTD', 'as on Solanum'},
                {'FDLIMIT', 'work out the limit on open files again'},
            },
        },
        see = {'serverrestart', 'modreload', 'motd'},
    })
end

-- DIE or RESTART a server, named in full; Solanum takes a remote one as
-- the name to check and the server to send it to, which works for ours
-- too
local function stop_command(name, command, help)
    local servers <const> = common.server_at(0)
    return admin_command(name, '$a', 'server', help, function(ctx, server)
        if server:find '[*?]' then fail.raise(command .. ' names one server in full: ' .. server) end
        if ircd.hybrid(ctx.net) then
            send.send(ctx.net, command, server)
        else
            send.send(ctx.net, command, server, server)
        end
    end, function(ctx, before, seed)
        -- hybrid stops only ours, whose name we don't know
        if ircd.hybrid(ctx.net) then return {} end
        return servers(ctx, before, seed)
    end)
end

-- A command taking a module and maybe a server
local function on_module(name, usage, help)
    local command = name:upper()
    return module_command(name, '$a $g?', usage, help, function(ctx, module, server)
        if server then
            send.send(ctx.net, command, module, server)
        else
            send.send(ctx.net, command, module)
        end
    end, common.server_at(1))
end

M.commands = {
    module_command('modlist', '$a? $g?', '[pattern] [server]',
        'MODLIST the modules loaded, whose names match a pattern, of a server, or of yours, shown as a table',
    function(ctx, pattern, server)
        if server and server:find '[*?]' then fail.raise('MODLIST asks one server, named in full: ' .. server) end
        task.spawn('modlist', {net = ctx.net, owner = M.name}, listing.modlist, pattern, server)
    end, common.server_at(1)),
    on_module('modload', '[path/]module [server]', 'MODLOAD a module, on a server or a mask of them'),
    on_module('modunload', 'module [server]', 'MODUNLOAD a module, on a server or a mask of them'),
    on_module('modreload', 'module [server]', 'MODRELOAD a module, on a server or a mask of them'),
    module_command('modrestart', '$g?', '[server]',
        'MODRESTART: unload every module and load those of autoload, on a server or a mask of them',
    function(ctx, server)
        if server then
            send.send(ctx.net, 'MODRESTART', server)
        else
            send.send(ctx.net, 'MODRESTART')
        end
    end, common.server_at(0)),
    admin_command('serverconnect', '$a $a? $g?', 'server [port] [from]',
        'CONNECT a server to yours, or to the server from; port 0 or none is its connect block\'s',
    function(ctx, server, port, from)
        if port and not math.tointeger(tonumber(port)) then
            -- the server to connect from, with the connect block's port
            if from then fail.raise('the port comes before the server: ' .. port .. ' ' .. from) end
            port, from = '0', port
        end
        if port and (tonumber(port) < 0 or tonumber(port) > 65535) then fail.raise('not a port: ' .. port) end
        local args = {server}
        if port then table.insert(args, port) end
        if from then table.insert(args, from) end
        send.send(ctx.net, 'CONNECT', table.unpack(args))
    end, function(ctx, before, seed)
        -- the server, then the one to connect from in place of a port or
        -- after one; a port has no candidates of its own
        local words = words_of(before)
        if #words < 2 or #words == 2 and math.tointeger(tonumber(words[2])) then
            return common.complete_server(ctx.net, seed)
        end
        return {}
    end, {
        text = {
            'This links two servers. To connect snowcone to a network, use /connect.',
            'The server linking must have a connect block for the other. Port 0 is the port in that block.',
        },
        examples = {
            {'/serverconnect leaf.example.net', 'link it to your server'},
            {'/serverconnect leaf.example.net 0 hub.example.net', 'link it to that hub'},
            {'/serverconnect leaf.example.net hub.example.net', 'the same: the 0 is sent for you'},
            {'/serverconnect leaf.example.net 6697 hub.example.net', 'link them by another port'},
        },
        see = {'serverquit', 'connect'},
    }),
    admin_command('serverquit', '$a $T', 'server [reason]', 'SQUIT a server off the network, with a reason',
    function(ctx, server, reason)
        if reason ~= '' then
            send.send_typed(ctx.net, nil, 'SQUIT', server, reason)
        else
            send.send(ctx.net, 'SQUIT', server)
        end
    end, common.server_at(0, true)),
    rehash_command(),
    stop_command('serverdie', 'DIE', 'DIE: shut a server down, named in full'),
    stop_command('serverrestart', 'RESTART', 'RESTART a server, named in full'),
    -- Tab offers deoper for the privilege set; the others are the
    -- server's configuration
    extension_command('grant', '$a $a', 'nick privset|deoper',
        "GRANT: oper a nick with a privilege set, change its set, or deoper it",
    function(ctx, nick, privset)
        send.send(ctx.net, 'GRANT', nick, privset)
    end, completion.default_first {'deoper'}, {
        text = {
            "Lasts until the user disconnects or loses operator status. The sets are named in the server's "
                .. 'configuration; /stats O lists them.',
        },
        examples = {
            {'/grant alice helper', 'make alice an operator with the set helper, or change to it'},
            {'/grant alice deoper', "take away alice's operator status"},
        },
        see = {'privs', 'stats', 'oper'},
    }),
    extension_command('dehelper', '$a', 'nick', 'DEHELPER: take helper status (+h) from a nick', function(ctx, nick)
        send.send(ctx.net, 'DEHELPER', nick)
    end, completion.default_first()),
    admin_command('shedding', '$a $a $T', 'server rate|OFF [reason]',
        'SHEDDING: disconnect a user from a server every rate seconds, for a reason, until OFF',
    function(ctx, server, rate, reason)
        if server:find '[*?]' then fail.raise('SHEDDING names one server in full: ' .. server) end
        if rate:upper() == 'OFF' then
            if reason ~= '' then fail.raise('OFF takes no reason') end
            return send.send(ctx.net, 'SHEDDING', server, 'OFF')
        end
        -- digits alone: the server would read 1e2 as 1, and hybrid shed every 5
        local seconds = rate:find '^%d+$' and math.tointeger(tonumber(rate))
        if not seconds or seconds < shed_rate_min then
            fail.raise(string.format('a rate is %d seconds or more, or OFF: %s', shed_rate_min, rate))
        end
        if reason == '' then fail.raise('shedding takes a reason') end
        if ircd.hybrid(ctx.net) then
            send.send_typed(ctx.net, nil, 'SHEDDING', server, rate, '0', reason)
        else
            send.send_typed(ctx.net, nil, 'SHEDDING', server, rate, reason)
        end
    end, function(ctx, before, seed)
        local n = completion.words_before(before)
        if n == 0 then return common.complete_server(ctx.net, seed) end
        if n == 1 then return completion.starting({'OFF'}, seed) end
        -- OFF takes no reason
        if words_of(before)[2]:upper() == 'OFF' then return {} end
        return nil
    end, {
        text = {
            'Empties a server slowly, as before maintenance. Solanum spares users exempt from K-Lines, but '
                .. 'not operators. OFTC hybrid spares operators, but nobody else.',
            'The reason goes to operators; the users see only "Server closed connection".',
            'On Solanum it comes from an extension the server must have loaded. To shed operators too on '
                .. 'OFTC hybrid, use /quote SHEDDING server rate 1 :reason.',
        },
        examples = {
            {'/shedding irc.example.net 30 maintenance', 'disconnect a user every 30 seconds'},
            {'/shedding irc.example.net OFF', 'stop'},
        },
        sections = {{
            title = 'Arguments',
            {'server', 'one server, named in full'},
            {'rate', 'the seconds between users, 5 or more'},
            {'reason', 'needed to start, and not taken with OFF'},
        }},
        see = {'serverdie', 'serverrestart'},
    }),
}

return M
