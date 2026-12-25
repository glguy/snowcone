-- Topology, operator sync and the servers file.
--
-- Run with:  snowcone tests/hub/test-topology.lua

-- A test reads what it expects to be there, and a nil fails it
---@diagnostic disable: need-check-nil

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')

-- What the client sent from CON to the end of registration
local registration_sent

local function boot(extra)
    local c
    c, registration_sent = T.boot_registered {net = extra, servers = true}
    return c
end

local function topo()
    return T.require 'hub.features.topology'.get 'test'
end

local function snotice()
    return T.require 'hub.features.snotice.stores'.get 'test'
end

T.case('the servers file is loaded and seeds the notice stores', function()
    boot()
    local servers = T.require 'hub.net.manager'.servers 'test'
    T.eq(servers.primary_hub, 'hub.example', 'loaded')
    T.eq(servers.kline_reasons[2].name, 'abuse', 'kline reasons')
    local S = snotice()
    T.eq(S.trackers.conn.events['alpha.example'], 0, 'known servers tracked from the start')
    T.ok(S.net_trackers.docs['192.0.2.0/24'], 'address ranges from the file')
end)

T.case('a reload makes the address ranges match the servers file', function()
    boot()
    local S = snotice()
    S.net_trackers.docs['192.0.2.0/24'].count = 5
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.path'.mkdir(dir))
    local filename = dir .. '/servers.toml'
    assert(require 'pl.file'.write(filename,
        "[net_tracks]\ndocs = ['192.0.2.0/24', '198.51.100.0/24']\nnew = ['203.0.113.0/24']\n"))
    T.ok(T.reload {config = {networks = {{
        id = 'test', socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'}, servers_file = filename,
    }}}}, 'reload')
    S = snotice()
    T.eq(S.net_trackers.docs['192.0.2.0/24'].count, 5, 'a kept range keeps its count')
    T.ok(S.net_trackers.docs['198.51.100.0/24'], 'an added range')
    T.eq(S.net_trackers.docs['2001:db8::/32'], nil, 'a dropped range')
    T.ok(S.net_trackers.new, 'a new tracker')
    T.eq(S.net_trackers['odd.prefix'], nil, 'a tracker the file no longer names')
    require 'pl.dir'.rmtree(dir)
end)

T.case('a servers file that cannot be read fails the reload', function()
    boot()
    local before = HUB.current
    local file = require 'pl.path'.abspath(here .. '/fixtures/servers.toml')
    for _, bad in ipairs {file .. '.missing', here .. '/test-topology.lua'} do
        local ok, err = T.reload {config = {networks = {{
            id = 'test', socket = {type = 'tcp', host = 'test.example', port = 6667},
            identity = {nick = 'me'}, servers_file = bad,
        }}}}
        T.ok(not ok and tostring(err):find('networks.test.servers_file', 1, true), tostring(err))
        T.ok(HUB.current == before, 'the old generation stays')
    end
    T.eq(T.require 'hub.net.manager'.servers('test').primary_hub, 'hub.example', 'and its servers')
end)

T.case('a servers file is checked against its schema', function()
    boot()
    local before = HUB.current
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.path'.mkdir(dir))
    local function reload_with(text)
        local filename = dir .. '/servers.toml'
        assert(require 'pl.file'.write(filename, text))
        return T.reload {config = {networks = {{
            id = 'test', socket = {type = 'tcp', host = 'test.example', port = 6667},
            identity = {nick = 'me'}, servers_file = filename,
        }}}}
    end

    local ok, err = reload_with "primary_hub = 'unterminated"
    T.ok(not ok and tostring(err):find('networks.test.servers_file', 1, true), 'a TOML error: ' .. tostring(err))

    ok, err = reload_with "kline_reasons = [['plain', 'Banned']]"
    T.ok(not ok and tostring(err):find('kline_reasons', 1, true), 'reasons need name and reason: ' .. tostring(err))
    T.ok(HUB.current == before, 'the old generation stays')

    ok, err = reload_with "primary_hub = 'hub.example'\nprimay = 1\n"
    T.ok(not ok and tostring(err):find('Unexpected field networks.test.servers_file.primay', 1, true),
        'an unknown field fails the load: ' .. tostring(err))

    require 'pl.dir'.rmtree(dir)
end)

T.case('registration asks for the map and links', function()
    boot()
    local tablex = T.require 'pl.tablex'
    T.ok(tablex.find(registration_sent, 'MAP') and tablex.find(registration_sent, 'LINKS'), 'MAP and LINKS')
end)

