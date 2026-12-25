-- Solanum's server notice parser. The caller stamps the time.
--
-- parse(server, text) returns a flat record with `name` and the
-- notice's fields, or nil. Each rule (net/snote/rules.lua) is a notice
-- Solanum, its extensions or services through it send.
-- tests/hub/test-snotice.lua replays recorded notices against their
-- expected parses.

local rules <const> = require 'hub.net.snote.rules'

-- The kinds of ban, as notices name them, and the names of the records
-- for one set
local ban_names <const> = {
    ['K-Line'] = 'kline',
    ['X-Line'] = 'xline',
    ['D-Line'] = 'dline',
    ['RESV'] = 'resv',
}

-- A ban set: its kind names the record
local function ban_set(r)
    r.name, r.kind = ban_names[r.kind], nil
    return r.name ~= nil
end

-- A ban's kind, k-line, d-line, x-line or resv; false for anything else
local function ban_kind(r)
    if not ban_names[r.kind] then return false end
    r.kind = r.kind:lower()
end

-- What follows Added in the answer to our own ban
local function ban_added(r)
    local rest = r.rest
    r.rest = nil
    local minutes, after = rest:match '^%a+ (%d+) min%. (.*)$'
    if minutes then r.duration, rest = math.tointeger(minutes), after end
    r.kind, r.mask = rest:match '^(%S+) for %[(.-)%] %[.*%]$'
    if not r.kind then r.kind, r.mask = rest:match '^(%S+) for %[(.*)%]$' end
    if not r.kind then r.kind, r.mask = rest:match '^(%S+) %[(.*)%]$' end
    return ban_kind(r)
end

