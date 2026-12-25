-- Server notice parser for OFTC hybrid. Like parse_solanum.lua,
-- parse(server, text) returns a flat record with `name` and the notice's
-- fields, or nil; records of the same name have the same fields, so the
-- stores and views take either. The caller stamps the time.
--
-- Opers appear as nick!user@host{oper}, clients as nick[user@host]. An
-- address hybrid hides shows as 255.255.255.255.

local rules <const> = require 'hub.net.snote.rules'

local ban_names <const> = {
    ['K-Line'] = 'kline',
    ['D-Line'] = 'dline',
    ['X-Line'] = 'xline',
}

-- A ban set: its kind names the record
local function ban_set(r)
    r.name, r.kind = ban_names[r.kind], nil
    return r.name ~= nil
end

-- A split and a join are reported by the server on the near side of the
-- link
local function near_side(r) r.server1 = r.server end

-- Shedding names its oper by nick only
local function oper_is_nick(r) r.oper = r.nick end

-- luacheck: ignore 631
return rules {
    {'connect', '^Client connecting: (%S+) %(([^@ ]+)@([^) ]+)%) %[(%S*)%] {(%S*)} %[(.*)%]$',
        'nick user host ip:address class gecos'},
    {'disconnect', '^Client exiting: (%S+) %(([^@ ]+)@([^) ]+)%) %[(.*)%] %[(%S*)%]$',
        'nick user host reason ip:address'},
    {'nick', '^Nick change: From (%S+) to (%S+) %[([^@ ]+)@(%S+)%]$', 'old new user host'},

    -- "<oper> added temporary <n> min. K-Line for [<mask>] [<reason>]",
    -- and without "temporary <n> min." when permanent
    {'ban', '^([^! ]+)!([^@ ]+)@([^{ ]+){([^}]*)} added temporary (%d+) min%. ([^ ]+) for %[(.-)%] %[(.*)%]$',
        'nick user host oper duration:integer kind mask reason', ban_set},
    {'ban', '^([^! ]+)!([^@ ]+)@([^{ ]+){([^}]*)} added ([^ ]+) for %[(.-)%] %[(.*)%]$',
        'nick user host oper kind mask reason', ban_set},

    -- "<oper> has placed a [<n> minute ]local RESV on channel: <name> [<reason>]",
    -- and "on nick <name> : [<reason>]"
    {'resv', '^([^! ]+)!([^@ ]+)@([^{ ]+){([^}]*)} has placed a (%d+) minute [^ ]+ RESV on %a+:? ([^ ]+) :?%s?%[(.*)%]$',
        'nick user host oper duration:integer mask reason'},
    {'resv', '^([^! ]+)!([^@ ]+)@([^{ ]+){([^}]*)} has placed a [^ ]+ RESV on %a+:? ([^ ]+) :?%s?%[(.*)%]$',
        'nick user host oper mask reason'},

    -- kind is k-line, d-line or x-line, and for one that expired, resv too
    {'removed', '^([^! ]+)!([^@ ]+)@([^{ ]+){([^}]*)} has removed the (%S+) for: %[(.*)%]$',
        'nick user host oper kind:lower mask'},
    {'removed', '^([^! ]+)!([^@ ]+)@([^{ ]+){([^}]*)} has removed the temporary (%S+) for: %[(.*)%]$',
        'nick user host oper kind:lower mask'},
    {'expired', '^Temporary (%S+) for %[(.*)%] expired$', 'kind:lower mask'},

    -- "KLINE <user>@<host> (<reason>) active for <nick>[<user>@<ip>]", and
    -- "DLINE <user>@<address> ...", whose mask is the address, and
    -- "XLINE <gecos> ..." alike
    {'kline_active', '^KLINE (%S+) %(.*%) active for (%S+)%[([^@ %[]+)@([^%] ]+)%]$', 'mask nick user host'},
    {'dline_active', '^DLINE (%S+) %(.*%) active for (%S+)%[([^@ %[]+)@([^%] ]+)%]$', 'mask nick user host',
        function(r) r.mask = r.mask:match '@(.*)$' or r.mask end},
    {'xline_active', '^XLINE (%S+) %(.*%) active for (%S+)%[([^@ %[]+)@([^%] ]+)%]$', 'mask nick user host'},
    {'rejected', '^X%-line Rejecting %[(.*)%] %[.*%], user (%S+)%[([^@ %[]+)@([^%] ]+)%] %[(%S*)%]$',
        'mask nick user host ip:address', function(r) r.kind = 'x-line' end},

    -- by a server or services, then by an oper, whose path is
    -- server!host!user!nick, then without a path
    {'kill', '^Received KILL message for ([^. ]+)%. From (%S+) Path: %S+ %((.*)%)$', 'nick from reason'},
    {'kill', '^Received KILL message for ([^. ]+)%. From (%S+) Path: %S+ (.*)$', 'nick from reason'},
    {'kill', '^Received KILL message for ([^. ]+)%. From (%S+) (.*)$', 'nick from reason'},

    -- the same whether an oper dropped the link or it was lost; neither
    -- gives server IDs or counts
    {'netsplit', '^(%S+) was connected for %d+ seconds%.  %d+/%d+ sendK/recvK%.$', 'server2', near_side},
    {'netjoin', '^Link with ([^[ ]+)%S* established: %(.*%) link$', 'server2', near_side},

    {'newmaxlocal', '^New Max Local Clients: (%d+)$', 'clients:integer'},
    {'flooder', '^Possible Flooder ([^ ]+)%[([^@ %[]+)@([^%] ]+)%] on [^ ]+ target: ([^ ]+)$', 'nick user host target'},
    {'flooder', '^Possible Join Flooder ([^ ]+)%[([^@ %[]+)@([^%] ]+)%] on [^ ]+ target: ([^ ]+)$',
        'nick user host target'},
    {'spambot', '^User ([^ ]+) %(([^@ ]+)@([^ ]*)%) trying to join ([^ ]+) is a possible spambot$',
        'nick user host target'},
    {'oper', '^(%S+) %(([^@ ]*)@(%S*)%) is now an operator %((.*)%)$', 'nick user host oper'},
    {'operspy', '^OPERSPY ([^! ]+)!([^@ ]+)@([^{ ]+){([^} ]*)} (%S+) (.*)$', 'nick user host oper token arg'},

    -- "Too many connections from IP (number_per_ip) <nick>[<user>@<ip>] [<ip>] {<class>}",
    -- one per limit, with the limit's setting as the kind
    {'toomany', '^Too many .- %((%S+)%) (%S+)%[([^@ %[]+)@([^%] ]+)%] %[(%S*)%] {(%S*)}$',
        'kind nick user host ip:address class'},
    {'toomany', '^Too many on IP for (%S+)%[([^@ %[]+)@([^%] ]+)%] %((%S*)%)%. %(generic too_many%)$',
        'nick user host ip:address', function(r) r.kind = 'too_many' end},

    {'modload', '^Module ([^ ]+) %[.*%] loaded at [^ ]+$', 'module'},
    {'modunload', '^Module ([^ ]+) unloaded$', 'module'},
    {'shedding_on', '^User shedding ENABLED by (%S+) %(([^@ ]+)@(%S+)%); interval: (%d+) seconds, opers: %a+, reason: "(.*)"$',
        'nick user host interval:integer reason', oper_is_nick},
    {'shedding_off', '^User shedding DISABLED by (%S+) %(([^@ ]+)@(%S+)%)$', 'nick user host', oper_is_nick},
}