T.case('operator status syncs ranges, and topology unless it just did', function()
    local c = boot()
    -- already opered through a bouncer: user modes include o, right away
    c:recv ':srv 221 me +io'
    local sent = c:take()
    table.sort(sent)
    T.eq(sent, {
        'TESTMASK *@192.0.2.0/24', 'TESTMASK *@198.51.100.56/29', 'TESTMASK *@2001:db8::/32',
        'TESTMASK *@2001:db8:f::/62', 'TESTMASK *@203.0.113.7',
    }, 'ranges only')
    c:recv ':srv 221 me +io'
    T.eq(c:take(), {}, 'once per connection')
end)

T.case('opering up later syncs topology again', function()
    local c = boot()
    T.require 'hub.features.topology'.get('test').synced_at = -1e9
    c:recv ":srv 381 me :You're now an IRC operator"
    local sent = c:take()
    local tablex = T.require 'pl.tablex'
    T.ok(tablex.find(sent, 'MAP') and tablex.find(sent, 'LINKS'), 'resynced')
end)

T.case('opering sets the snomask', function()
    local c = boot {snomask = '+cF'}
    c:recv ":srv 381 me :You're now an IRC operator"
    local sent = c:take()
    T.ok(T.require 'pl.tablex'.find(sent, 'MODE me +s +cF'), 'configured snomask')
end)

T.case('OFTC hybrid MAP lines', function()
    local c = boot {ircd = 'oftc-hybrid'}
    c:recv ':srv 015 me :alpha.example[1AA] ---------------------  100 [ 10.0%]'
    c:recv ':srv 015 me :|-beta.example[2BB]                   2000 [ 89.8%]'
    c:recv ':srv 015 me :`-gamma.example[3CC] ---------------------5 [  0.2%]'
    c:recv ':srv 015 me :** delta.example (Not Connected)'
    c:recv ':srv 017 me :End of /MAP.'
    T.eq(topo().population, {['alpha.example'] = 100, ['beta.example'] = 2000, ['gamma.example'] = 5}, 'population')
end)

T.case('OFTC hybrid VERSION', function()
    local c = boot {ircd = 'oftc-hybrid'}
    c:recv ':alpha.example 351 me hybrid-7.2.2+oftc1.7.3(oftc-hybrid-1.7.3-70-g36f04316) alpha.example :TS6'
    T.eq(topo().versions['alpha.example'], '1.7.3-70-g36f04316', 'version')
end)

T.case('MAP, LINKS, VERSION and STATS u', function()
    local c = boot()
    c:recv ':srv 015 me :alpha.example[01A] ---- | Users:   100 (10%)'
    c:recv ':srv 015 me :beta.example[01B] ----- | Users:  2000 (90%)'
    c:recv ':srv 015 me :gamma.example[01C] ---- | Users:     5 (0%)'
    c:recv ':srv 017 me :End of /MAP'
    T.eq(topo().population, {['alpha.example'] = 100, ['beta.example'] = 2000, ['gamma.example'] = 5}, 'population')
    T.eq(snotice().trackers.exit.events['gamma.example'], 0, 'every mapped server gets a load row')

    -- notices move the population
    c:recv ':alpha.example NOTICE * :*** Notice -- Client connecting: n (u@h) [192.0.2.1] {users} <*> [g]'
    c:recv ':beta.example NOTICE * :*** Notice -- Client exiting: n (u@h) [Client Quit] [192.0.2.1]'
    T.eq(topo().population, {['alpha.example'] = 101, ['beta.example'] = 1999, ['gamma.example'] = 5},
        'moved by notices')
    T.eq(snotice().net_trackers.docs['192.0.2.0/24'].count, 0, 'in and out of the range')

    c:recv ':srv 364 me alpha.example hub.example :1 Alpha'
    c:recv ':srv 364 me beta.example alpha.example :2 Beta'
    c:recv ':srv 364 me hub.example hub.example :0 Hub'
    c:recv ':srv 365 me * :End of /LINKS list.'
    T.eq(topo().upstream, {
        ['hub.example'] = 'hub.example',
        ['alpha.example'] = 'hub.example',
        ['beta.example'] = 'alpha.example',
    }, 'upstream towards the primary hub')

    c:recv ':alpha.example 351 me solanum-1.0(20260101-abc) alpha.example :eHIKMpSZ6'
    T.eq(topo().versions['alpha.example'], '20260101-abc', 'version')
    c:recv ':services. 351 me atheme-7.3.0-rc2 services. :bf55352ddf7ecdacc9c3 CHLORcejt [solanum] [enc:crypto/pbkdf2v2] Build Date: Nov 10 2026'
    T.eq(topo().versions['services.'], 'atheme-7.3.0-rc2', 'services version')
    c:recv ':services.oftc.net 351 me oftc-ircservices-1.5.12 services.oftc.net'
    T.eq(topo().versions['services.oftc.net'], 'ircservices-1.5.12', 'OFTC services version')
    c:recv ':beta.example 242 me :Server Up 2 days, 03:04:05'
    T.ok(topo().uptimes['beta.example']:match '^%d+%-%d+%-%d+ %d+:%d+:%d+$', 'startup time')
end)

