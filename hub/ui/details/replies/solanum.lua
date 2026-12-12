-- What Solanum's messages mean, for their summaries in the message detail
-- (ui/details/message.lua): the arguments of its numeric replies, and the
-- letters and sigils in them and in MODE.
--
-- Each entry of M.fields names a reply's arguments after the target in
-- order, as 'label' or 'label:kind'; '-' skips one that is always the
-- same (a STATS letter, a placeholder). The kinds:
--
--   text     formatted text, wrapped
--   rest     the arguments up to those the fields after it name, as one
--   time     epoch seconds, as a date and how long ago
--   secs     seconds, as a duration
--   mins     minutes left, 0 meaning permanent
--   line     the letter of a ban type (K, k, D, ...)
--   reasons  a ban reason, and after a | the oper reason
--   addr     an address, maybe in parentheses; 0 (hidden from us) and
--            255.255.255.255 (hidden, or none) mean the server won't say
--   chan     a channel's name, which opens its pane where shown (and so
--            does a field labeled nick)
--
-- The replies that take reading beyond their fields have a reader in
-- M.readers (ui/details/replies/read.lua): the auth block
-- (RPL_STATSILINE), whose fields depend on its flags, a link
-- (RPL_STATSLINKINFO), and a module (RPL_MODLIST). Other replies not
-- here, but for errors, have no summary.
-- Every numeric Solanum sends is here but RPL_WHOSPCRPL (WHOX), whose
-- arguments are the fields its WHO asked for, which the reply doesn't
-- say; features/queries/who.lua reads them knowing the format.

local N    <const> = require 'hub.lib.numerics'
local read <const> = require 'hub.ui.details.replies.read'
local shown_address <const> = require 'hub.lib.shown_address'

local M = {}

--- An address field's value (the addr kind), out of any parentheses;
--- nil when the server won't say.
---@param value string
---@return string|nil
function M.address(value)
    return shown_address(value:match '^%((.*)%)$' or value)
end

--- Ban types by the letter STATS, TESTLINE and the like give them.
M.line_types = {
    K = 'K-Line', k = 'temporary K-Line', g = 'network-wide K-Line',
    D = 'D-Line', d = 'temporary D-Line', e = 'D-Line exemption',
    Q = 'RESV', q = 'temporary RESV',
    X = 'X-Line', x = 'temporary X-Line',
    ['!'] = 'rejected or throttled',
}

--- The flags an auth block's user mask starts with in an I-line
--- (RPL_STATSILINE), by sigil; the last four are shown only to opers.
M.auth_flags = {
    ['-'] = 'no_tilde',
    ['+'] = 'need_ident',
    ['='] = 'spoof',
    ['%'] = 'need_sasl',
    ['|'] = 'flood_exempt',
    ['$'] = 'dnsbl_exempt',
    ['^'] = 'kline_exempt',
    ['>'] = 'exceed_limit',
}

--- An I-line names a redirect server and shows the block's password.
M.auth_redirects = true
M.auth_passwords = true

--- Names of prefix modes by their prefix, which networks spell with
--- different letters.
M.prefix_names = {
    ['~'] = 'owner', ['&'] = 'admin', ['@'] = 'op', ['%'] = 'halfop', ['+'] = 'voice',
}

--- Names of the other channel modes, by letter.
M.mode_names = {
    b = 'ban', e = 'ban exception', I = 'invite exception', q = 'quiet',
    i = 'invite only', m = 'moderated', n = 'no outside messages', s = 'secret',
    p = 'private', t = 'topic set by ops', k = 'key', l = 'limit',
    r = 'registered users only', c = 'colors stripped', f = 'forward',
    j = 'join throttle', z = 'ops see moderated', g = 'anyone invites',
    P = 'permanent', S = 'TLS only', C = 'no CTCPs', T = 'no notices',
    F = 'forward target', Q = 'no forwarding', L = 'large lists',
    B = 'restrict bots',
}

local text <const> = {'text:text'}

