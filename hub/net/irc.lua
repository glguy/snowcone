-- The protocol model of one IRC connection, as plain records and
-- functions.
--
-- The model is a field of the network record, state.nets[id].irc, and
-- exists while a connection does. Nick and channel keys are folded with the
-- network's casemapping, which ISUPPORT CASEMAPPING selects.
--
-- A user is in irc.users exactly while they are in view: a member of a
-- channel we are in, or online by MONITOR. A record starts when they come
-- into view and is removed when they leave it, so nothing it holds
-- outlives the time we could have heard about it. Only the functions here
-- add or remove members, monitor entries and users.
--
-- A user's away state is kept only while the server tells us of its
-- changes (live, below); otherwise it is unknown.

local bus     <const> = require 'hub.runtime.bus'
local casemap <const> = require 'hub.lib.casemap'
local message_text <const> = require 'hub.lib.message_text'

local M = {}

-- Capabilities requested by default; a network's
-- `registration.capabilities` adds names, or removes them with a leading
-- -. draft/event-playback is left out on purpose: it replays joins and
-- parts along with chat.
M.caps_supported = {
    'account-notify',
    'account-tag',
    'away-notify',
    'batch',
    'cap-notify',
    'chghost',
    'draft/chathistory',
    'echo-message',
    'extended-join',
    'extended-monitor',
    'invite-notify',
    'labeled-response',
    'message-tags',
    'multi-prefix',
    'sasl',
    'server-time',
    'setname',
    'soju.im/bouncer-networks',
    'soju.im/bouncer-networks-notify',
    'solanum.chat/identify-msg',
    'solanum.chat/oper',
    'solanum.chat/realhost',
}

--- Capabilities used only with others: an echo of our own message is
--- matched to it by its label (features/chat), so echo-message without
--- labeled-response would show every message twice.
M.caps_required = {
    ['echo-message'] = {'labeled-response', 'batch'},
}

--- Whether a capability's requirements are enabled or in `request`, a set
--- of names about to be requested.
---@param irc hub.Irc
---@param cap string
---@param request table<string, true>|nil
---@return boolean
function M.cap_satisfied(irc, cap, request)
    for _, need in ipairs(M.caps_required[cap] or {}) do
        if not (irc.caps_enabled[need] or request and request[need]) then
            return false
        end
    end
    return true
end

--- Whether requests can carry labels that their replies repeat.
---@param irc hub.Irc
---@return boolean
function M.has_labels(irc)
    return irc.caps_enabled['labeled-response'] and irc.caps_enabled.batch or false
end

--- The network takes a client-only tag, named without its +: message-tags
--- is enabled and ISUPPORT CLIENTTAGDENY doesn't block it. The deny list
--- names tags, * for all of them, and -name for an exception to *.
---@param irc hub.Irc
---@param name string
---@return boolean
function M.client_tag_allowed(irc, name)
    if not irc.caps_enabled['message-tags'] then return false end
    local deny = irc.isupport.CLIENTTAGDENY
    if type(deny) ~= 'string' then return true end
    local all, denied, exempt = false, false, false
    for item in deny:gmatch '[^,]+' do
        if item == '*' then
            all = true
        elseif item == name then
            denied = true
        elseif item == '-' .. name then
            exempt = true
        end
    end
    return not (denied or all and not exempt)
end

-- Channel name sigils until ISUPPORT CHANTYPES says otherwise
local default_chantypes <const> = '&#'
local default_statusmsg <const> = '@+'

--- A network's model; nil for one without a connection, or no network.
---@param net string|nil
---@return hub.Irc|nil
function M.of(net)
    local rec = net and HUB.state.nets[net]
    return rec and rec.irc
end