T.case('LINKS on a network of one server lists that server', function()
    local c = boot()
    c:recv ':srv 364 me solo.example solo.example :0 Solo'
    c:recv ':srv 365 me * :End of /LINKS list.'
    T.eq(topo().links, {['solo.example'] = {}}, 'known, and not linked to itself')
end)

T.case('a MAP or LINKS reply cut off by a disconnect is dropped', function()
    local c = boot()
    c:recv ':srv 015 me :gone.example[01G] ---- | Users:   7 (1%)'
    c:recv ':srv 364 me gone.example hub.example :1 Gone'
    c:finish 'reset'
    T.eq({topo().in_map, topo().partial_links}, {}, 'forgotten')
end)

T.case('netsplit and netjoin resync', function()
    local c = boot()
    topo().versions['beta.example'] = 'old'
    topo().uptimes['beta.example'] = 'old'
    c:recv ':alpha.example NOTICE * :*** Notice -- Netsplit hub.example <-> beta.example (1S 20C) (Ping timeout: 120 seconds)'
    T.eq(topo().uptimes['beta.example'], nil, 'uptime forgotten')
    local sent = c:take()
    table.sort(sent)
    T.eq(sent, {
        'LINKS', 'MAP', 'TESTMASK *@192.0.2.0/24', 'TESTMASK *@198.51.100.56/29',
        'TESTMASK *@2001:db8::/32', 'TESTMASK *@2001:db8:f::/62', 'TESTMASK *@203.0.113.7',
    }, 'resync')

    c:recv ':alpha.example NOTICE * :*** Notice -- Netjoin hub.example <-> beta.example (1S 20C)'
    sent = c:take()
    T.ok(T.require 'pl.tablex'.find(sent, 'VERSION beta.example'), 'version asked again')
end)

T.case('TESTMASK replies set range counts', function()
    local c = boot()
    c:recv ':srv 727 me 5 7 *!*@192.0.2.0/24 * :Local/remote clients match'
    T.eq(snotice().net_trackers.docs['192.0.2.0/24'].count, 12, 'count')
end)

T.case("Solanum's map, as a tree and flattened", function()
    local c = boot()
    -- dump_map, for an operator: the SID, and " |- " before each child
    c:recv ':srv 015 me :hub.example[00A] ------------------------------------ | Users:     1 ( 0.1%)'
    c:recv ':srv 015 me : |- alpha.example[01A] ------------------------------ | Users:   100 (10.0%)'
    -- a name reaching column 49 has no dashes after it
    c:recv ':srv 015 me : `- long-server-name-for-the-map.example.net[01B]  | Users:   899 (89.9%)'
    c:recv ':srv 017 me :End of /MAP'
    T.eq(topo().population, {['hub.example'] = 1, ['alpha.example'] = 100,
        ['long-server-name-for-the-map.example.net'] = 899}, 'tree')
    -- flattened_map, for a user under flatten_links: no SIDs
    c:recv ':srv 015 me :hub.example ------------------------------------------ | Users:     1 ( 0.1%)'
    c:recv ':srv 015 me : |- alpha.example ------------------------------------ | Users:   100 (10.0%)'
    c:recv ':srv 015 me : `- beta.example ------------------------------------- | Users:   899 (89.9%)'
    c:recv ':srv 017 me :End of /MAP'
    T.eq(topo().population, {['hub.example'] = 1, ['alpha.example'] = 100, ['beta.example'] = 899}, 'flattened')
end)

