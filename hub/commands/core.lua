-- Commands that don't depend on a network or feature.
--
-- A command body gets a context first, then the arguments its spec parsed.
-- Bodies call runtime, net and feature APIs only, so they also work
-- without a terminal.

local OrderedMap <const> = require 'hub.lib.OrderedMap'
local bus      <const> = require 'hub.runtime.bus'
local byte_cut   <const> = require 'hub.lib.byte_cut'
local certs    <const> = require 'hub.net.certs'
local completion <const> = require 'hub.lib.complete'
local config   <const> = require 'hub.runtime.config'
local dispatch <const> = require 'hub.runtime.dispatch'
local fail     <const> = require 'hub.lib.fail'
local files    <const> = require 'hub.runtime.files'
local log      <const> = require 'hub.runtime.log'
local manager  <const> = require 'hub.net.manager'
local oper     <const> = require 'hub.net.oper'
local own_nick <const> = require 'hub.net.nick'
local plural     <const> = require 'hub.lib.plural'
local quote    <const> = require 'hub.commands.quote'
local irc_model <const> = require 'hub.net.irc'
local sasl     <const> = require 'hub.net.sasl'
local send     <const> = require 'hub.net.send'
local spell    <const> = require 'hub.runtime.spell'
local task     <const> = require 'hub.runtime.task'
local timer    <const> = require 'hub.runtime.timer'

local M = {}

