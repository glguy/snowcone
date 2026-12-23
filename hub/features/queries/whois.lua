-- A WHOIS run as a network task: whois(t, nick, remote). The reply is
-- gathered into a hub.Whois, logged as one line that opens it, and
-- emitted as query.whois for the UI to show. OFTC hybrid's replies differ
-- in places: 275 for TLS, 320 for the real host, 307, 308 and 309 for
-- identified, admin and service, and no account.
--
-- An operator's "!nick" is an operspy WHOIS of nick: the server answers
-- for nick, listing the channels only operspy shows with a ! before
-- them, but ends with "!nick" (as it fails, for one without oper:spy).
-- A remote one goes to nick's server as WHOIS nick !nick.

local bus       <const> = require 'hub.runtime.bus'
local ip_org    <const> = require 'hub.features.queries.ip_org'
local irc_model <const> = require 'hub.net.irc'
local ircd      <const> = require 'hub.net.ircd'
local log       <const> = require 'hub.runtime.log'
local N         <const> = require 'hub.lib.numerics'
local NH        <const> = require 'hub.lib.numerics_hybrid'
local plural    <const> = require 'hub.lib.plural'
local shown_address <const> = require 'hub.lib.shown_address'

--- A WHOIS reply. Text is as the server sent it.
---@class hub.Whois
---@field nick string
---@field user string|nil
---@field host string|nil
---@field gecos string|nil
---@field server string|nil
---@field server_info string|nil
---@field account string|nil
---@field away string|nil
---@field operator string|nil the oper block's name
---@field oper_text string|nil RPL_WHOISOPERATOR's text when it names no oper block, as for a service
---@field privset string|nil
---@field helpop boolean
---@field bot boolean
---@field secure boolean
---@field cipher string|nil the TLS cipher, when the server shows it
---@field certfp string|nil
---@field mask string|nil the real host, for an operator asking
---@field ip string|nil
---@field asn integer|nil
---@field org string|nil
---@field channels string[] with their status prefixes
---@field specials string[]
---@field idle integer|nil seconds idle when the reply came
---@field signon integer|nil epoch seconds
---@field at integer epoch seconds when the reply came
---@field operspy boolean asked as !nick; channels only operspy shows start with !
---@field task integer the id of the task that asked