---@return hub.Irc # a new model for a connection that hasn't registered
function M.new()
    ---@class hub.Irc
    ---@field nick string|nil ours, once registered
    ---@field userhost string|nil ours, user@host, once a message has shown it
    ---@field caps_wanted table<string, true>
    ---@field caps_enabled table<string, true>
    ---@field caps_available table<string, string|true> value, or true without one
    ---@field isupport table<string, string|true>
    ---@field batches table<string, hub.Batch> open batches by name
    ---@field channels table<string, hub.Channel> joined ones, by folded name
    ---@field observed table<string, hub.Channel>|nil snapshots of channels
    --- we aren't in, by folded name; made by the first observe_channel
    ---@field users table<string, hub.User> by folded nick, those in view
    ---@field away string|true|false|nil ours, as for hub.User
    ---@field mode table<string, true> our user modes
    ---@field account string|nil ours, once logged in
    ---@field oper boolean|nil
    ---@field snomask string|nil
    ---@field recover_nick string|nil nick to take back when it frees up, as given
    --- (net/reclaim.lua)
    ---@field reclaim hub.Reclaim|nil the reclaiming of recover_nick
    ---@field nicks_sent string[]|nil nicks we sent NICK for that haven't
    --- come back, oldest first, as sent
    ---@field sasl_task integer|nil the task whose SASL exchange is under way
    ---@field sasl_credentials table|nil the credentials registration chose
    ---@field partial_mode_list table<string, hub.ListEntry>|nil a list mode
    --- being received
    ---@field sasl_mechs table<string, true>|nil
    ---@field monitor table<string, {user: hub.User|nil}>|nil by folded nick:
    --- the presence of each nick on our MONITOR list
    ---@field monitor_wants table<string, hub.MonitorWant>|nil by folded
    --- nick: why we watch each nick, and what the server said (net/monitor.lua)
    ---@field max_chat_history integer|nil
    ---@field invex string|nil
    ---@field excepts string|nil
    ---@field bouncer_networks table<string, table<string, string>>|nil by netid
    ---@field label_next integer|nil the number of the last label sent on this connection
    ---@field prefixes string membership prefixes, highest first (PREFIX)
    ---@field error string|nil the text of the server's ERROR, closing the link
    ---@field banned string|nil the text of a 465, the server refusing us
    ---@field welcomed true|nil once RPL_WELCOME came: the nick is the server's
    local irc = {
        kind = 'Irc',
        casemapping = 'rfc1459',

        caps_wanted = {},
        caps_enabled = {},
        caps_available = {},
        sasl_mechs = nil, -- set of names, nil when unknown

        isupport = {},
        batches = {},
        channels = {},
        mode = {},
        users = {},

        linelen = 512, -- updated by ISUPPORT
        chantypes = default_chantypes, -- updated by ISUPPORT
        monitor = nil, -- [folded nick] = {user = user or nil}, when MONITOR is supported
        max_chat_history = nil,

        statusmsg = default_statusmsg,
        prefix_to_mode = {['@'] = 'o', ['+'] = 'v'},
        mode_to_prefix = {o = '@', v = '+'},
        prefixes = '@+', -- highest first, from PREFIX
        modes_A = '', -- Modes that add or remove an address to or from a list.
        modes_B = '', -- Modes that change a setting on a channel. Arg always set
        modes_C = '', -- Modes that change a setting on a channel. Arg when set
        modes_D = '', -- Modes that change a setting on a channel. Arg never
    }
    for _, cap in ipairs(M.caps_supported) do
        irc.caps_wanted[cap] = true
    end
    return irc
end

---@class hub.User
---@field nick string
---@field away string|true|false|nil away with this message, or with none
--- (true); here (false); unknown (nil)

---@class hub.Channel
---@field name string
---@field members table<string, hub.Member> by folded nick
---@field list_modes table<string, table<string, hub.ListEntry>> by mode, then mask
---@field modes table<string, string|true>|nil from RPL_CHANNELMODEIS: the
--- argument, or true without one
---@field topic string|nil nil when not fetched, empty when there is none
---@field topic_who string|nil who set the topic
---@field topic_time number|nil when, epoch seconds
---@field creationtime number|nil
---@field fetched table<string, number>|nil a snapshot's: when its replies
--- came, epoch seconds, by 'topic', 'modes' or a list mode's letter

---@class hub.Member
---@field user hub.User
---@field modes table<string, true> prefix modes, like o and v

---@class hub.ListEntry
---@field who string|nil who set it
---@field ts string|nil when, as the server sent it

--- Fold a nick or channel name with the network's casemapping.
---@param irc hub.Irc
---@param name string
---@return string
function M.fold(irc, name)
    return casemap.fold(irc.casemapping, name)
end

-- ISUPPORT ===========================================================

local isupport_logic = {}

function isupport_logic.CASEMAPPING(irc, arg)
    if casemap.mappings[arg] then
        irc.casemapping = arg
    else
        irc.casemapping = 'rfc1459'
    end
end

function isupport_logic.CHANTYPES(irc, arg)
    irc.chantypes = arg or default_chantypes
end

function isupport_logic.LINELEN(irc, arg)
    irc.linelen = math.tointeger(arg) or 512
end

function isupport_logic.STATUSMSG(irc, arg)
    irc.statusmsg = arg or ''
end

function isupport_logic.MONITOR(irc, arg)
    if arg then
        irc.monitor = irc.monitor or {}
    elseif irc.monitor then
        local old = irc.monitor
        irc.monitor = nil
        irc.monitor_wants = nil
        for key in pairs(old) do
            M.settle(irc, key)
        end
    end