T.case('sheds and drains from notices', function()
    local c = boot()
    c:recv ':alpha.example NOTICE * :*** Notice -- Module drain [0x1] loaded at 0x2'
    c:recv ':alpha.example NOTICE * :*** Notice -- Module other [0x1] loaded at 0x2'
    c:recv ':beta.example NOTICE * :*** Notice -- o!o@staff/o{o} enabled user shedding (interval: 30 seconds, reason: x)'
    T.eq(topo().drains, {['alpha.example'] = true}, 'drain')
    T.eq(topo().sheds, {['beta.example'] = 30}, 'shed')
    -- named as MODUNLOAD was given it
    c:recv ':alpha.example NOTICE * :*** Notice -- Module Drain unloaded'
    c:recv ':beta.example NOTICE * :*** Notice -- o!o@staff/o{o} disabled user shedding'
    T.eq(topo().drains, {}, 'drain cleared')
    T.eq(topo().sheds, {}, 'shed cleared')
end)

T.case('/maintenance asks every server for sheds and drains', function()
    local c = boot()
    c:recv ':srv 015 me :alpha.example[01A] ---- | Users:    10 (10%)'
    c:recv ':srv 015 me :beta.example[01B] ----- | Users:    20 (20%)'
    c:recv ':srv 017 me :End of /MAP'
    topo().drains['beta.example'] = true
    c:take()
    T.command 'maintenance'
    T.eq(c:take(), {
        'STATS E alpha.example', 'MODLIST drain alpha.example',
        'STATS E beta.example', 'MODLIST drain beta.example',
    }, 'asked both')
    -- an event due when STATS runs has a next run below 0
    c:recv ':alpha.example 249 me E :user shedding event          -1   seconds (frequency=60)'
    c:recv ':alpha.example 219 me E :End of /STATS report'
    c:recv ':alpha.example 702 me drain 0x1 extension'
    c:recv ':alpha.example 703 me :End of /MODLIST.'
    c:recv ':beta.example 219 me E :End of /STATS report'
    T.eq(topo().drains, {['alpha.example'] = true, ['beta.example'] = true}, 'beta not done yet')
    c:recv ':beta.example 703 me :End of /MODLIST.'
    T.eq(topo().sheds, {['alpha.example'] = 60}, 'sheds')
    T.eq(topo().drains, {['alpha.example'] = true}, 'drains')
    local lines = T.log_lines 'maintenance'
    T.eq(lines[#lines], 'Shedding: alpha.example; draining: alpha.example', 'summary')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('a netjoin rechecks a flagged server', function()
    local c = boot()
    topo().drains['beta.example'] = true
    c:take()
    c:recv ':hub.example NOTICE * :*** Notice -- Netjoin hub.example <-> beta.example (1S 20C)'
    local sent = c:take()
    T.ok(table.concat(sent, '\n'):find('STATS E beta.example\nMODLIST drain beta.example', 1, true),
        table.concat(sent, ' | '))
    c:recv ':beta.example 219 me E :End of /STATS report'
    c:recv ':beta.example 703 me :End of /MODLIST.'
    T.eq(topo().drains, {}, 'no longer draining')
end)

T.case('rotations come from DNS', function()
    boot()
    HUB.current.routes['topology.refresh']()
    local main = T.wait_until(function() return topo().rotations.MAIN end, 'the lookup')
    T.ok(main['127.0.0.1'] or main['::1'], 'localhost resolved')
end)

T.case('a rotation whose lookup fails keeps the addresses it had', function()
    boot()
    local callbacks = {}
    local dnslookup = snowcone.dnslookup
    T.cleanup(function() snowcone.dnslookup = dnslookup end)
    ---@diagnostic disable-next-line: duplicate-set-field
    snowcone.dnslookup = function(name, callback)
        callbacks[name] = callback
        return {cancel = function() end}
    end
    HUB.current.routes['topology.refresh']()
    callbacks.localhost(nil, '192.0.2.1', '192.0.2.2')
    callbacks['eu.invalid']('Host not found')
    T.eq({topo().rotations.MAIN, topo().rotations.EU}, {{['192.0.2.1'] = true, ['192.0.2.2'] = true}, {}},
        'one found, one not')

    HUB.current.routes['topology.refresh']()
    callbacks.localhost('Host not found (authoritative)')
    T.eq(topo().rotations.MAIN, {['192.0.2.1'] = true, ['192.0.2.2'] = true}, 'kept')
    T.eq(T.log_lines 'dns'[2], 'localhost: Host not found (authoritative)', 'and logged')
end)

T.case('feature commands need the feature', function()
    boot {features = {oper = false, admin = false, topology = false, chat = false}}
    T.command 'sync'
    local errors = T.log_lines 'error'
    T.eq(errors[#errors], 'sync needs the topology feature on test', 'refused')
end)

T.run()