return function(t, nick, remote)
    local target = nick:match '^!(.+)$'
    local operspy = target ~= nil
    target = target or nick

    ---@type hub.Whois
    local w = {nick = target, channels = {}, specials = {}, helpop = false, bot = false, secure = false,
        at = os.time(), operspy = operspy, task = t.id}

    local function fail(fmt, ...)
        t:log('whois', fmt, ...)
    end

    local handlers <const> = {
        [N.RPL_WHOISUSER] = function(msg)
            w.nick, w.user, w.host, w.gecos = msg[2], msg[3], msg[4], msg[6]
        end,
        [N.RPL_WHOISCHANNELS] = function(msg)
            for channel in (msg[3] or ''):gmatch '[^ ]+' do
                table.insert(w.channels, channel)
            end
        end,
        [N.RPL_WHOISSERVER] = function(msg) w.server, w.server_info = msg[3], msg[4] end,
        [N.RPL_AWAY] = function(msg) w.away = msg[3] end,
        [N.RPL_WHOISOPERATOR] = function(msg)
            local text = msg[3] or ''
            w.operator, w.privset = text:match '^is opered as ([^ ]+), privset ([^ ]+)$'
            if not w.operator then
                w.operator = text:match '^is opered as ([^ ]+)$'
            end
            if not w.operator then
                w.oper_text = text
            end
        end,
        [N.RPL_WHOISSECURE] = function(msg)
            w.secure = true
            w.cipher = (msg[3] or ''):match '%[([^]]*)%]$'
        end,
        [N.RPL_WHOISCERTFP] = function(msg)
            w.certfp = (msg[3] or ''):match '^has client certificate fingerprint ([^ ]+)$'
        end,
        -- "<client> <nick> :is connecting from *@<host> <address>", where
        -- 255.255.255.255 hides the address
        [N.RPL_WHOISHOST] = function(msg)
            local mask, ip = (msg[3] or ''):match '^is connecting from ([^ ]+) ([^ ]+)$'
            w.mask, w.ip = mask, shown_address(ip)
        end,
        -- "<client> <nick> <address> :actually using host", where a spoofed
        -- client's address is 0
        [N.RPL_WHOISACTUALLY] = function(msg) w.mask, w.ip = '*', shown_address(msg[3]) end,
        [N.RPL_WHOISSPECIAL] = function(msg) table.insert(w.specials, msg[3]) end,
        [N.RPL_WHOISIDLE] = function(msg)
            w.idle, w.signon = math.tointeger(tonumber(msg[3])), math.tointeger(tonumber(msg[4]))
        end,
        [N.RPL_WHOISLOGGEDIN] = function(msg) w.account = msg[3] end,
        [N.RPL_WHOISHELPOP] = function() w.helpop = true end,
        [N.RPL_WHOISBOT] = function() w.bot = true end,
        [N.RPL_ENDOFWHOIS] = function()
            if w.ip then
                w.org, w.asn = ip_org.lookup(w.ip)
            end
            local notes = {}
            if w.operspy then table.insert(notes, 'operspy') end
            if w.account then table.insert(notes, 'account ' .. w.account) end
            if w.operator then table.insert(notes, 'oper ' .. w.operator)
            elseif w.oper_text then table.insert(notes, w.oper_text) end
            table.insert(notes, plural(#w.channels, 'channel'))
            if w.away then table.insert(notes, 'away') end
            if w.bot then table.insert(notes, 'bot') end
            log.add_detail(t.net, 'whois', {kind = 'whois', data = w}, '%s!%s@%s %s',
                w.nick, w.user or '?', w.host or '?', table.concat(notes, ', '))
            bus.emit('query.whois', {net = t.net, whois = w})
            return true
        end,
        [N.ERR_NOSUCHSERVER] = function() fail 'whois failed: no such server' return true end,
        [N.ERR_NONICKNAMEGIVEN] = function() fail 'whois failed: no nickname given' return true end,
        [N.ERR_NOSUCHNICK] = function() fail 'whois failed: no such nickname' return true end,
    }

    if ircd.hybrid(t.net) then
        local function special(msg) table.insert(w.specials, msg[3]) end
        handlers[N.RPL_WHOISSPECIAL] = nil
        handlers[N.RPL_WHOISSECURE] = nil
        handlers[NH.RPL_WHOISSSL] = function() w.secure = true end
        handlers[NH.RPL_WHOISNICKSERVREG] = special
        handlers[NH.RPL_WHOISADMIN] = special
        handlers[NH.RPL_WHOISSERVICE] = special
        -- "<client> <nick> :is really (<user>@<host>)", to operators
        handlers[NH.RPL_WHOISREAL] = function(msg)
            w.mask = (msg[3] or ''):match '^is really %((.*)%)$'
        end
        -- "<client> <nick> <address> :actually using host", where
        -- 255.255.255.255 hides it
        handlers[N.RPL_WHOISACTUALLY] = function(msg)
            local ip = shown_address(msg[3])
            if ip then
                w.mask, w.ip = w.mask or '*', ip
            end
        end
    end

    local commands = {}
    for k in pairs(handlers) do commands[k] = true end
    commands[N.RPL_LOAD2HI] = true -- a remote WHOIS refused

    local replies
    if remote then
        replies = t:request(commands, 30000, 'WHOIS', target, nick)
    else
        replies = t:request(commands, 30000, 'WHOIS', nick)
    end

    local irc = HUB.state.nets[t.net].irc
    ---@cast irc -nil the WHOIS went out, so the network is connected
    -- the replies name the target, but an operspy WHOIS ends with !nick
    local key, spy_key = irc_model.fold(irc, target), irc_model.fold(irc, nick)
    for msg in replies do
        -- "<client> <command> :Server load is temporarily too heavy..."
        if msg.command == N.RPL_LOAD2HI then
            if msg[2] == 'WHOIS' then
                return fail('whois %s failed: %s', nick, msg[3] or 'try again later')
            end
        elseif msg[2] then
            local name = irc_model.fold(irc, msg[2])
            if (name == key or name == spy_key) and handlers[msg.command](msg) then
                return
            end
        end
    end
    fail('whois %s: no reply', nick)
end