end

function isupport_logic.INVEX(irc, arg)
    if arg == true then arg = 'I' end
    irc.invex = arg
end

function isupport_logic.EXCEPTS(irc, arg)
    if arg == true then arg = 'e' end
    irc.excepts = arg
end

function isupport_logic.PREFIX(irc, arg)
    local prefix_to_mode, mode_to_prefix = {}, {}
    local modes, prefixes = (arg or ''):match '^%((.*)%)(.*)$'
    -- each mode needs its prefix; a lopsided PREFIX is taken as none
    if not (modes and prefixes and #modes == #prefixes) then
        modes, prefixes = '', ''
    end
    for i = 1, #modes do
        local prefix, mode = prefixes:sub(i, i), modes:sub(i, i)
        prefix_to_mode[prefix] = mode
        mode_to_prefix[mode] = prefix
    end
    irc.prefix_to_mode = prefix_to_mode
    irc.mode_to_prefix = mode_to_prefix
    irc.prefixes = prefixes
end

function isupport_logic.CHANMODES(irc, arg)
    local a, b, c, d = (arg or ''):match '^([^,]*),([^,]*),([^,]*),([^,]*)'
    irc.modes_A, irc.modes_B, irc.modes_C, irc.modes_D = a or '', b or '', c or '', d or ''
end

function isupport_logic.CHATHISTORY(irc, arg)
    local n = tonumber(arg)
    -- 0 indicates "no limit"
    if n ~= nil and n > 0 then
        irc.max_chat_history = n
    else
        irc.max_chat_history = nil
    end
end

-- Tokens whose logic tells a bare token (true) from a value; the rest
-- take a bare token as an empty value
local flag_tokens <const> = {MONITOR = true, INVEX = true, EXCEPTS = true}

--- The tokens of an RPL_ISUPPORT, each {key, value}: the value true for
--- a token without one, nil for one removed (-KEY), and its \xHH escapes
--- undone.
---@param msg hub.Message
---@return {[1]: string, [2]: string|true|nil}[]
function M.isupport_tokens(msg)
    local tokens = {}
    for i = 2, #msg - 1 do
        local minus, key, equals, val = msg[i]:match '^(%-?)([^=]+)(=?)(.*)$'
        if key then
            if minus == '-' then
                val = nil
            elseif equals == '' then
                val = true
            else
                val = val:gsub('\\x(%x%x)', function(h) return string.char(tonumber(h, 16)) end)
            end
            table.insert(tokens, {key, val})
        end
    end
    return tokens
end

-- What the values of the tokens the model reads must look like: mode
-- letters, and punctuation for prefixes and channel types. An empty
-- value is no value, which each takes.
local isupport_formats <const> = {
    PREFIX = function(v)
        local modes, prefixes = v:match '^%((%a*)%)(%p*)$'
        return modes ~= nil and #modes == #prefixes
    end,
    -- four groups at least; more are allowed, and ignored
    CHANMODES = function(v)
        local _, commas = v:gsub(',', '')
        return v:find '^[%a,]*$' ~= nil and commas >= 3
    end,
    CHANTYPES = function(v) return v:find '^%p*$' ~= nil end,
    STATUSMSG = function(v) return v:find '^%p*$' ~= nil end,
    LINELEN = function(v)
        local n = v:find '^%d+$' and math.tointeger(tonumber(v))
        return n ~= nil and n > 0
    end,
}

--- Why an ISUPPORT token's value is malformed, or nil when it isn't, or
--- the model doesn't read it.
---@param key string
---@param val string|true|nil
---@return string|nil
function M.isupport_error(key, val)
    local format = isupport_formats[key]
    if not format or val == nil or val == true or val == '' then return nil end
    if not format(val) then
        return string.format('malformed ISUPPORT %s=%s', key, val)
    end
end

--- Record an ISUPPORT token; val is nil when removed, true without a value.
---@param net string
---@param irc hub.Irc
---@param key string
---@param val string|true|nil
function M.set_isupport(net, irc, key, val)
    irc.isupport[key] = val
    local f = isupport_logic[key]
    if f then
        if val == true and not flag_tokens[key] then
            f(irc, '')
        else
            f(irc, val)
        end
    end
    bus.emit('irc.isupport', {net = net, key = key, value = val})
end

-- Users, channels, monitor ===========================================

-- Days from 1970-01-01 to a date of the proleptic Gregorian calendar
local function days_from_civil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = y // 400
    local yoe = y - era * 400
    local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468
end

--- Whether a message's source is bare: there is one, and it has neither
--- ! nor @. That is a server's, or a user's on a command only a user
--- sends; a user's is otherwise nick!user@host.
---@param source string|nil
---@return boolean
function M.bare_source(source)
    return source ~= nil and not source:find '[!@]'
end

--- When a message happened, epoch seconds: its server-time tag
--- (YYYY-MM-DDThh:mm:ss[.sss]Z), else now.
---@param msg {tags: table<string, string>|nil}
---@return integer
function M.message_time(msg)
    local tag = msg.tags and msg.tags.time
    local y, mo, d, h, mi, sec = (type(tag) == 'string' and tag or '')
        :match '^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)%.?%d*Z$'
    if not y then return os.time() end
    y, mo, d = math.tointeger(tonumber(y)), math.tointeger(tonumber(mo)), math.tointeger(tonumber(d))
    if mo < 1 or mo > 12 or d < 1 or d > 31 then return os.time() end
    return days_from_civil(y, mo, d) * 86400
        + math.tointeger(tonumber(h)) * 3600 + math.tointeger(tonumber(mi)) * 60 + math.tointeger(tonumber(sec))
end

--- Keep our user@host when a message comes from us.
---@param irc hub.Irc
---@param msg hub.Message
function M.note_userhost(irc, msg)
    if msg.user and msg.host and M.is_me(irc, msg.nick) then
        irc.userhost = msg.user .. '@' .. msg.host
    end
end

--- Bytes of text a PRIVMSG or NOTICE can carry and still reach others
--- whole. The server relays it as `:nick!user@host COMMAND target :text`,
--- which has to fit in a line, and cuts what doesn't. Until a message has
--- shown our user@host, it is taken to be as long as it may be.
---@param irc hub.Irc
---@param command string
---@param target string
---@return integer # negative when not even an empty text fits
function M.text_room(irc, command, target)
    local userhost = irc.userhost and #irc.userhost
        or (tonumber(irc.isupport.USERLEN) or 10) + 1 + (tonumber(irc.isupport.HOSTLEN) or 63)
    local relayed = string.format(':%s! %s %s :\r\n', irc.nick or '', command, target)
    return irc.linelen - #relayed - userhost
end

-- Unanswered NICKs kept, at most: a refused one is never answered by a
-- NICK of ours
local max_nicks_sent <const> = 8

--- A nick as the server takes it: servers cut a longer one to NICKLEN
--- bytes rather than refuse it.
---@param irc hub.Irc
---@param nick string
---@return string
function M.cut_nick(irc, nick)
    local len = math.tointeger(tonumber(irc.isupport.NICKLEN))
    if len and len > 0 and #nick > len then
        return nick:sub(1, len)
    end
    return nick
end

--- Note a NICK we sent, so that our nick changing to it is known to be
--- our doing.
---@param irc hub.Irc
---@param nick string
function M.note_nick_sent(irc, nick)
    local sent = irc.nicks_sent or {}
    irc.nicks_sent = sent
    table.insert(sent, nick)
    if #sent > max_nicks_sent then table.remove(sent, 1) end
end

--- Our nick changed to nick: whether we asked for it. The NICK it
--- answers is forgotten, with those sent before it, which the server
--- answered first.
---@param irc hub.Irc
---@param nick string
---@return boolean
function M.take_nick_sent(irc, nick)
    local sent = irc.nicks_sent or {}
    local key = M.fold(irc, nick)
    for i = #sent, 1, -1 do
        if M.fold(irc, M.cut_nick(irc, sent[i])) == key then
            table.move(sent, i + 1, #sent + i, 1)
            return true
        end
    end
    return false
end

--- The record of a user in view, or nil.
---@param irc hub.Irc
---@param nick string
---@return hub.User|nil
function M.find_user(irc, nick)
    return irc.users[M.fold(irc, nick)]
end

-- The record for a nick coming into view, made when missing; a new one
-- knows nothing of the user, except ours, which knows our away state
---@return hub.User user
---@return boolean created
local function enter_view(irc, nick)
    local key = M.fold(irc, nick)
    local user = irc.users[key]
    if user then return user, false end
    user = {nick = nick}
    if M.is_me(irc, nick) then user.away = irc.away end
    irc.users[key] = user
    return user, true
end

-- Whether the user is in a channel we are in
local function in_channel(irc, key)
    for _, channel in pairs(irc.channels) do
        if channel.members[key] then return true end
    end
    return false
end

-- Whether MONITOR reports the user online
local function monitored(irc, key)
    local entry = irc.monitor and irc.monitor[key]
    return entry ~= nil and entry.user ~= nil
end

--- Whether the server tells us when a user goes away or comes back:
--- away-notify covers the channels we share, and extended-monitor
--- extends it to the nicks we monitor. Our own state comes from replies
--- to our AWAY, so it is always live.
---@param irc hub.Irc
---@param nick string
---@return boolean
function M.away_live(irc, nick)
    if M.is_me(irc, nick) then return true end
    if not irc.caps_enabled['away-notify'] then return false end
    local key = M.fold(irc, nick)
    return in_channel(irc, key)
        or irc.caps_enabled['extended-monitor'] ~= nil and monitored(irc, key)
end

--- After a change in what keeps a user in view: remove them once nothing
--- does, and forget their away state once it is no longer live.
---@param irc hub.Irc
---@param key string folded nick
function M.settle(irc, key)
    local user = irc.users[key]
    if not user then return end
    if not (in_channel(irc, key) or monitored(irc, key)) then
        irc.users[key] = nil
    elseif not M.away_live(irc, user.nick) then
        user.away = nil
    end
end

--- Forget the away state of every user whose state is no longer live,
--- as when away-notify or extended-monitor goes away.
---@param irc hub.Irc
function M.settle_all(irc)
    for key in pairs(irc.users) do
        M.settle(irc, key)
    end
end

--- Set a user's away state, when they are in view and it is live; ours
--- is kept even when we are in no channel.
---@param irc hub.Irc
---@param nick string
---@param away string|true|false
function M.set_away(irc, nick, away)
    if M.is_me(irc, nick) then irc.away = away end
    local user = M.find_user(irc, nick)
    if user and M.away_live(irc, nick) then
        user.away = away
    end
end

--- A nick is ours, compared with the network's casemapping (a server may
--- echo our nick in another case than we sent it).
---@param irc hub.Irc
---@param nick string|nil
---@return boolean
function M.is_me(irc, nick)
    return nick ~= nil and irc.nick ~= nil and M.fold(irc, nick) == M.fold(irc, irc.nick)
end

---@param irc hub.Irc
---@param name string
---@return hub.Channel|nil
function M.get_channel(irc, name)
    return irc.channels[M.fold(irc, name)]
end

---@param name string
---@return hub.Channel
function M.new_channel(name)
    return {name = name, members = {}, list_modes = {}}
end

--- A snapshot of a channel we aren't in. No broadcasts reach us there, so
--- it holds only what we asked for, as of when we asked; it has no members.
---@param irc hub.Irc
---@param name string
---@return hub.Channel|nil
function M.observed_channel(irc, name)
    return irc.observed and irc.observed[M.fold(irc, name)]
end

--- The channel's record: the joined one, else its snapshot. For metadata;
--- whether we are in a channel is get_channel's to say.
---@param irc hub.Irc
---@param name string
---@return hub.Channel|nil
function M.known_channel(irc, name)
    return M.get_channel(irc, name) or M.observed_channel(irc, name)
end

--- The snapshot of a channel we aren't in, made when missing.
---@param irc hub.Irc
---@param name string
---@return hub.Channel
function M.observe_channel(irc, name)
    local observed = irc.observed or {}
    irc.observed = observed
    local key = M.fold(irc, name)
    local channel = observed[key]
    if not channel then
        channel = M.new_channel(name)
        channel.fetched = {}
        observed[key] = channel
    end
    return channel
end

---@param irc hub.Irc
---@param name string
function M.forget_observed(irc, name)
    if irc.observed then
        irc.observed[M.fold(irc, name)] = nil
    end
end

--- Note that a snapshot's part just came from the server; joined channels
--- are live and keep no such times.
---@param channel hub.Channel
---@param what string 'topic', 'modes' or a list mode's letter
function M.note_fetched(channel, what)
    if channel.fetched then
        channel.fetched[what] = os.time()
    end
end

--- One letter of a modestring, as the network's modes read it.
---@class hub.ModeChange
---@field sign '+'|'-'
---@field flag string
---@field at integer the letter's place in the modestring
---@field kind 'prefix'|'A'|'B'|'C'|'D'|nil by PREFIX, else CHANMODES' type; nil for a letter the network doesn't have
---@field takes boolean|nil it takes an argument: a prefix, A or B mode always, a C mode when set; nil when kind is
---@field arg string|nil the argument it took, when args were given

-- A channel mode letter's kind, by PREFIX and then CHANMODES
local function mode_kind(irc, flag)
    if irc.mode_to_prefix[flag] then return 'prefix' end
    for _, kind in ipairs {'A', 'B', 'C', 'D'} do
        if irc['modes_' .. kind]:find(flag, 1, true) then return kind end
    end
end

--- The changes a channel's modestring makes, in order, by the network's
--- PREFIX and CHANMODES. A change with no sign before it sets. Each that
--- takes an argument takes the next of args from first on, while there
--- are any; a letter the network doesn't have takes none. Without irc, as
--- for user modes, no letter has a kind or takes an argument.
---@param irc hub.Irc|nil
---@param modestring string
---@param args string[]|nil
---@param first integer|nil where the arguments start in args (default 1)
---@return hub.ModeChange[]
function M.mode_changes(irc, modestring, args, first)
    local changes, sign, cursor = {}, '+', first or 1
    for at = 1, #modestring do
        local flag = modestring:sub(at, at)
        if flag == '+' or flag == '-' then
            sign = flag
        else
            local kind = irc and mode_kind(irc, flag)
            local takes
            if kind == 'prefix' or kind == 'A' or kind == 'B' then
                takes = true
            elseif kind == 'C' then
                takes = sign == '+'
            elseif kind == 'D' then
                takes = false
            end
            local arg
            if takes and args then
                arg = args[cursor]
                cursor = cursor + 1
            end
            table.insert(changes, {sign = sign, flag = flag, at = at, kind = kind, takes = takes, arg = arg})
        end
    end
    return changes
end

---@param user hub.User
---@param modes table<string, true>|nil
---@return hub.Member
function M.new_member(user, modes)
    return {user = user, modes = modes or {}}
end

--- A member's highest prefix mode, by PREFIX order, and its rank: the
--- prefix's place in PREFIX, past them all ('' for the prefix) for none.
---@param irc hub.Irc
---@param member hub.Member
---@return string prefix
---@return integer rank
function M.member_prefix(irc, member)
    for i = 1, #irc.prefixes do
        local p = irc.prefixes:sub(i, i)
        if member.modes[irc.prefix_to_mode[p]] then return p, i end
    end
    return '', #irc.prefixes + 1
end

---@param irc hub.Irc
---@param channel hub.Channel
---@param nick string
---@return hub.Member|nil
function M.get_member(irc, channel, nick)
    return channel.members[M.fold(irc, nick)]
end

--- Start a channel we just joined, in place of any record of it.
---@param irc hub.Irc
---@param name string
---@return hub.Channel
function M.join_channel(irc, name)
    M.drop_channel(irc, name)
    local channel = M.new_channel(name)
    irc.channels[M.fold(irc, name)] = channel
    M.forget_observed(irc, name)
    return channel
end

--- Leave a channel: its members leave our view unless something else
--- keeps them in it.
---@param irc hub.Irc
---@param name string
function M.drop_channel(irc, name)
    local key = M.fold(irc, name)
    local channel = irc.channels[key]
    if not channel then return end
    irc.channels[key] = nil
    for member_key in pairs(channel.members) do
        M.settle(irc, member_key)
    end
end

--- Add or replace a member of a channel we are in. A user coming into
--- view by a JOIN with away-notify is known to be here: the server sends
--- AWAY next when they are away. Members from NAMES start unknown.
---@param irc hub.Irc
---@param channel hub.Channel
---@param nick string
---@param modes table<string, true>|nil
---@param joined boolean|nil the member is joining now
---@return hub.Member
function M.add_member(irc, channel, nick, modes, joined)
    local was_live = M.away_live(irc, nick)
    local user = enter_view(irc, nick)
    local member = M.new_member(user, modes)
    channel.members[M.fold(irc, nick)] = member
    if joined and not was_live and M.away_live(irc, nick) then
        user.away = false
    end
    return member
end

---@param irc hub.Irc
---@param channel hub.Channel
---@param nick string
function M.remove_member(irc, channel, nick)
    local key = M.fold(irc, nick)
    channel.members[key] = nil
    M.settle(irc, key)
end

--- A user quit: out of every channel, and offline on MONITOR.
---@param irc hub.Irc
---@param nick string
function M.remove_user(irc, nick)
    local key = M.fold(irc, nick)
    for _, channel in pairs(irc.channels) do
        channel.members[key] = nil
    end
    if irc.monitor and irc.monitor[key] then
        irc.monitor[key] = {}
    end
    irc.users[key] = nil
end

--- A user changed nick: the record moves to the new key in irc.users and
--- in each channel. MONITOR follows nicks, not users, and reports each
--- one by itself.
---@param irc hub.Irc
---@param oldnick string
---@param newnick string
function M.rename_user(irc, oldnick, newnick)
    local oldkey = M.fold(irc, oldnick)
    local newkey = M.fold(irc, newnick)
    local user = irc.users[oldkey]
    if not user then return end
    user.nick = newnick
    if oldkey == newkey then return end
    irc.users[oldkey] = nil
    irc.users[newkey] = user
    for _, channel in pairs(irc.channels) do
        local member = channel.members[oldkey]
        if member then
            channel.members[oldkey] = nil
            channel.members[newkey] = member
        end
    end
end

--- Commands sent to a channel by their first argument (past a STATUSMSG
--- prefix), whose messages keep the sender's prefix modes there
--- (net/handlers.lua).
M.channel_commands = {
    PRIVMSG = true, NOTICE = true, TOPIC = true, KICK = true, MODE = true, PART = true,
}

--- The channel a message was sent to, when it is one of the
--- channel_commands sent to a channel; nil otherwise.
---@param irc hub.Irc
---@param msg hub.Message
---@return string|nil
function M.sent_to_channel(irc, msg)
    if not (M.channel_commands[msg.command] and msg[1]) then return nil end
    local _, target = M.split_statusmsg(irc, msg[1])
    if M.is_channel_name(irc, target) then return target end
end

--- A copy of a nick's prefix modes in a channel, to keep with something
--- it did; nil when we aren't in the channel or it isn't a member.
---@param irc hub.Irc
---@param name string channel name
---@param nick string
---@return table<string, true>|nil
function M.member_modes(irc, name, nick)
    local channel = M.get_channel(irc, name)
    local member = channel and M.get_member(irc, channel, nick)
    if not member then return nil end
    local modes = {}
    for mode in pairs(member.modes) do modes[mode] = true end
    return modes
end

--- Whether a name is a channel's, by the connection's CHANTYPES; by the
--- default sigils without a connection.
---@param irc hub.Irc|nil
---@param name string
---@return boolean
function M.is_channel_name(irc, name)
    local chantypes = irc and irc.chantypes or default_chantypes
    local sigil = name:sub(1, 1)
    return sigil ~= '' and string.find(chantypes, sigil, 1, true) ~= nil
end

---@param irc hub.Irc
---@return boolean
function M.has_monitor(irc)
    return irc.monitor ~= nil
end

---@param irc hub.Irc
---@param nick string
---@return {user: hub.User|nil}|nil
function M.get_monitor(irc, nick)
    return irc.monitor and irc.monitor[M.fold(irc, nick)]
end

--- Track a monitored nick; online links its user record, bringing it
--- into view.
---@param irc hub.Irc
---@param nick string
---@param online boolean
function M.add_monitor(irc, nick, online)
    local key = M.fold(irc, nick)
    if online then
        irc.monitor[key] = {user = (enter_view(irc, nick))}
    else
        irc.monitor[key] = {}
        M.settle(irc, key)
    end
end

---@param irc hub.Irc
---@param nick string
function M.del_monitor(irc, nick)
    if irc.monitor then
        local key = M.fold(irc, nick)
        irc.monitor[key] = nil
        M.settle(irc, key)
    end
end

--- A target's STATUSMSG prefix, nil without one, and the name after it.
--- A prefix is only before a channel's name, and the target is tried as a
--- name before each character comes off: '+' can be both a STATUSMSG
--- prefix and a channel type.
---@param irc hub.Irc|nil the defaults without one
---@param target string
---@return string|nil prefix
---@return string target
function M.split_statusmsg(irc, target)
    local statusmsg = irc and irc.statusmsg or default_statusmsg
    local at = 1
    while not M.is_channel_name(irc, target:sub(at)) do
        local c = target:sub(at, at)
        if c == '' or not statusmsg:find(c, 1, true) then return nil, target end
        at = at + 1
    end
    if at == 1 then return nil, target end
    return target:sub(1, at - 1), target:sub(at)
end

--- Record the STATUSMSG prefix of a PRIVMSG or NOTICE's target on the
--- message, while the connection can tell what is one. A list of targets
--- has none of its own.
---@param irc hub.Irc|nil
---@param msg hub.Message
function M.note_statusmsg(irc, msg)
    if irc and message_text.is_chat(msg.command) and msg[1] and not msg[1]:find(',', 1, true) then
        msg.statusmsg = M.split_statusmsg(irc, msg[1])
    end
end

--- The name a target's buffer goes by: a nick addressed at its server
--- (NickServ@services.) is that nick, as its replies come from it. A
--- channel's name is kept whole.
---@param irc hub.Irc
---@param target string without a STATUSMSG prefix
---@return string
function M.target_name(irc, target)
    if M.is_channel_name(irc, target) then return target end
    return (target:match '^([^@]+)@' or target)
end

--- The client-only tag that shows a private message in a channel, as
--- Solanum takes it; the draft name, +draft/channel-context, is read too
M.channel_context_tag = '+channel-context'
local channel_context_tags <const> = {M.channel_context_tag, '+draft/channel-context'}

--- The channel a private message to a nick is meant to be shown in (the
--- channel-context tag): one we are in. Nil for a message to a channel.
---@param irc hub.Irc
---@param target string the message's target
---@param tags table<string, string|true>|nil
---@return string|nil
function M.channel_context(irc, target, tags)
    if M.is_channel_name(irc, target) then return nil end
    local name = M.channel_context_name(irc, tags)
    local channel = name and M.get_channel(irc, name)
    return channel and channel.name
end

--- The channel a channel-context tag names, joined or not; nil without
--- one naming a channel. Without a connection, by the default sigils.
---@param irc hub.Irc|nil
---@param tags table<string, string|true>|nil
---@return string|nil
function M.channel_context_name(irc, tags)
    if not tags then return nil end
    for _, key in ipairs(channel_context_tags) do
        local name = tags[key]
        if type(name) == 'string' and M.is_channel_name(irc, name) then
            return name
        end
    end
end

-- Capabilities =======================================================

--- Record the server's SASL mechanisms: a comma-separated list, or nil
--- when unknown.
---@param irc hub.Irc
---@param list string|nil
local function set_sasl_mechs(irc, list)
    if list then
        local set = {}
        for mech in list:gmatch '[^,]+' do
            set[mech] = true
        end
        irc.sasl_mechs = set
    else
        irc.sasl_mechs = nil
    end
end
M.set_sasl_mechs = set_sasl_mechs

--- Record capabilities from LS or NEW.
---@param irc hub.Irc
---@param capsarg string
---@return table<string, string|true> # each cap's value, or true without one
function M.add_caps(irc, capsarg)
    local caps = {}
    for cap, eq, arg in capsarg:gmatch '([^ =]+)(=?)([^ ]*)' do
        local cap_value = eq == '=' and arg or true
        irc.caps_available[cap] = cap_value
        caps[cap] = cap_value
        if 'sasl' == cap then
            set_sasl_mechs(irc, eq == '=' and arg or nil)
        end
    end
    return caps
end

---@param irc hub.Irc
---@param capsarg string
function M.del_caps(irc, capsarg)
    for cap in capsarg:gmatch '[^ ]+' do
        irc.caps_available[cap] = nil
        irc.caps_enabled[cap] = nil
        if 'sasl' == cap then
            set_sasl_mechs(irc, nil)
        end
    end
    M.settle_all(irc)
end

--- Record a CAP ACK: names enabled, or disabled with a leading -
---@param irc hub.Irc
---@param capsarg string
function M.ack_caps(irc, capsarg)
    for minus, cap in capsarg:gmatch '(%-?)([^ ]+)' do
        irc.caps_enabled[cap] = minus == '' or nil
    end
    M.settle_all(irc)
end

--- Apply `registration.capabilities` from configuration: names to add, or remove
--- with a leading -
---@param irc hub.Irc
---@param list string[]|nil
function M.configure_caps(irc, list)
    for _, cap in ipairs(list or {}) do
        local minus, name = cap:match '^(%-?)([^ ]+)$'
        if minus == '-' then
            irc.caps_wanted[name] = nil
        elseif name ~= nil then
            irc.caps_wanted[name] = true
        end
    end
end

--- Whether we are connected through a bouncer, by the capabilities it
--- offers (soju, ZNC). Its other clients share our session upstream, so
--- a nick change we didn't ask for may be theirs.
---@param irc hub.Irc
---@return boolean
function M.behind_bouncer(irc)
    if irc.caps_available['soju.im/bouncer-networks'] then return true end
    for cap in pairs(irc.caps_available) do
        if cap:find('znc.in/', 1, true) == 1 then return true end
    end
    return false
end

---@param irc hub.Irc
---@return true|nil
function M.has_sasl(irc)
    return irc.caps_enabled.sasl
end

--- A mechanism might be supported. When the server didn't list its
--- mechanisms, all of them might be.
---@param irc hub.Irc
---@param mech string
---@return boolean|nil
function M.has_sasl_mech(irc, mech)
    return not irc.sasl_mechs or irc.sasl_mechs[mech]
end

---@param irc hub.Irc
---@return true|nil
function M.has_chathistory(irc)
    return irc.caps_enabled['draft/chathistory']
end

return M