-- luacheck: ignore 631
return rules {
    -- kind is k-line or x-line
    {'rejected', '^Rejecting (%S+)d user (%S+)%[([^@ ]+)@(%S+)%] %[(%S*)%] %((.*)%)$',
        'kind:lower nick user host ip:address mask'},
    {'connect', '^Client connecting: (%S+) %(([^@ ]+)@([^) ]+)%) %[([^%] ]*)%] {([^} ]*)} <([^> ]*)> %[(.*)%]$',
        'nick user host ip:address class account gecos'},
    {'disconnect', '^Client exiting: (%S+) %(([^@ ]+)@([^) ]+)%) %[(.*)%] %[(.*)%]$',
        'nick user host reason ip:address'},

    -- "<oper> added global|temporary <n> min. K-Line for [<mask>] [<reason>]",
    -- and without "global|temporary <n> min." when permanent
    {'ban', '^([^!]+)!([^@]+)@([^{]+){([^}]*)} added %a+ (%d+) min%. ([^ ]+) for %[([^ ]*)%] %[(.*)%]$',
        'nick user host oper duration:integer kind mask reason', ban_set},
    {'ban', '^([^!]+)!([^@]+)@([^{]+){([^}]*)} added ([^ ]+) for %[([^ ]*)%] %[(.*)%]$',
        'nick user host oper kind mask reason', ban_set},

    -- the server's answer to our own ban, without the header, to our nick:
    -- "Added [global |temporary ]<n> min. K-Line [<mask>]", "Added temporary
    -- <n> min. D-Line for [<mask>]", "Added X-Line for [<mask>] [<reason>]";
    -- the notice to every oper says who and why
    {'ban_added', '^Added (.*)$', 'rest', ban_added},

    -- and to our unban: "Un-klined [<mask>] from global k-lines",
    -- "Un-dlined [<mask>] from temporary D-lines", "<kind> for [<mask>] is removed"
    {'ban_removed', '^Un%-([kd])lined %[(.*)%] from %a+ %a%-lines$', 'kind mask',
        function(r) r.kind = r.kind .. '-line' end},
    {'ban_removed', '^(%S+) for %[(.*)%] is removed$', 'kind mask', ban_kind},

    {'nick', '^Nick change: From (%S+) to (%S+) %[([^@ ]+)@(%S+)%]$', 'old new user host'},
    {'filter', '^FILTER: ([^! ]+)!([^@ ]+)@(%S+) %[(.*)%]$', 'nick user host ip:address'},

    {'kline_active', '^Disconnecting K%-Lined user (%S+)%[([^@ ]+)@(%S+)%] %((.*)%)$', 'nick user host mask'},
    {'dline_active', '^Disconnecting D%-Lined user (%S+)%[([^@ ]+)@(%S+)%] %((.*)%)$', 'nick user host mask'},
    {'xline_active', '^Disconnecting X%-Lined user (%S+)%[([^@ ]+)@(%S+)%] %((.*)%)$', 'nick user host mask'},

    -- kind is resv, k-line or x-line; a D-Line's says k-line, on *@address
    {'expired', '^Temporary (%S+) for %[(.*)%] expired$', 'kind:lower mask'},
    -- a K-Line (user@host), X-Line (gecos) or RESV (channel or nick)
    -- that was propagated; solanum doesn't say which
    {'expired', '^Propagated ban for %[(.*)%] expired$', 'mask', function(r) r.kind = 'propagated' end},

    -- "<oper> has removed the [global |temporary ]K-Line for: [<mask>]"
    {'removed', '^([^! ]+)!([^@ ]+)@([^{ ]+){(%S*)} has removed the (%S+) for: %[(.*)%]$',
        'nick user host oper kind:lower mask'},
    {'removed', '^([^! ]+)!([^@ ]+)@([^{ ]+){(%S*)} has removed the %a+ (%S+) for: %[(.*)%]$',
        'nick user host oper kind:lower mask'},

    -- server1 is server2's uplink; the counts are the servers and users
    -- behind server2, which a split during its burst doesn't have
    {'netsplit', '^Netsplit (%S+) <%-> (%S+) %((%d+)S (%d+)C%) %((.*)%)$',
        'server1 server2 servers:integer users:integer reason'},
    {'netsplit', '^Netsplit (%S+) <%-> (%S+) %(during burst%) %((.*)%)$', 'server1 server2 reason'},
    {'netjoin', '^Netjoin (%S+) <%-> (%S+) %((%d+)S (%d+)C%)$', 'server1 server2 servers:integer users:integer'},

    -- some kills don't have paths
    {'kill', '^Received KILL message for ([^! ]+)!([^@ ]+)@(%S+)%. From (%S+) Path: %S+ %((.*)%)$',
        'nick user host from reason'},
    {'kill', '^Received KILL message for ([^! ]+)!([^@ ]+)@(%S+)%. From (%S+) %((.*)%)$',
        'nick user host from reason'},

    {'newmaxlocal', '^New Max Local Clients: (%d+)$', 'clients:integer'},
    {'flooder', '^Possible Flooder ([^ ]+)%[([^@ ]+)@([^ ]+)%] on [^ ]+ target: ([^ ]+)$', 'nick user host target'},
    {'spambot', '^User ([^ ]+) %(([^@ ]+)@([^ ]*)%) trying to join ([^ ]+) is a possible spambot$',
        'nick user host target'},
    {'targetchange', '^Excessive target change from (%S+) %(([^@ ]+)@(.*)%)$', 'nick user host'},
    {'create_channel', '^([^ ]+) is creating new channel ([^ ]+)$', 'nick channel'},
    {'operspy', '^OPERSPY ([^! ]+)!([^@ ]+)@([^{ ]+){([^} ]*)} (%S+) (.*)$', 'nick user host oper token arg'},
    {'override', '^([^! ]+)!([^@ ]+)@([^{]+){([^}]*)} is using oper%-override on ([^ ]+) %((.*)%)$',
        'nick user host oper target kind'},
    {'toomany', '^Too many (%S+) connections for (%S+)%[([^@ ]+)@(%S+)%] %[(.*)%]$',
        'kind nick user host ip:address'},

    -- services' login failures, by SASL and to NickServ
    {'badlogin', '^Warning: \x02([^\x02]+)\x02 failed login attempts to \x02([^\x02]+)\x02%. Last attempt received from \x02<Unknown user on %S+ %(via SASL%):([^\x02]+)>\x02',
        'count:integer account host'},
    {'badlogin', '^Warning: \x02([^\x02]+)\x02 failed login attempts to \x02([^\x02]+)\x02%. Last attempt received from \x02([^!]+)!([^@]+)@([^\x02]+)\x02',
        'count:integer account nick user host'},

    -- "<oper> (<nick>!<user>@<host>) is now an operator" from the server,
    -- "<nick> (<user>@<host>) ..." for one on another server
    {'oper', '^(%S+) %(([^! ]+)!([^@ ]*)@(%S*)%) is now an operator$', 'oper nick user host'},
    {'oper', '^(%S+) %(([^@ ]*)@(%S*)%) is now an operator$', 'nick user host'},
    {'grant', '^([^! ]+)!([^@ ]+)@([^{]+){([^}]*)} is opering (%S+) with privilege set (%S+)$',
        'nick user host oper target privset'},
    {'grant', '^([^! ]+)!([^@ ]+)@([^{]+){([^}]*)} is changing the privilege set of (%S+) to (%S+)$',
        'nick user host oper target privset'},
    {'ungrant', '^([^! ]+)!([^@ ]+)@([^{]+){([^}]*)} is deopering (%S+)%.$', 'nick user host oper target'},

    {'modload', '^Module ([^ ]+) %[.*%] loaded at [^ ]+$', 'module'},
    {'modunload', '^Module ([^ ]+) unloaded$', 'module'},
    {'shedding_on', '^([^!]+)!([^@]+)@([^{]+){([^}]*)} enabled user shedding %(interval: ([0-9]+) seconds, reason: (.*)%)$',
        'nick user host oper interval:integer reason'},
    {'shedding_off', '^([^!]+)!([^@]+)@([^{]+){([^}]*)} disabled user shedding$', 'nick user host oper'},

    {'filtering_enabled', '^Filtering enabled%.$'},
    {'filtering_disabled', '^Filtering disabled%.$'},
    {'filtering_loaded', '^New filters loaded%.$'},
    {'rehash_motd', '^Got signal SIGUSR1, reloading ircd motd file$'},
    {'rehash_config', '^Got signal SIGHUP, reloading ircd conf%. file$'},
}