--- Fields by numeric.
M.fields = {
    [N.RPL_WELCOME] = text,
    [N.RPL_YOURHOST] = text,
    [N.RPL_CREATED] = text,
    [N.RPL_MYINFO] = {'server', 'version', 'umodes', 'cmodes', 'with arg'},
    [N.RPL_ISUPPORT] = {'tokens:rest', 'text:text'},
    [N.RPL_REMOTEISUPPORT] = {'tokens:rest', 'text:text'},
    [N.RPL_SNOMASK] = {'snomask', 'text:text'},
    [N.RPL_REDIR] = {'server', 'port', 'text:text'},
    [N.RPL_MAP] = text,
    [N.RPL_MAPEND] = text,
    [N.RPL_SAVENICK] = {'uid', 'text:text'},

    [N.RPL_TRACELINK] = {'-', 'version', 'to', 'via'},
    [N.RPL_TRACECONNECTING] = {'-', 'class', 'server'},
    [N.RPL_TRACEHANDSHAKE] = {'-', 'class', 'server'},
    [N.RPL_TRACEUNKNOWN] = {'-', 'class', 'client', 'ip:addr', 'for:secs'},
    [N.RPL_TRACEOPERATOR] = {'-', 'class', 'client', 'ip:addr', 'heard:secs', 'idle:secs'},
    [N.RPL_TRACEUSER] = {'-', 'class', 'client', 'ip:addr', 'heard:secs', 'idle:secs'},
    [N.RPL_TRACESERVER] = {'-', 'class', 'servers', 'clients', 'server', 'by', 'heard:secs'},
    [N.RPL_TRACENEWTYPE] = {'-', '-', 'name'},
    [N.RPL_TRACECLASS] = {'-', 'class', 'users'},
    [N.RPL_ENDOFTRACE] = {'target', 'text:text'},
    [N.RPL_ETRACEFULL] = {'type', 'class', 'nick', 'user', 'host', 'ip:addr', 'caps:rest', 'realname:text'},
    [N.RPL_ETRACE] = {'type', 'class', 'nick', 'user', 'host', 'ip:addr', 'realname:text'},

    [N.RPL_STATSCOMMANDS] = {'command', 'count', 'bytes', 'remote'},
    [N.RPL_STATSCLINE] = {'-', 'host', 'flags', 'server', 'port', 'class', 'certfp'},
    [N.RPL_STATSKLINE] = {'type:line', 'host', '-', 'user', 'reason:reasons'},
    [N.RPL_STATSQLINE] = {'type:line', 'hits', 'mask', 'reason:text'},
    [N.RPL_STATSYLINE] = {'-', 'class', 'ping:secs', 'connfreq:secs', 'max', 'sendq', 'local', 'global',
        'users'},
    [N.RPL_ENDOFSTATS] = {'stats', 'text:text'},
    [N.RPL_STATSPLINE] = {'-', 'port', 'name', 'refs', 'state:text'},
    [N.RPL_UMODEIS] = {'umodes'},
    [N.RPL_STATSDLINE] = {'type:line', 'host', 'reason:reasons'},
    [N.RPL_STATSLLINE] = {'-', 'host', '-', 'server', '-', '-'},
    [N.RPL_STATSUPTIME] = text,
    [N.RPL_STATSOLINE] = {'-', 'mask', '-', 'name', 'privset', '-'},
    [N.RPL_STATSHLINE] = {'-', 'host', '-', 'server', '-', '-'},
    [N.RPL_STATSXLINE] = {'type:line', 'hits', 'mask', 'reason:text'},
    [N.RPL_STATSULINE] = {'-', 'server', 'mask', 'flags'},
    [N.RPL_STATSCONN] = text,
    [N.RPL_STATSDEBUG] = {'-', 'text:text'},

    [N.RPL_LUSERCLIENT] = text,
    [N.RPL_LUSEROP] = {'count', 'text:text'},
    [N.RPL_LUSERUNKNOWN] = {'count', 'text:text'},
    [N.RPL_LUSERCHANNELS] = {'count', 'text:text'},
    [N.RPL_LUSERME] = text,
    [N.RPL_LOCALUSERS] = {'users', 'max', 'text:text'},
    [N.RPL_GLOBALUSERS] = {'users', 'max', 'text:text'},

    [N.RPL_ADMINME] = {'server', 'text:text'},
    [N.RPL_ADMINLOC1] = text,
    [N.RPL_ADMINLOC2] = text,
    [N.RPL_ADMINEMAIL] = text,
    [N.RPL_LOAD2HI] = {'command', 'text:text'},
    [N.RPL_PRIVS] = {'nick', 'privs:text'},
    [N.RPL_ACCEPTLIST] = {'nick'},
    [N.RPL_ENDOFACCEPT] = text,

    [N.RPL_AWAY] = {'nick', 'away:text'},
    [N.RPL_USERHOST] = {'replies:text'},
    [N.RPL_ISON] = {'online:text'},
    [N.RPL_UNAWAY] = text,
    [N.RPL_NOWAWAY] = text,
    [N.RPL_WHOISHELPOP] = {'nick', 'text:text'},
    [N.RPL_WHOISUSER] = {'nick', 'user', 'host', '-', 'realname:text'},
    [N.RPL_WHOISSERVER] = {'nick', 'server', 'info:text'},
    [N.RPL_WHOISOPERATOR] = {'nick', 'text:text'},
    [N.RPL_WHOWASUSER] = {'nick', 'user', 'host', '-', 'realname:text'},
    [N.RPL_ENDOFWHO] = {'mask', 'text:text'},
    [N.RPL_WHOISIDLE] = {'nick', 'idle:secs', 'signon:time', 'text:text'},
    [N.RPL_ENDOFWHOIS] = {'nick', 'text:text'},
    [N.RPL_WHOISCHANNELS] = {'nick', 'channels:text'},
    [N.RPL_WHOISSPECIAL] = {'nick', 'text:text'},
    [N.RPL_WHOISLOGGEDIN] = {'nick', 'account', 'text:text'},
    [N.RPL_WHOISBOT] = {'nick', 'text:text'},
    [N.RPL_WHOISACTUALLY] = {'nick', 'host', 'text:text'},
    [N.RPL_WHOISHOST] = {'nick', 'text:text'},
    [N.RPL_WHOISCERTFP] = {'nick', 'text:text'},
    [N.RPL_WHOISSECURE] = {'nick', 'text:text'},
    [N.RPL_WHOWASREAL] = {'nick', 'text:text'},
    [N.RPL_ENDOFWHOWAS] = {'nick', 'text:text'},
    [N.RPL_WHOREPLY] = {'channel', 'user', 'host', 'server', 'nick', 'flags', 'realname:text'},

    [N.RPL_LISTSTART] = {'-', 'text:text'},
    [N.RPL_LIST] = {'channel:chan', 'users', 'topic:text'},
    [N.RPL_LISTEND] = text,
    [N.RPL_CHANNELMODEIS] = {'channel', 'modes:rest'},
    [N.RPL_CHANNELMLOCK] = {'channel', 'mlock', 'text:text'},
    [N.RPL_CREATIONTIME] = {'channel', 'created:time'},
    [N.RPL_NOTOPIC] = {'channel', 'text:text'},
    [N.RPL_TOPIC] = {'channel', 'topic:text'},
    [N.RPL_TOPICWHOTIME] = {'channel', 'set by', 'set:time'},
    [N.RPL_INVITING] = {'nick', 'channel'},
    [N.RPL_BANLIST] = {'channel', 'mask', 'by', 'set:time'},
    [N.RPL_ENDOFBANLIST] = {'channel', 'text:text'},
    [N.RPL_EXCEPTLIST] = {'channel', 'mask', 'by', 'set:time'},
    [N.RPL_ENDOFEXCEPTLIST] = {'channel', 'text:text'},
    [N.RPL_INVITELIST] = {'channel', 'mask', 'by', 'set:time'},
    [N.RPL_ENDOFINVITELIST] = {'channel', 'text:text'},
    [N.RPL_NAMREPLY] = {'type', 'channel', 'names:text'},
    [N.RPL_ENDOFNAMES] = {'channel', 'text:text'},

    [N.RPL_VERSION] = {'version', 'server', 'comments:text'},
    [N.RPL_CLOSING] = {'name', 'text:text'},
    [N.RPL_CLOSEEND] = {'count', 'text:text'},
    [N.RPL_LINKS] = {'mask', 'server', 'info:text'},
    [N.RPL_ENDOFLINKS] = {'mask', 'text:text'},
    [N.RPL_INFO] = text,
    [N.RPL_ENDOFINFO] = text,
    [N.RPL_MOTDSTART] = text,
    [N.RPL_MOTD] = text,
    [N.RPL_ENDOFMOTD] = text,
    [N.RPL_YOUREOPER] = text,
    [N.RPL_REHASHING] = {'file', 'text:text'},
    [N.RPL_RSACHALLENGE] = text,
    [N.RPL_TIME] = {'server', 'time:text'},
    -- "is now your hidden host (set by <oper>)", or "hostname reset by <oper>"
    [N.RPL_HOSTHIDDEN] = {'host', 'text:text'},

    [N.ERR_NOSUCHNICK] = {'nick', 'text:text'},
    [N.ERR_NOSUCHSERVER] = {'server', 'text:text'},
    [N.ERR_NOSUCHCHANNEL] = {'channel', 'text:text'},
    [N.ERR_CANNOTSENDTOCHAN] = {'target', 'text:text'},
    [N.ERR_TOOMANYCHANNELS] = {'channel', 'text:text'},
    [N.ERR_WASNOSUCHNICK] = {'nick', 'text:text'},
    [N.ERR_TOOMANYTARGETS] = {'target', 'text:text'},
    [N.ERR_NOORIGIN] = text,
    [N.ERR_INVALIDCAPCMD] = {'command', 'text:text'},
    [N.ERR_NORECIPIENT] = text,
    [N.ERR_NOTEXTTOSEND] = text,
    [N.ERR_NOTOPLEVEL] = {'mask', 'text:text'},
    [N.ERR_WILDTOPLEVEL] = {'mask', 'text:text'},
    [N.ERR_MSGNEEDREGGEDNICK] = {'channel', 'text:text'},
    [N.ERR_TOOMANYMATCHES] = {'command', 'text:text'},
    [N.ERR_INPUTTOOLONG] = text,
    [N.ERR_UNKNOWNCOMMAND] = {'command', 'text:text'},
    [N.ERR_NOMOTD] = text,
    [N.ERR_NONICKNAMEGIVEN] = text,
    [N.ERR_ERRONEUSNICKNAME] = {'nick', 'text:text'},
    [N.ERR_NICKNAMEINUSE] = {'nick', 'text:text'},
    [N.ERR_BANNICKCHANGE] = {'nick', 'channel', 'text:text'},
    [N.ERR_NICKCOLLISION] = {'nick', 'text:text'},
    [N.ERR_UNAVAILRESOURCE] = {'name', 'text:text'},
    [N.ERR_NICKTOOFAST] = {'nick', 'new nick', 'text:text'},
    [N.ERR_SERVICESDOWN] = {'service', 'text:text'},
    [N.ERR_USERNOTINCHANNEL] = {'nick', 'channel', 'text:text'},
    [N.ERR_NOTONCHANNEL] = {'channel', 'text:text'},
    [N.ERR_USERONCHANNEL] = {'nick', 'channel', 'text:text'},
    [N.ERR_NOTREGISTERED] = text,
    [N.ERR_ACCEPTFULL] = text,
    [N.ERR_ACCEPTEXIST] = {'nick', 'text:text'},
    [N.ERR_ACCEPTNOT] = {'nick', 'text:text'},
    [N.ERR_NEEDMOREPARAMS] = {'command', 'text:text'},
    [N.ERR_ALREADYREGISTRED] = text,
    [N.ERR_PASSWDMISMATCH] = text,
    [N.ERR_YOUREBANNEDCREEP] = text,
    [N.ERR_LINKCHANNEL] = {'channel', 'forward', 'text:text'},
    [N.ERR_CHANNELISFULL] = {'channel', 'text:text'},
    [N.ERR_UNKNOWNMODE] = {'mode', 'text:text'},
    [N.ERR_INVITEONLYCHAN] = {'channel', 'text:text'},
    [N.ERR_BANNEDFROMCHAN] = {'channel', 'text:text'},
    [N.ERR_BADCHANNELKEY] = {'channel', 'text:text'},
    [N.ERR_NEEDREGGEDNICK] = {'channel', 'text:text'},
    [N.ERR_BANLISTFULL] = {'channel', 'mask', 'text:text'},
    [N.ERR_BADCHANNAME] = {'channel', 'text:text'},
    [N.ERR_THROTTLE] = {'channel', 'text:text'},
    [N.ERR_NOPRIVILEGES] = text,
    [N.ERR_CHANOPRIVSNEEDED] = {'channel', 'text:text'},
    [N.ERR_CANTKILLSERVER] = text,
    [N.ERR_ISCHANSERVICE] = {'nick', 'channel', 'text:text'},
    [N.ERR_NONONREG] = {'nick', 'text:text'},
    [N.ERR_VOICENEEDED] = {'channel', 'text:text'},
    [N.ERR_NOOPERHOST] = text,
    [N.ERR_CANNOTSENDTOUSER] = text,
    [N.ERR_OWNMODE] = {'nick', 'text:text'},
    [N.ERR_UMODEUNKNOWNFLAG] = text,
    [N.ERR_USERSDONTMATCH] = text,
    [N.ERR_USERNOTONSERV] = {'nick', 'text:text'},
    [N.ERR_WRONGPONG] = text,
    [N.ERR_DISABLED] = {'command', 'text:text'},
    [N.ERR_HELPNOTFOUND] = {'topic', 'text:text'},

    [N.RPL_STARTTLS] = text,
    [N.ERR_STARTTLS] = text,
    -- the origin, then " (core)" for a core module
    [N.RPL_MODLIST] = {'module', 'address', 'origin:rest', 'info:text'},
    [N.RPL_ENDOFMODLIST] = text,
    [N.RPL_HELPSTART] = {'topic', 'text:text'},
    [N.RPL_HELPTXT] = {'topic', 'text:text'},
    [N.RPL_ENDOFHELP] = {'topic', 'text:text'},
    [N.ERR_TARGCHANGE] = {'target', 'text:text'},
    [N.RPL_KNOCK] = {'channel', 'mask', 'text:text'},
    [N.RPL_KNOCKDLVR] = {'channel', 'text:text'},
    [N.ERR_TOOMANYKNOCK] = {'channel', 'text:text'},
    [N.ERR_CHANOPEN] = {'channel', 'text:text'},
    [N.ERR_KNOCKONCHAN] = {'channel', 'text:text'},
    [N.ERR_KNOCKDISABLED] = text,
    [N.ERR_TARGUMODEG] = {'nick', 'text:text'},
    [N.RPL_TARGNOTIFY] = {'nick', 'text:text'},
    [N.RPL_UMODEGMSG] = {'nick', 'mask', 'text:text'},
    [N.RPL_OMOTDSTART] = text,
    [N.RPL_OMOTD] = text,
    [N.RPL_ENDOFOMOTD] = text,
    [N.ERR_NOPRIVS] = {'priv', 'text:text'},
    [N.RPL_TESTLINE] = {'type:line', 'left:mins', 'mask', 'reason:reasons'},
    [N.RPL_NOTESTLINE] = {'mask', 'text:text'},
    [N.RPL_TESTMASKGECOS] = {'local', 'remote', 'mask', 'realname', 'text:text'},
    [N.RPL_QUIETLIST] = {'channel', '-', 'mask', 'by', 'set:time'},
    [N.RPL_ENDOFQUIETLIST] = {'channel', '-', 'text:text'},
    [N.RPL_MONONLINE] = {'online:text'},
    [N.RPL_MONOFFLINE] = {'offline:text'},
    [N.RPL_MONLIST] = {'monitors:text'},
    [N.RPL_ENDOFMONLIST] = text,
    [N.ERR_MONLISTFULL] = {'limit', 'targets', 'text:text'},
    [N.RPL_RSACHALLENGE2] = text,
    [N.RPL_ENDOFRSACHALLENGE2] = text,
    [N.ERR_MLOCKRESTRICTED] = {'channel', 'mode', 'mlock', 'text:text'},
    [N.ERR_INVALIDBAN] = {'channel', 'mode', 'mask', 'text:text'},
    [N.RPL_SCANMATCHED] = {'count', 'text:text'},
    [N.RPL_SCANUMODES] = {'nick', 'user', 'host', 'ip:addr', 'server', 'umodes', 'realname:text'},

    [N.RPL_LOGGEDIN] = {'mask', 'account', 'text:text'},
    [N.RPL_LOGGEDOUT] = {'mask', 'text:text'},
    [N.ERR_NICKLOCKED] = text,
    [N.RPL_SASLSUCCESS] = text,
    [N.ERR_SASLFAIL] = text,
    [N.ERR_SASLTOOLONG] = text,
    [N.ERR_SASLABORTED] = text,
    [N.ERR_SASLALREADY] = text,
    [N.RPL_SASLMECHS] = {'mechs', 'text:text'},
}

--- The readers of replies whose arguments need more than fields.
M.readers = {
    [N.RPL_STATSILINE] = read.auth_block,
    [N.RPL_STATSLINKINFO] = read.link,
    [N.RPL_MODLIST] = read.module,
}

return M