-- A value for a one-line summary: a table by its size, a string quoted,
-- anything else as tostring gives it (which a __tostring can break)
local function summarize(v)
    if type(v) == 'table' then
        local n = 0
        for _ in next, v do n = n + 1 end
        return string.format('table (%s)', plural(n, 'entry', 'entries'))
    elseif type(v) == 'string' then
        return string.format('%q', #v > 60 and byte_cut(v, 60) .. '…' or v)
    end
    local ok, text = pcall(tostring, v)
    return ok and text or '?'
end

-- Tags as IRC reads them: after the @, keys with or without =value,
-- separated by ;
local function good_tags(word)
    for tag in (word:sub(2) .. ';'):gmatch '([^;]*);' do
        if tag:match '^[^=]*' == '' then return false end
    end
    return true
end

-- /quote's line as IRC reads it: tags (a first word starting with @), the
-- command, then its parameters, a word each, until one starting with :
-- takes the rest of the line. Red: tags without a key, a command not of
-- letters and digits, a source (:nick before the command), as /quote
-- sends none, and a NUL anywhere. Still to come, the tags and the command
-- until given, and parameters until there is one.
local function quote_shape(_, rest, slot)
    local words, pos = {}, 1
    local command_at = rest:sub(1, 1) == '@' and 2 or 1
    while true do
        local lo = rest:match('^ *()', pos)
        if lo > #rest then break end
        local hi
        if #words >= command_at and rest:sub(lo, lo) == ':' then
            hi = #rest
        else
            hi = (rest:find(' ', lo, true) or #rest + 1) - 1
        end
        local word = rest:sub(lo, hi)
        local ok, final = true, false
        if word:find('\0', 1, true) then
            ok, final = false, true
        elseif #words + 1 < command_at then
            ok = good_tags(word)
        elseif #words + 1 == command_at then
            final = word:sub(1, 1) == ':'
            ok = not final and word:find '^%w+$' ~= nil
        end
        table.insert(words, {lo = lo, hi = hi, ok = ok, final = final})
        pos = hi + 1
    end
    local tags, command, params = slot[1], slot[2], slot[3]
    local ghosts
    if not words[1] then
        ghosts = {tags, command, params}
    elseif #words < command_at then
        ghosts = {command, params}
    elseif #words == command_at then
        ghosts = {params}
    end
    return {words = words, ghosts = ghosts or {}}
end

-- Tab on /oper's or /sasl's credential: the network's, by name
local function credential_names(kind)
    return completion.one_of(function(ctx)
        local cfg = HUB.state.nets[ctx.net].cfg[kind]
        local names = {}
        for _, credential in ipairs(cfg and cfg.credentials or {}) do
            table.insert(names, credential.name or credential.mechanism)
        end
        return names
    end)
end

M.commands = {
    {
        name = 'reload',
        spec = '$p?',
        usage = '[file]',
        group = 'client',
        complete = files.complete_file,
        help = 'Reload code and configuration, keeping connections and state; a file is read from then on',
        fn = function(_, file)
            file = file and config.user_path(file)
            -- Not from inside the command's own frame: the reload replaces
            -- the code that is running it
            timer.start('commands', 0, 'app.reload', file)
        end,
    },
    {
        name = 'eval',
        spec = '$r',
        usage = 'code',
        group = 'client',
        help = 'Run Lua code and show its values in the detail pane',
        fn = function(_, code)
            local chunk, message = load(code, '=(eval)', 't')
            if not chunk then
                log.add('eval', '%s', message)
                return
            end
            local results = table.pack(pcall(chunk))
            if not results[1] then
                log.add('eval', '%s', tostring(results[2]))
                return
            end
            if results.n == 1 then return end

            -- the values themselves, live, for the UI to show in full
            local value = {code = code, n = results.n - 1, table.unpack(results, 2, results.n)}
            local parts = {}
            for i = 1, value.n do
                parts[i] = summarize(value[i])
            end
            log.add_detail(nil, 'eval', {kind = 'value', data = value}, '%s', table.concat(parts, ', '))
            bus.emit('eval.result', {value = value})
        end,
    },
    {
        name = 'connect',
        spec = '',
        group = 'connection',
        scope = 'net',
        help = 'Connect the network, and keep it connected',
        fn = function(ctx)
            manager.connect(ctx.net)
        end,
    },
    {
        name = 'disconnect',
        spec = '$T',
        usage = '[message]',
        group = 'connection',
        scope = 'net',
        help = 'Disconnect the network and stay disconnected; optional QUIT message',
        fn = function(ctx, message)
            manager.disconnect(ctx.net, message ~= '' and message or nil)
        end,
        manual = {
            text = {
                'The network keeps its buffers and its place in the status bar. /shelve discards them, and '
                    .. '/reconnect comes straight back.',
            },
            examples = {
                {'/disconnect', "leave with the network's quit_message"},
                {'/disconnect gone fishing', 'leave with a message of your own'},
            },
            see = {'connect', 'reconnect', 'shelve', 'quit'},
        },
    },
    {
        name = 'shelve',
        spec = '$T',
        usage = '[message]',
        group = 'connection',
        scope = 'net',
        help = 'Disconnect the network, discard its buffers, and leave it out of the status bar until /connect',
        fn = function(ctx, message)
            manager.shelve(ctx.net, message ~= '' and message or nil)
        end,
        manual = {
            text = {
                'For a network you are done with for now: its messages are gone, and /connect brings the '
                    .. 'network back without them. To keep them, use /disconnect.',
            },
            examples = {
                {'/shelve', "leave with the network's quit_message"},
                {'/shelve moving house', 'leave with a message of your own'},
            },
            see = {'disconnect', 'connect', 'close'},
        },
    },
    {
        name = 'reconnect',
        spec = '',
        group = 'connection',
        scope = 'net',
        help = 'Drop the connection and connect again now, with current configuration',
        fn = function(ctx)
            manager.reconnect(ctx.net)
        end,
    },
    {
        name = 'quote',
        spec = '$r',
        usage = '[@tags] command [arguments]',
        group = 'connection',
        scope = 'net',
        help = 'Send an IRC command, checked; its labeled reply shows in the detail pane',
        shape = quote_shape,
        fn = function(ctx, text)
            if text:find('\0', 1, true) then fail.raise('a NUL byte cannot be sent') end
            local msg, err = snowcone.parse_irc(text)
            if not msg then
                ---@cast err string parse_irc gives a reason with nil
                fail.raise(err)
            end
            ---@cast msg -nil fail.raise raised otherwise
            if msg.source then fail.raise('source not supported') end
            -- the whole line is the user's: what send would refuse of it
            -- is theirs to fix, and anything it refuses after is a fault
            local args = quote.arguments(msg)
            fail.call(send.check, ctx.net, msg.tags, msg.command, table.unpack(args))
            -- a label typed by hand is left for the user to follow in the
            -- console, as is everything without labeled-response
            local irc = HUB.state.nets[ctx.net].irc
            if msg.tags.label or not (irc and irc_model.has_labels(irc)) then
                send.send_tagged(ctx.net, msg.tags, msg.command, table.unpack(args))
                return
            end
            quote.labeled(ctx.net, msg)
        end,
        manual = {
            text = {
                'For what no command here does. The line is checked first, and refused when the server '
                    .. "couldn't read it as you mean it; /raw sends anything.",
                'As in IRC itself, put a : before a last argument that has spaces.',
                'On a server without labeled replies (labeled-response), the reply goes to the console view.',
            },
            examples = {
                {'/quote WHOIS alice alice', 'a command and its arguments'},
                {'/quote PRIVMSG alice :hello there', 'a last argument with spaces'},
            },
            see = {'raw', 'console', 'serverhelp'},
        },
    },
    {
        name = 'raw',
        spec = '$r',
        usage = 'line',
        group = 'connection',
        scope = 'net',
        help = 'Send a line exactly as typed',
        fn = function(ctx, text)
            fail.call(send.check_raw, ctx.net, text)
            send.raw(ctx.net, text)
        end,
        manual = {
            text = {
                'For testing a server. The line is not read as IRC, so a mistake in it goes out too, and '
                    .. 'the reply goes to the console view. Otherwise, use /quote.',
            },
            examples = {
                {'/raw WHOIS alice alice', 'one line'},
            },
            see = {'quote', 'console'},
        },
    },
    {
        name = 'nick',
        spec = '$g',
        usage = 'nick',
        group = 'connection',
        scope = 'net',
        help = 'Change nickname; offline, the one to connect with',
        fn = function(ctx, nick)
            own_nick.declare(ctx.net, nick)
        end,
    },
    {
        name = 'umode',
        spec = '$r',
        usage = 'modes',
        group = 'connection',
        scope = 'net',
        help = 'Change your user modes, e.g. +i-w',
        fn = function(ctx, args)
            local irc = send.need_irc(ctx.net)
            local parts = {}
            for word in args:gmatch '[^ ]+' do table.insert(parts, word) end
            send.send_typed(ctx.net, nil, 'MODE', irc.nick, table.unpack(parts))
        end,
    },
    {
        name = 'oper',
        spec = '$g?',
        usage = '[credential]',
        group = 'connection',
        scope = 'net',
        help = 'Become an operator with a configured credential; without one, the automatic ones',
        fn = function(ctx, name)
            send.need_irc(ctx.net) -- before a password is asked for
            local credentials = config.pick_credentials(HUB.state.nets[ctx.net].cfg.oper, name)
            task.spawn('oper', {net = ctx.net, owner = 'commands'}, oper.first, credentials)
        end,
        complete = credential_names 'oper',
    },
    {
        name = 'sasl',
        spec = '$g?',
        usage = '[credential]',
        group = 'connection',
        scope = 'net',
        help = 'Authenticate now with a configured SASL credential; without one, the automatic ones',
        fn = function(ctx, name)
            local irc = send.need_irc(ctx.net)
            local credentials = config.pick_credentials(HUB.state.nets[ctx.net].cfg.sasl, name)
            if not irc_model.has_sasl(irc) then
                fail.raise('SASL is not available')
            elseif sasl.running(ctx.net) then
                fail.raise('SASL is under way on ' .. ctx.net)
            end
            local opts <const> = {net = ctx.net, owner = 'commands'}
            if name then
                task.spawn('sasl', opts, sasl.authenticate, credentials[1])
            else
                task.spawn('sasl', opts, sasl.first, credentials)
            end
        end,
        complete = credential_names 'sasl',
    },
    {
        name = 'certs',
        spec = '',
        group = 'connection',
        scope = 'net',
        help = "Show the negotiated algorithms and certificates of the connection's TLS layers in the detail pane",
        fn = function(ctx)
            local report = certs.report(HUB.state.nets[ctx.net])
            local n = #report.layers
            if n == 0 then fail.raise('no TLS layer established') end
            log.add_detail(ctx.net, 'certs', {kind = 'certs', data = report},
                'certificates of %s', plural(n, 'TLS layer'))
            bus.emit('net.certs', {net = ctx.net, certs = report})
        end,
    },
    {
        name = 'dump',
        spec = '$r',
        usage = 'file',
        group = 'connection',
        complete = files.complete_file,
        scope = 'net',
        help = "Write the network's console to a file, as client and server lines",
        fn = function(ctx, filename)
            local lines = {}
            for msg in OrderedMap.reveach(HUB.state.nets[ctx.net].console) do
                table.insert(lines, (msg.source == '>>>' and 'C: ' or 'S: ') .. send.wire(msg) .. '\n')
            end
            local ok, err = files.replace(config.user_path(filename), table.concat(lines))
            if not ok then
                ---@cast err string files.replace gives a reason with false
                fail.raise(err)
            end
        end,
    },
    {
        name = 'spell',
        spec = '$g',
        usage = 'word',
        group = 'client',
        help = 'Check the spelling of a word',
        fn = function(_, word)
            if not spell.available() then
                fail.raise(spell.unavailable_reason())
            end
            if not spell.checkable(word) then
                log.add('spell', "%s can't be checked with this dictionary", word)
            elseif spell.check(word) then
                log.add('spell', '%s is spelled correctly', word)
            else
                local t = spell.suggest(word)
                log.add('spell', '%s: %s', word, t[1] and table.concat(t, ', ') or 'no suggestions')
            end
        end,
    },
    {
        name = 'spell_add',
        spec = '$g',
        usage = 'word',
        group = 'client',
        help = 'Add a word to your personal word list',
        fn = function(_, word)
            if not spell.available() then
                fail.raise(spell.unavailable_reason())
            end
            local ok, err = spell.add(word)
            if not ok then fail.raise(tostring(err)) end
            log.add('spell', 'added %s to %s', word, spell.personal_path())
        end,
    },
    {
        name = 'quit',
        spec = '',
        group = 'client',
        help = 'Close every connection and exit',
        fn = function()
            dispatch.route 'app.quit' ()
        end,
    },
}

return M
