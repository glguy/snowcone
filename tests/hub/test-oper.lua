-- Ban staging and the Libera K-Line mask rules.
--
-- Run with:  snowcone tests/hub/test-oper.lua

-- A test reads what it expects to be there, and a nil fails it
---@diagnostic disable: need-check-nil

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local FakeTransport = dofile(here .. '/fake_transport.lua')
local path = require 'pl.path'

local function boot(features, labeled, ircd)
    local c = T.boot_registered {features = features, net = {ircd = ircd}, servers = true,
        caps = labeled and 'batch labeled-response' or nil}
    return c, T.require 'hub.features.oper'
end

-- The K-Lines oper.find_kline finds, as it emits them
local function found_bans()
    local list = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'oper.ban_found', 'test', function(ev)
        table.insert(list, ev.entry)
    end)
    return list
end

T.case('/oper logs in with a named credential, or the automatic ones', function()
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
        features = {admin = false, topology = false, chat = false},
        oper = {credentials = {
            {mechanism = 'password', username = 'first', password = 'p1'},
            {name = 'other', mechanism = 'password', username = 'second', password = 'p2'},
        }},
    }}}}
    local c = fake.last()
    T.register(c)

    T.eq(T.complete_args('oper ', ''), {'other', 'password'}, 'Tab offers them by name')
    T.eq(T.complete_args('oper other ', ''), {}, 'and one only')

    T.command 'oper other'
    T.eq(c:take(), {'OPER second p2'}, 'by name')
    c:recv ':srv 464 me :Password incorrect'

    T.command 'oper'
    T.eq(c:take(), {'OPER first p1'}, 'without automatic, the first credential')
    c:recv ':srv 491 me :No appropriate operator blocks were found for your host'
    T.eq(T.log_lines 'oper', {'password mismatch', 'host mismatch'}, 'outcomes logged')
end)

T.case('a credential that fails goes on to the next, and to MODE', function()
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
        oper = {automatic = {'a', 'b'}, credentials = {
            {name = 'a', mechanism = 'password', username = 'first', password = {file = '/nonexistent/oper.pass'}},
            {name = 'b', mechanism = 'password', username = 'second', password = 'p2'},
        }},
    }}}}
    local c = fake.last()
    local sent = T.register(c)
    T.eq(sent[#sent], 'OPER second p2', 'b after a fails')
    T.ok(T.log_lines('oper')[1]:find '^a: ', T.log_lines('oper')[1])
    c:recv ':srv 464 me :Password incorrect'
    T.eq(c:take(), {'MODE me'}, 'then MODE')
end)

T.case('/oper works on a network without the oper feature', function()
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
        features = {snotice = false, oper = false, admin = false, topology = false},
        oper = {credentials = {{mechanism = 'password', username = 'o', password = 'p'}}},
    }}}}
    local c = fake.last()
    T.register(c)
    T.command 'oper'
    local sent = c:take()
    T.eq(sent[#sent], 'OPER o p', 'sent')
end)

T.case('K-Line mask rules', function()
    boot()
    local masks = T.require 'hub.features.oper.masks'
    T.eq(masks('~0a000001', '10.0.0.1', '10.0.0.1'), '*@10.0.0.1', 'simple')
    T.eq(masks('user', nil, 'gateway/something/somethingelse'), '*@gateway/something/somethingelse', 'account gateway')
    T.eq(masks('user', '10.0.0.1', 'localhost.localdomain'), 'user@10.0.0.1', 'no cloak with rDNS')
    T.eq(masks('user', '10.0.0.1', '10.0.0.1'), 'user@10.0.0.1', 'no cloak no rDNS')
    T.eq(masks('~user', '10.0.0.1', 'localhost.localdomain'), '*@10.0.0.1', 'no identd')
    T.eq(masks('~user', '10.0.0.1', 'unaffiliated/spammer'), '*@10.0.0.1', 'cloak without identd')
    T.raises('Immune', masks, 'user', '127.0.0.1', 'freenode/bot/target')
    T.eq(masks('~user', '2001:470:7857:c::6667', '2001:470:7857:c::6667'), '*@2001:470:7857:c::6667', 'ipv6')
    T.eq(masks('~user', '1.2.3.4', 'gateway/vpn/provider/user'), '*@gateway/vpn/provider/user', 'VPN account')
    T.eq(masks('user', nil, 'gateway/tor-sasl/user'), '*@gateway/tor-sasl/user', 'Tor, ident ignored')
    T.raises('Spoofed', masks, 'user', nil, 'staff/host')
    T.eq(masks('~user', '10.0.0.1', 'h', true), '~user@10.0.0.1', 'trusting the username')
end)

T.case('stage, count and send a K-Line', function()
    local c, oper = boot()
    c:recv ':srv NOTICE * :*** Notice -- Client connecting: bad (~b@host.example) [192.0.2.5] {users} <acct9> [Bad]'
    local stores = T.require 'hub.features.snotice.stores'
    local entry = T.require 'hub.lib.OrderedMap'.lookup(stores.get('test').users, 'bad')
    oper.entry_to_kline('test', entry)
    T.eq(c:take(), {'TESTMASK *@192.0.2.5'}, 'TESTMASK')
    T.eq(oper.get('test').staged.mask, '*@192.0.2.5', 'staged')

    c:recv ':srv 727 me 9 9 *!*@192.0.2.5 *spam* :Local/remote clients match'
    T.eq(oper.get('test').staged.count, nil, 'the count of a mask with a realname is another')
    c:recv ':srv 727 me 2 3 *!*@192.0.2.5 * :Local/remote clients match'
    T.eq(oper.get('test').staged.count, 5, 'counted')

    oper.cycle_reason('test')
    oper.cycle_tag('test')
    T.eq(oper.reason_text('test'), 'Abuse|ticket %tagged', 'reason with a tag after |')
    oper.cycle_duration('test')
    T.eq(oper.get('test').settings.duration, '3d', 'duration cycled')

    oper.get('test').settings.add_freeze = true
    T.eq(oper.freeze_account('test'), 'acct9', 'freeze the account')
    oper.commit('test')
    T.eq(c:take(), {'KLINE 4320 *@192.0.2.5 :Abuse|ticket %tagged', 'NS FREEZE acct9 ON %tagged'}, 'sent')
    T.eq(oper.get('test').staged, nil, 'done')
    T.raises('nothing ready', oper.commit, 'test')
end)

T.case('FREEZE is for the account of the user staged, whoever has the nick since', function()
    local c, oper = boot()
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = T.require 'hub.features.snotice.stores'.get 'test'
    local function connect(address, account)
        c:recv(':srv NOTICE * :*** Notice -- Client connecting: bad (~b@' .. address .. ') ['
            .. address .. '] {users} <' .. account .. '> [Bad]')
    end
    local function exit(host, address)
        c:recv(':srv NOTICE * :*** Notice -- Client exiting: bad (~b@' .. host .. ') [Quit: ] [' .. address .. ']')
        return OrderedMap.get(S.exits, OrderedMap.last(S.exits))
    end
    oper.cycle_tag('test')
    oper.toggle_freeze('test')

    connect('192.0.2.5', 'spammer')
    local connected = OrderedMap.lookup(S.users, 'bad')
    -- a cloak set since they connected
    local exited = exit('user/spammer', '192.0.2.5')
    oper.entry_to_kline('test', connected)
    connect('198.51.100.9', 'victim')
    T.eq(oper.freeze_account('test'), 'spammer', 'the nick reused after staging')
    oper.toggle_trust('test')
    T.eq(oper.freeze_account('test'), 'spammer', 'and restaged')
    c:take()
    oper.commit('test')
    T.eq(c:take()[2], 'NS FREEZE spammer ON %tagged', 'sent')

    oper.entry_to_kline('test', exited)
    T.eq(oper.freeze_account('test'), 'spammer', 'from their exit')
    oper.entry_to_kline('test', exit('192.0.2.77', '192.0.2.77'))
    T.eq(oper.freeze_account('test'), nil, "an exit that isn't the connection known by that nick")
end)

T.case('a bad mask stages nothing', function()
    local c, oper = boot()
    oper.prepare_kline('test', 'n', 'u', 'host.example', nil)
    T.eq(oper.get('test').staged, nil, 'not staged')
    T.eq(c:take(), {}, 'nothing sent')
end)

T.case("a K-Lined user's K-Line is found with TESTKLINE", function()
    local c, oper = boot()
    local found = found_bans()
    oper.find_kline('test', {nick = 'n', user = '~u', ip = '192.0.2.7'})
    T.eq(c:take(), {'TESTKLINE ~u@192.0.2.7'}, 'probe')
    c:recv ':srv 725 me k 60 *@192.0.2.7 :reason'
    local ban = found[1]
    T.eq({ban.kind, ban.mask, ban.reason, ban.server, ban.tested.command, ban.tested.minutes},
        {'kline', '*@192.0.2.7', 'reason', 'srv', 'TESTKLINE', 60}, 'what the server said, the store holding none')
    T.eq(T.log_lines 'ban', {'K-Line *@192.0.2.7 hit n'}, 'logged, to show it again')
    T.eq(oper.get('test').staged, nil, 'nothing staged')

    -- the store's entry when it holds the K-Line in force
    c:recv ':a.example NOTICE * :*** Notice -- op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.8] [spam]'
    oper.find_kline('test', {nick = 'n', user = '~u', ip = '192.0.2.8'})
    c:take()
    c:recv ':srv 725 me k 60 *@192.0.2.8 :spam'
    local S = T.require 'hub.features.snotice.stores'.get 'test'
    T.ok(found[2] == T.require 'hub.lib.OrderedMap'.lookup(S.klines, 'kline *@192.0.2.8'), "the store's entry")

    oper.find_kline('test', {nick = 'n', user = '~u', ip = '192.0.2.9'})
    c:take()
    c:recv ':srv 726 me ~u@192.0.2.9 :No matches'
    T.eq(#found, 2, 'nothing found')
    T.eq(T.log_lines 'unkline', {'no K-Line matches ~u@192.0.2.9'}, 'said so')

    oper.stage_undline('test', '198.51.100.0/24')
    oper.commit('test')
    T.eq(c:take(), {'UNDLINE 198.51.100.0/24'}, 'undline')
end)

T.case('trusting the username restages', function()
    local c, oper = boot()
    oper.prepare_kline('test', 'n', '~u', 'h.example', '192.0.2.9')
    c:take()
    oper.toggle_trust('test')
    T.eq(oper.get('test').staged.mask, '~u@192.0.2.9', 'restaged')
    T.eq(c:take(), {'TESTMASK ~u@192.0.2.9'}, 'counted again')
end)

T.case('a labeled TESTMASK counts only its own staging', function()
    local c, oper = boot(nil, true)
    oper.prepare_kline('test', 'n', '~u', 'h.example', '192.0.2.9')
    T.eq(c:take(), {'@label=sc1 TESTMASK *@192.0.2.9'}, 'labeled')
    oper.toggle_trust('test')
    T.eq(c:take(), {'@label=sc2 TESTMASK ~u@192.0.2.9'}, 'restaged')

    c:recv '@label=sc1 :srv 727 me 7 0 *!*@192.0.2.9 * :Local/remote clients match'
    T.eq(oper.get('test').staged.count, nil, 'the old staging is not counted')
    c:recv '@label=sc2 :srv 727 me 1 1 *!~u@192.0.2.9 * :Local/remote clients match'
    T.eq(oper.get('test').staged.count, 2, 'counted')

    oper.prepare_kline('test', 'n', '~u', 'h.example', '192.0.2.11')
    c:recv '@label=sc3 :srv 723 me testmask :Insufficient oper privs'
    T.eq(oper.get('test').staged.count, nil, 'no count')
    T.eq(T.log_lines 'kline', {'no TESTMASK count for ~u@192.0.2.11'}, 'said so')
    T.eq(next(HUB.tasks), nil, 'no tasks left')
end)

T.case('an unkline by mask checks that a K-Line matches', function()
    local c, oper = boot(nil, true)
    oper.stage_unkline('test', '*@192.0.2.12')
    T.eq(c:take(), {'@label=sc1 TESTKLINE *@192.0.2.12'}, 'TESTKLINE')
    T.eq(oper.ready('test'), true, 'ready meanwhile')
    c:recv '@label=sc1 :srv 725 me k 60 *@192.0.2.12 :reason'
    T.eq(oper.get('test').staged.mask, '*@192.0.2.12', 'still staged')
    T.eq(T.log_lines 'unkline', {}, 'without a word')

    -- the best match for the address, another K-Line
    oper.stage_unkline('test', '*@192.0.2.0/24')
    c:recv '@label=sc2 :srv 725 me k 60 *@192.0.0.0/16 :reason'
    T.eq(oper.get('test').staged.mask, '*@192.0.2.0/24', 'staged still: it may be hidden')
    T.eq(T.log_lines 'unkline', {'no K-Line *@192.0.2.0/24 found; *@192.0.0.0/16 matches it'}, 'with a warning')

    oper.stage_unkline('test', '*@192.0.2.13')
    c:recv '@label=sc3 :srv 726 me *@192.0.2.13 :No matches'
    T.eq(oper.get('test').staged, nil, 'nothing to remove')
    T.eq(T.log_lines 'unkline', {
        'no K-Line *@192.0.2.0/24 found; *@192.0.0.0/16 matches it',
        'no K-Line matches *@192.0.2.13',
    }, 'said so')
end)

T.case('K-Line lookups read what Solanum answers', function()
    local c, oper = boot(nil, true)
    local found = found_bans()
    oper.find_kline('test', {nick = 'n', user = '~u', ip = '192.0.2.20'})
    c:recv '@label=sc1 :srv BATCH +b labeled-response'
    c:recv '@batch=b :srv 725 me ! 0 192.0.2.20 :Throttled'
    c:recv '@batch=b :srv 725 me K 0 *@192.0.2.20 :reason'
    c:recv ':srv BATCH -b'
    T.eq({found[1].mask, found[1].tested.minutes}, {'*@192.0.2.20', nil}, 'a permanent K-Line, after a throttle line')

    oper.find_kline('test', {nick = 'n', user = '~u', ip = '192.0.2.21'})
    c:recv '@label=sc2 :srv 725 me d 60 192.0.2.21 :dlined'
    T.eq(#found, 1, 'a D-Line is not a K-Line')
    T.eq(T.log_lines 'unkline', {'no K-Line found for ~u@192.0.2.21'}, 'said so')

    -- a D-Line may hide a K-Line under it
    oper.stage_unkline('test', '*@192.0.2.22')
    c:recv '@label=sc3 :srv 725 me d 60 192.0.2.22 :dlined'
    T.eq(oper.get('test').staged.mask, '*@192.0.2.22', 'a D-Line leaves it staged')
    oper.cancel 'test'

    oper.stage_unkline('test', '*@192.0.2.23')
    c:recv '@label=sc4 :srv BATCH +b labeled-response'
    c:recv '@batch=b :srv 725 me ! 0 192.0.2.23 :Throttled'
    c:recv '@batch=b :srv 726 me *@192.0.2.23 :No matches'
    c:recv ':srv BATCH -b'
    T.eq(oper.get('test').staged, nil, 'a throttle line is not a match')
end)

T.case('on OFTC hybrid, TESTMASK counts and TESTLINE finds K-Lines', function()
    local c, oper = boot(nil, true, 'oftc-hybrid')
    c:recv ':srv NOTICE me :Client connecting: bad (~b@host.example) [192.0.2.5] {users} [Bad]'
    local stores = T.require 'hub.features.snotice.stores'
    local entry = T.require 'hub.lib.OrderedMap'.lookup(stores.get('test').users, 'bad')
    oper.entry_to_kline('test', entry)
    T.eq(c:take(), {'@label=sc1 TESTMASK *@192.0.2.5'}, 'TESTMASK')
    c:recv '@label=sc1 :srv 724 me *@192.0.2.5 2 3 :Local/remote clients match.'
    T.eq(oper.get('test').staged.count, 5, 'counted')
    oper.get('test').settings.add_freeze = true
    T.eq(oper.freeze_account('test'), nil, 'no account to freeze')

    local found = found_bans()
    oper.find_kline('test', {nick = 'n', user = '~u', ip = '192.0.2.20'})
    T.eq(c:take(), {'TESTLINE ~u@192.0.2.20', 'ISON me'}, 'TESTLINE, not TESTKLINE, fenced')
    c:recv ':srv 725 me D 0 192.0.2.20 :dlined | '
    c:recv ':srv 725 me k 60 *@192.0.2.20 :reason | why'
    c:recv ':srv 725 me I 0 *@* :users | '
    c:recv ':srv 303 me :me'
    T.eq({found[1].mask, found[1].tested.command}, {'*@192.0.2.20', 'TESTLINE'}, 'the K-Line after a D-Line')
    T.eq(found[1].reason, 'reason|why', 'its reasons as Solanum gives them')

    oper.find_kline('test', {nick = 'n', user = '~u', ip = '192.0.2.21'})
    c:take()
    c:recv ':srv 725 me K 0 *@192.0.2.21 :spam | '
    c:recv ':srv 303 me :me'
    T.eq(found[2].reason, 'spam', 'without an oper reason, no |')

    oper.stage_unkline('test', '*@192.0.2.22')
    c:recv ':srv 725 me I 0 *@* :users | '
    c:recv ':srv 303 me :me'
    T.eq(oper.get('test').staged, nil, 'only an auth block matches')
    T.eq(T.log_lines 'unkline', {'no K-Line matches *@192.0.2.22'}, 'said so')

    oper.prepare_kline('test', 'n', '~u', 'h.example', '192.0.2.9')
    c:take()
    oper.trace('test')
    T.eq(c:take(), {}, 'no MASKTRACE')
    T.eq(T.log_lines 'oper', {'OFTC hybrid has no MASKTRACE'}, 'said so')
end)

T.case('on OFTC hybrid, a K-Line lookup reads every match up to its fence', function()
    local c, oper = boot(nil, false, 'oftc-hybrid')
    local found = found_bans()
    oper.find_kline('test', {nick = 'n', user = '~u', ip = '192.0.2.30'})
    T.eq(c:take(), {'TESTLINE ~u@192.0.2.30', 'ISON me'}, 'TESTLINE, fenced')
    c:recv ':srv 725 me D 0 192.0.2.30 :dlined | '
    c:recv ':srv 725 me I 0 *@* :users | '
    T.ok(next(HUB.tasks), 'still looking')
    c:recv ':srv 303 me :me'
    T.eq(#found, 0, 'no K-Line')
    T.eq(T.log_lines 'unkline', {'no K-Line found for ~u@192.0.2.30'}, 'said so')
    T.eq(next(HUB.tasks), nil, 'finished')

    -- a D-Line is not the K-Line an unkline checks for
    oper.stage_unkline('test', '*@192.0.2.31')
    c:take()
    c:recv ':srv 725 me D 0 192.0.2.31 :dlined | '
    c:recv ':srv 725 me I 0 *@* :users | '
    T.ok(oper.get('test').staged, 'still checking')
    c:recv ':srv 303 me :me'
    T.eq(oper.get('test').staged, nil, 'no K-Line matches')

    oper.stage_unkline('test', '*@192.0.2.32')
    c:take()
    c:recv ':srv 726 me *@192.0.2.32 :No matches'
    c:recv ':srv 303 me :me'
    T.eq(oper.get('test').staged, nil, 'nothing matches')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('on OFTC hybrid, kline looks up with WHOIS', function()
    local c = boot(nil, false, 'oftc-hybrid')
    T.command 'kline Someone'
    T.eq(c:take(), {'WHOIS Someone'}, 'WHOIS, not WHOX')
    c:recv ':srv 311 me Someone ~s host.example * :Real'
    c:recv ':srv 338 me Someone 192.0.2.10 :actually using host'
    c:recv ':srv 318 me Someone :End of /WHOIS list.'
    T.eq(c:take(), {'TESTMASK *@192.0.2.10'}, 'staged from WHOIS')
end)

T.case('staging without a connection logs instead of raising', function()
    local c, oper = boot()
    c:finish 'reset'
    oper.prepare_kline('test', 'n', '~u', 'h.example', '192.0.2.14')
    T.eq(oper.get('test').staged.mask, '*@192.0.2.14', 'staged')
    T.eq(T.log_lines 'oper', {'test is not connected'}, 'logged')
end)

T.case('kline looks up unknown users with WHO', function()
    local c = boot()
    T.command 'kline Someone'
    T.eq(c:take(), {'WHO Someone %tuihn,696'}, 'WHO')
    c:recv ':srv 354 me 696 ~s 192.0.2.10 host.example Someone'
    T.eq(c:take(), {'TESTMASK *@192.0.2.10'}, 'staged from WHO')
end)

T.case('kline stages a mask as typed and counts it', function()
    local c, oper = boot()
    T.command 'kline *@192.0.2.0/24'
    T.eq(c:take(), {'TESTMASK *@192.0.2.0/24'}, 'counted')
    c:recv ':srv 727 me 3 0 *!*@192.0.2.0/24 * :Local/remote clients match'
    local staged = oper.get('test').staged
    T.eq({staged.action, staged.mask, staged.nick, staged.count}, {'kline', '*@192.0.2.0/24', nil, 3}, 'staged')
    T.eq(oper.freeze_account('test'), nil, 'no user, no FREEZE')

    oper.commit('test')
    local sent = c:take()
    T.ok(sent[1]:find('^KLINE %d+ %*@192%.0%.2%.0/24 :'), sent[1])

    for _, bad in ipairs {'nick!u@h', 'u@h@h', '@h', 'u@'} do
        T.command('kline ' .. bad)
        T.eq(oper.get('test').staged, nil, 'refused: ' .. bad)
    end
    T.eq(c:take(), {}, 'nothing sent for those')
end)

T.case('kline without a connection says so', function()
    local c = boot()
    c:finish 'reset'
    T.command 'kline Someone'
    local found
    for _, line in ipairs(T.log_lines()) do
        T.ok(not line:find 'attempt to index', 'no crash: ' .. line)
        found = found or line:find('test is not connected', 1, true) ~= nil
    end
    T.ok(found, 'not connected reported')
end)

T.case('the servers file reaches oper without the topology feature', function()
    local _, oper = boot {'oper', 'snotice'}
    T.eq(oper.reasons('test')[2].name, 'abuse', 'reasons from the file')
end)

T.case('an empty reason list falls back to a default', function()
    local _, oper = boot()
    T.require 'hub.net.manager'.servers('test').kline_reasons = {}
    oper.cycle_reason 'test'
    T.eq(oper.reason_text 'test', 'You are banned.', 'default reason')
end)

T.case('durations', function()
    local _, oper = boot()
    T.eq(oper.parse_duration '1d', 1440, '1d')
    T.eq(oper.parse_duration '1w 2h', 10200, '1w 2h')
    T.eq(oper.parse_duration 'soon', nil, 'nonsense')
    T.eq(oper.parse_duration '99999999999999999999d', nil, 'too large')
    T.eq(oper.parse_duration '9999999999999999Y', nil, 'past a hundred years')
    T.eq(oper.parse_duration '-1d 2d', nil, 'no negatives')
    T.eq(oper.pretty_duration(90), '1.5 h', 'pretty')
    T.command 'duration 2 d'
    T.eq(oper.get('test').settings.duration, '2d', '/duration')
end)

T.case('the admin feature MODLISTs as a listing, and sends the other module commands', function()
    local c = boot {'snotice', 'oper', 'admin'}
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    T.command 'modlist'
    T.command 'modlist m_*'
    T.command 'modlist * far.example'
    T.eq(c:take(), {'MODLIST', 'MODLIST m_*', 'MODLIST * far.example'}, 'sent')
    c:recv ':srv 702 me m_away 0x7f0000001000 builtin (core) :[Version <none>] [Description: Provides AWAY]'
    c:recv ':srv 703 me :End of /MODLIST.'
    c:recv ':srv 702 me m_ban 0x7f0000002000 builtin :[Version <none>] [Description: Provides BAN]'
    c:recv ':srv 703 me :End of /MODLIST.'
    c:recv ':far.example 702 me sno_x 0x1 extension :[Version 1] [Description: x]'
    c:recv ':far.example 703 me :End of /MODLIST.'
    T.eq({events[1].listing.kind, #events[1].listing.messages}, {'modlist', 1}, 'ours')
    T.eq(events[2].listing.command, 'MODLIST m_*', 'with a pattern')
    T.eq({events[3].listing.command, events[3].listing.messages[1][2]}, {'MODLIST * far.example', 'sno_x'},
        "a server's")
    T.eq(T.log_lines 'modlist', {'MODLIST: 1 reply', 'MODLIST m_*: 1 reply', 'MODLIST * far.example: 1 reply'},
        'a line each')

    -- refused for the admin privilege: no end follows
    T.command 'modlist'
    c:take()
    c:recv ':srv 723 me admin :Insufficient oper privs'
    T.eq(last 'modlist', 'MODLIST: Insufficient oper privs', 'fails at once')
    T.eq(next(HUB.tasks), nil, 'finished')

    T.command 'modlist * *.example'
    T.command 'modlist a b c'
    T.eq(c:take(), {}, 'a mask of servers, or three words, sends nothing')
    T.ok(T.log_lines 'error'[1]:find 'one server', 'and says why')

    for _, line in ipairs {'modload extensions/ip_cloaking.so', 'modload m_foo.so *.example', 'modunload m_foo.so',
        'modreload m_foo.so far.example', 'modrestart', 'modrestart far.example'}
    do
        T.command(line)
    end
    T.eq(c:take(), {'MODLOAD extensions/ip_cloaking.so', 'MODLOAD m_foo.so *.example', 'MODUNLOAD m_foo.so',
        'MODRELOAD m_foo.so far.example', 'MODRESTART', 'MODRESTART far.example'}, 'as typed')
end)

T.case('the admin feature sends the server commands as Solanum reads them', function()
    local c = boot {'snotice', 'oper', 'admin'}
    for _, line in ipairs {
        'serverconnect a.example', 'serverconnect a.example 7000', 'serverconnect a.example b.example',
        'serverconnect a.example 0 b.example', 'serverconnect a.example 7000 b.example', 'serverquit a.example', 'serverquit a.example going away',
        'serverrehash', 'serverrehash motd', 'serverrehash *.example', 'serverrehash bans a.example',
        'serverdie a.example', 'serverrestart a.example', 'grant bob admin', 'grant bob deoper', 'dehelper bob',
        'shedding a.example 30 draining for maintenance', 'shedding a.example off',
    } do
        T.command(line)
    end
    T.eq(c:take(), {'CONNECT a.example', 'CONNECT a.example 7000', 'CONNECT a.example 0 b.example',
        'CONNECT a.example 0 b.example',
        'CONNECT a.example 7000 b.example', 'SQUIT a.example', 'SQUIT a.example :going away',
        'REHASH', 'REHASH MOTD', 'REHASH *.example', 'REHASH BANS a.example',
        'DIE a.example a.example', 'RESTART a.example a.example', 'GRANT bob admin', 'GRANT bob deoper',
        'DEHELPER bob', 'SHEDDING a.example 30 :draining for maintenance', 'SHEDDING a.example OFF'}, 'sent')

    for _, line in ipairs {'serverrehash nonsense', 'serverdie *.example', 'serverconnect a.example b.example 7000',
        'serverconnect a.example 70000', 'shedding *.example 30 x', 'shedding a.example 2 x', 'shedding a.example 30',
        'shedding a.example off now'}
    do
        T.command(line)
    end
    T.eq(c:take(), {}, 'refused before anything goes out')
    T.eq(#T.log_lines 'error', 8, 'each says why')
    T.ok(T.log_lines 'error'[1]:find('not a REHASH option: nonsense (BANS,', 1, true), 'naming the options')
end)

T.case('without the admin feature the module commands are refused, and hybrid has none', function()
    local c = boot {'snotice', 'oper'}
    T.command 'modlist'
    T.eq(c:take(), {}, 'nothing sent')
    T.ok(T.log_lines 'error'[1]:find 'needs the admin feature', 'needs the feature')

    c = boot({'snotice', 'oper', 'admin'}, false, 'oftc-hybrid')
    T.command 'modunload m_foo.so'
    T.eq(c:take(), {}, 'nothing sent on hybrid')
    T.ok(T.log_lines 'error'[1]:find 'OFTC hybrid has no MODUNLOAD', 'and says why')
end)

T.case('on OFTC hybrid, /shedding spares operators', function()
    local c = boot({'snotice', 'oper', 'admin'}, false, 'oftc-hybrid')
    T.command 'shedding a.example 30 draining for maintenance'
    T.command 'shedding a.example 30 maintenance'
    T.command 'shedding a.example off'
    T.eq(c:take(), {'SHEDDING a.example 30 0 :draining for maintenance', 'SHEDDING a.example 30 0 maintenance',
        'SHEDDING a.example OFF'}, 'sent')
    T.eq(T.log_lines 'error', {}, 'none refused')
    for _, line in ipairs {'shedding a.example 30', 'shedding a.example 1e2 x', 'shedding a.example 0x1E x'} do
        T.command(line)
    end
    T.eq(c:take(), {}, 'nothing sent without a reason, or for a rate the server would misread')
    T.eq(#T.log_lines 'error', 3, 'and each says why')
end)

T.case('the ban commands send their lines as the server reads them', function()
    local c = boot({'chat', 'snotice', 'oper'})
    for _, line in ipairs {
        'unkline *@192.0.2.1', 'unkline ~u@h.example ON leaf.*',
        'dline 192.0.2.0/24', 'dline 1d12h 2001:db8::/32 on leaf.* proxy | open proxy',
        'undline 192.0.2.0/24 ON leaf.*',
        'xline 1w *bot\\s* spam bots', 'xline *bot* ON',
        'unxline *bot* ON leaf.*',
        'resv 60 #spam no', 'unresv #spam',
        'wallops hello all', 'operwall hello opers',
    } do
        T.command(line)
    end
    T.eq(c:take(), {
        'UNKLINE *@192.0.2.1', 'UNKLINE ~u@h.example ON leaf.*',
        'DLINE 192.0.2.0/24', 'DLINE 1d12h 2001:db8::/32 ON leaf.* :proxy | open proxy',
        'UNDLINE 192.0.2.0/24 ON leaf.*',
        'XLINE 1w *bot\\s* :spam bots', 'XLINE *bot* ON',
        'UNXLINE *bot* ON leaf.*',
        'RESV 60 #spam no', 'UNRESV #spam',
        'WALLOPS :hello all', 'OPERWALL :hello opers',
    }, 'sent')
    T.eq(T.log_lines 'error', {}, 'none refused')

    -- what the server would refuse with only a notice
    for _, line in ipairs {
        'unkline nobody', 'dline 1d', 'dline host.example', 'dline 192.0.2.0/33', 'dline ::1',
        'undline 192.0.2.*', 'xline *bot*', 'resv 30 #x', 'unxline *bot* ON', 'unresv #a #b',
    } do
        T.command(line)
    end
    T.eq(c:take(), {}, 'nothing sent')
    T.eq(T.log_lines 'error', {
        '/unkline: not a user@host or host: nobody',
        '/dline: no target after the duration 1d',
        '/dline: not an address[/prefix]: host.example',
        '/dline: a prefix past the address: 192.0.2.0/33',
        '/dline: an address can\'t start with ":": ::1',
        '/undline: not an address[/prefix]: 192.0.2.*',
        '/xline: XLINE needs a reason',
        '/resv: RESV needs a reason',
        '/unxline: no server after ON',
        '/unresv: more than UNRESV takes: #b',
    }, 'each says why')

    local lines = T.require 'hub.features.oper.lines'
    T.eq({lines.solanum_duration '30', lines.solanum_duration '1d12h', lines.solanum_duration '2w3',
        lines.solanum_duration '1d12', lines.solanum_duration '1y', lines.solanum_duration '-5',
        lines.solanum_duration 'd'}, {true, true, true, true, false, false, false}, 'durations as valid_temp_time reads them')
end)

T.case('the ban commands send what can go, and refuse a ":" before the last parameter', function()
    local c = boot({'chat', 'snotice', 'oper'})
    for _, line in ipairs {
        'unkline ::1', 'unkline ::1 ON leaf.*', 'unkline u@::1 ON leaf.*',
        'undline ::1', 'undline 192.0.2.0/33', 'dline 192.0.2.1 ON', 'dline 192.0.2.1 ON leaf.*',
    } do
        T.command(line)
    end
    T.eq(c:take(), {
        'UNKLINE *@::1', 'UNKLINE *@::1 ON leaf.*', 'UNKLINE u@::1 ON leaf.*',
        'UNDLINE :::1', 'UNDLINE 192.0.2.0/33', 'DLINE 192.0.2.1 ON', 'DLINE 192.0.2.1 ON leaf.*',
    }, 'a host alone as *@host before ON; a prefix past the address is UNDLINE\'s to clamp; ON alone the reason')
    T.eq(T.log_lines 'error', {}, 'none refused')

    for _, line in ipairs {
        'undline ::1 ON leaf.*', 'xline :foo bar', 'resv :x r', 'dline 192.0.2.1 ON :s r', 'unresv #a ON :s x',
        'wallops', 'wallops  ',
    } do
        T.command(line)
    end
    T.eq(c:take(), {}, 'nothing sent')
    local errors = T.log_lines 'error'
    T.eq({table.unpack(errors, 1, 5)}, {
        '/undline: ::1 can\'t start with ":" before the last parameter',
        '/xline: :foo can\'t start with ":" before the last parameter',
        '/resv: :x can\'t start with ":" before the last parameter',
        '/dline: :s can\'t start with ":" before the last parameter',
        '/unresv: more than UNRESV takes: x',
    }, 'each says why')
    T.eq(#errors, 7, 'and wallops needs its text')
    T.ok(errors[6]:find('wallops', 1, true) and errors[7]:find('wallops', 1, true), 'twice')

    local lines = T.require 'hub.features.oper.lines'
    local cases = {
        {'192.0.2.0/24', true, 'ip'}, {'192.0.2.0/33', true, 'error'}, {'192.0.2.0/33', false, 'ip'},
        {'192.0.2.0/24x', true, 'error'}, {'192.0.2.0/', true, 'host'}, {'192.0.2.0/x', false, 'host'},
        {'2001:db8::/128', true, 'ip'}, {'2001:db8::/129', true, 'error'}, {'192.0.2.*', true, 'host'},
        {'host.example', true, 'host'}, {'nodots', true, 'host'}, {'::1', true, 'ip'},
    }
    for _, case in ipairs(cases) do
        T.eq(lines.netmask(case[1], case[2]), case[3], case[1] .. (case[2] and ' strict' or ' lax'))
    end
end)

T.case('on OFTC hybrid a duration is minutes', function()
    local c = boot({'chat', 'snotice', 'oper'}, false, 'oftc-hybrid')
    T.command 'resv 60 #spam no'
    T.command 'resv 1d #spam no'
    T.eq(c:take(), {'RESV 60 #spam no', 'RESV 1d :#spam no'}, '1d is the target')
end)

T.case('KILL sends a nick and its reason', function()
    local c = boot({'chat', 'snotice', 'oper'})
    T.command 'kill bob spamming the network'
    T.command 'kill bob'
    T.eq(c:take(), {'KILL bob :spamming the network', 'KILL bob'}, 'sent')
end)

T.case('Tab offers servers, tags and the admin commands\' keywords', function()
    local c = boot()
    local servers = {'alpha.example', 'beta.example', 'hub.example'}
    T.eq(T.complete_args('serverdie ', ''), servers, "the servers file's servers")
    c:recv ':srv 015 me :new.example[01X] ---- | Users: 5'
    c:recv ':srv 017 me :End of /MAP'
    T.eq(T.complete_args('lusers ', 'n'), {'new.example'}, "and MAP's")
    c:recv ':srv 364 me linked.example hub.example :1 Linked'
    c:recv ':srv 365 me * :End of /LINKS list.'
    T.eq(T.complete_args('lusers ', 'l'), {'linked.example'}, "and LINKS's")
    T.eq(T.complete_args('stats ', ''), {}, 'nothing for a STATS letter')
    T.eq(T.complete_args('stats k ', 'a'), {'alpha.example'}, 'the server after it')
    T.eq(T.complete_args('trace ', 'A'), {'alpha.example'}, 'a target, in any case')
    T.eq(T.complete_args('trace ', 'bob'), nil, 'else the default, for a nick')
    T.eq(T.complete_args('etrace ', '-v'), {'-v4', '-v6'}, "ETRACE's options")
    T.eq(T.complete_args('etrace ', 'b'), nil, 'or a nick')
    T.eq(T.complete_args('modunload m_foo ', 'b'), {'beta.example'}, 'a module command\'s server')
    T.eq(T.complete_args('serverconnect alpha.example 0 ', 'h'), {'hub.example'}, 'the server to connect from')
    T.eq(T.complete_args('serverconnect alpha.example ', 'h'), {'hub.example'}, 'or in place of the port')
    T.eq(T.complete_args('serverconnect alpha.example hub.example ', ''), {}, 'but nothing after that')
    T.eq(T.complete_args('serverquit alpha.example ', 'b'), nil, 'the reason is the default\'s')
    T.eq(T.complete_args('serverrehash ', 'B'), {'BANS', 'beta.example'}, 'REHASH options and servers')
    T.eq(T.complete_args('serverrehash MOTD ', 'h'), {'hub.example'}, 'the server after an option')
    T.eq(T.complete_args('serverrehash hub.example ', ''), {}, 'nothing after a server')
    T.eq(T.complete_args('shedding alpha.example ', 'o'), {'OFF'}, 'OFF for a rate')
    T.eq(T.complete_args('shedding alpha.example 60 ', 'b'), nil, 'the reason is the default\'s')
    T.eq(T.complete_args('shedding alpha.example off ', ''), {}, 'but OFF takes none')
    T.eq(T.complete_args('grant bob ', 'd'), {'deoper'}, 'deoper for a privilege set')
    T.eq(T.complete_args('grant ', 'b'), nil, 'the nick is the default\'s')
    T.eq(T.complete_args('grant bob deoper ', ''), {}, 'nothing after the set')
    T.eq(T.complete_args('tag ', ''), {'tagged'}, "the servers file's tags")
    T.command 'tag mine'
    T.eq(T.complete_args('tag ', ''), {'mine', 'tagged'}, 'and those added')
    T.eq(T.complete_args('unkline *@bad.example ON ', 'a'), {'alpha.example'}, 'a server after ON')
    T.eq(T.complete_args('resv 1d #bad on ', 'h'), {'hub.example'}, 'ON in any case, after a duration')
    T.eq(T.complete_args('dline 1.2.3.4 ON ', 'b'), {'beta.example'}, 'with an optional reason too')
    T.eq(T.complete_args('unkline ON ', ''), nil, 'an ON that is the target is not one')
    T.eq(T.complete_args('resv #bad ', 'O'), nil, 'the reason is the default\'s')
    T.eq(T.complete_args('xline bad ON alpha.example ', ''), nil, 'past the server too')
end)

T.case('Tab offers the servers MAP showed only while the topology feature runs', function()
    local c = boot()
    c:recv ':srv 015 me :new.example[01X] ---- | Users: 5'
    c:recv ':srv 017 me :End of /MAP'
    T.eq(T.complete_args('lusers ', 'n'), {'new.example'}, "MAP's")
    T.ok(T.reload {config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
        servers_file = path.abspath(here .. '/fixtures/servers.toml'),
        features = {topology = false, chat = false},
    }}}})
    T.eq(T.complete_args('lusers ', 'n'), {}, 'not after a reload turns it off')
    T.eq(T.complete_args('lusers ', 'a'), {'alpha.example'}, "but the servers file's")
end)

T.case('on OFTC hybrid, Tab offers only what hybrid takes', function()
    boot(nil, false, 'oftc-hybrid')
    T.eq(T.complete_args('serverrehash ', ''), {'DNS', 'FDLIMIT', 'MOTD', 'OMOTD'}, "hybrid's options, no servers")
    T.eq(T.complete_args('serverrehash MOTD ', ''), {}, 'and no server after one')
    T.eq(T.complete_args('serverdie ', ''), {}, 'DIE and RESTART stop only ours')
end)


T.case('/testline shows its matches as a listing', function()
    local c = boot({'chat', 'snotice', 'oper'}, false)
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    -- throttles come before the ban that ends it
    T.command 'testline ~u@192.0.2.40'
    T.eq(c:take(), {'TESTLINE ~u@192.0.2.40'}, 'sent')
    c:recv ':srv 725 me ! 5 192.0.2.40 :Throttled'
    c:recv ':srv 725 me k 60 *@192.0.2.40 :spam|by alice'
    T.eq({events[1].listing.kind, #events[1].listing.messages}, {'testline', 2}, 'the throttle and the K-Line')

    -- the auth block when no ban matches
    T.command 'testline ~u@192.0.2.41'
    c:take()
    c:recv ':srv 215 me I users * *@* 0 users :'
    T.eq({events[2].listing.command, #events[2].listing.messages}, {'TESTLINE ~u@192.0.2.41', 1}, 'the auth block')

    T.command 'testline #nothing'
    c:take()
    c:recv ':srv 726 me #nothing :No matches'
    T.eq(last 'testline', 'TESTLINE #nothing: No matches', 'nothing matches')

    T.command 'testline ~u@192.0.2.42'
    c:take()
    c:recv ':srv 723 me testline :Insufficient oper privs'
    T.eq(last 'testline', 'TESTLINE ~u@192.0.2.42: Insufficient oper privs', 'refused')
    T.eq(#events, 2, 'no listing for those')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('on OFTC hybrid, /testline is fenced by an ISON', function()
    for _, labeled in ipairs {false, true} do
        local c = boot({'chat', 'snotice', 'oper'}, labeled, 'oftc-hybrid')
        local events = {}
        T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)

        T.command 'testline ~u@192.0.2.50'
        T.command 'testline ~u@192.0.2.51'
        T.eq(c:take(), {'TESTLINE ~u@192.0.2.50', 'ISON me', 'TESTLINE ~u@192.0.2.51', 'ISON me'}, 'unlabeled, fenced')
        -- a K-Line comes twice, with no auth block after
        c:recv ':srv 725 me D 0 192.0.2.50 :dlined | '
        c:recv ':srv 725 me k 60 *@192.0.2.50 :reason | why'
        c:recv ':srv 725 me k 60 *@192.0.2.50 :reason | why'
        T.eq(#events, 0, 'waits for the fence')
        c:recv ':srv 303 me :me'
        T.eq({events[1].listing.command, #events[1].listing.messages}, {'TESTLINE ~u@192.0.2.50', 3}, 'every match')
        c:recv ':srv 725 me I 0 *@* :users | '
        c:recv ':srv 303 me :me'
        T.eq({events[2].listing.command, #events[2].listing.messages}, {'TESTLINE ~u@192.0.2.51', 1}, 'the second')
        T.eq(next(HUB.tasks), nil, 'finished')
    end
end)

T.case('/testkline shows the ban that matches as a listing', function()
    local c = boot({'chat', 'snotice', 'oper'}, false)
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    -- throttles come before the ban that ends it
    T.command 'testkline ~u@192.0.2.40'
    T.eq(c:take(), {'TESTKLINE ~u@192.0.2.40'}, 'sent')
    c:recv ':srv 725 me ! 5 192.0.2.40 :Throttled'
    c:recv ':srv 725 me d 60 192.0.2.40 :spam|by alice'
    T.eq({events[1].listing.kind, #events[1].listing.messages}, {'testkline', 2}, 'the throttle and the D-Line')

    -- queued with TESTLINE, whose replies it shares
    T.command 'testline ~u@192.0.2.41'
    T.command 'testkline ~u@192.0.2.41'
    T.eq(c:take(), {'TESTLINE ~u@192.0.2.41', 'TESTKLINE ~u@192.0.2.41'}, 'both sent')
    c:recv ':srv 215 me I users * *@* 0 users :'
    c:recv ':srv 726 me ~u@192.0.2.41 :No matches'
    T.eq({events[2].listing.command, #events[2].listing.messages}, {'TESTLINE ~u@192.0.2.41', 1}, "TESTLINE's")
    T.eq(last 'testkline', 'TESTKLINE ~u@192.0.2.41: No matches', "TESTKLINE's")

    T.command 'testkline ~u@192.0.2.42'
    c:take()
    c:recv ':srv 723 me testline :Insufficient oper privs'
    T.eq(last 'testkline', 'TESTKLINE ~u@192.0.2.42: Insufficient oper privs', 'refused')
    T.eq(#events, 2, 'no listing for those')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('on OFTC hybrid, /testkline says there is none', function()
    local c = boot({'chat', 'snotice', 'oper'}, false, 'oftc-hybrid')
    T.command 'testkline ~u@192.0.2.50'
    T.eq(c:take(), {}, 'nothing sent')
    T.ok(T.log_lines 'error'[1]:find 'OFTC hybrid has no TESTKLINE', 'and says why')
end)

T.case('/testgecos shows the X-Line that matches as a listing', function()
    local c = boot({'chat', 'snotice', 'oper'}, false)
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    T.command 'testgecos bad bot'
    T.eq(c:take(), {'TESTGECOS :bad bot'}, 'sent, spaces and all')
    c:recv ':srv 725 me X 0 bad* :spambot'
    T.eq({events[1].listing.kind, #events[1].listing.messages}, {'testgecos', 1}, 'the X-Line')

    T.command 'testgecos fine'
    c:take()
    c:recv ':srv 726 me fine :No matches'
    T.eq(last 'testgecos', 'TESTGECOS fine: No matches', 'nothing matches')

    T.command 'testgecos other'
    c:take()
    c:recv ':srv 723 me testline :Insufficient oper privs'
    T.eq(last 'testgecos', 'TESTGECOS other: Insufficient oper privs', 'refused')
    T.eq(#events, 1, 'no listing for those')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('on OFTC hybrid, /testgecos is fenced like /testline', function()
    local c = boot({'chat', 'snotice', 'oper'}, true, 'oftc-hybrid')
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)

    T.command 'testline ~u@192.0.2.60'
    T.command 'testgecos bad*'
    T.eq(c:take(), {'TESTLINE ~u@192.0.2.60', 'ISON me', 'TESTGECOS bad*', 'ISON me'}, 'unlabeled, fenced')
    c:recv ':srv 725 me I 0 *@* :users | '
    c:recv ':srv 303 me :me'
    c:recv ':srv 725 me X 0 bad* :spambot | '
    c:recv ':srv 303 me :me'
    T.eq({events[1].listing.command, #events[1].listing.messages}, {'TESTLINE ~u@192.0.2.60', 1}, "TESTLINE's")
    T.eq({events[2].listing.command, #events[2].listing.messages}, {'TESTGECOS bad*', 1}, "TESTGECOS's")
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('on OFTC hybrid, no matches waits for its fence', function()
    local c = boot({'chat', 'snotice', 'oper'}, false, 'oftc-hybrid')
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    T.command 'testline ~u@192.0.2.1'
    T.command 'testgecos nobody'
    T.command 'testline ~u@192.0.2.2'
    c:take()
    c:recv ':srv 726 me ~u@192.0.2.1 :No matches'
    c:recv ':srv 303 me :me'
    T.eq(last 'testline', 'TESTLINE ~u@192.0.2.1: No matches', 'the first')
    c:recv ':srv 726 me nobody :No matches'
    c:recv ':srv 303 me :me'
    T.eq(last 'testgecos', 'TESTGECOS nobody: No matches', 'the second')
    c:recv ':srv 725 me K 0 *@192.0.2.2 :reason | '
    c:recv ':srv 303 me :me'
    T.eq({events[1].listing.command, #events[1].listing.messages}, {'TESTLINE ~u@192.0.2.2', 1}, 'the third, its own')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('/testline and /testkline refuse a mask Solanum only notices', function()
    local c = boot({'chat', 'snotice', 'oper'}, false)
    for _, bad in ipairs {'~u@', 'nick!', 'n!u@'} do
        T.command('testline ' .. bad)
        T.command('testkline ' .. bad)
    end
    T.eq(c:take(), {}, 'nothing sent')
    local errors = T.log_lines 'error'
    T.eq(#errors, 6, 'each refused')
    local i = 0
    for _, bad in ipairs {'~u@', 'nick!', 'n!u@'} do
        for _, command in ipairs {'TESTLINE', 'TESTKLINE'} do
            i = i + 1
            T.ok(errors[i]:find('not a mask ' .. command .. ' takes: ' .. bad, 1, true), errors[i])
        end
    end
    T.command 'testline #chan'
    T.command 'testkline 192.0.2.1'
    T.command 'testline nick!@192.0.2.1'
    T.eq(c:take(), {'TESTLINE #chan', 'TESTKLINE 192.0.2.1', 'TESTLINE nick!@192.0.2.1'}, 'these are sent')
end)

T.case('unkline lookups queue with /testline', function()
    for _, hybrid in ipairs {false, true} do
        local c, oper = boot({'chat', 'snotice', 'oper'}, false, hybrid and 'oftc-hybrid' or nil)
        local events = {}
        T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
        local fence = hybrid and {':srv 303 me :me'} or {}

        oper.stage_unkline('test', '*@192.0.2.9')
        T.command 'testline ~u@192.0.2.4'
        c:take()
        c:recv ':srv 725 me K 0 *@192.0.2.9 :reason | '
        for _, l in ipairs(fence) do c:recv(l) end
        T.eq(oper.get('test').staged.mask, '*@192.0.2.9', 'the lookup has its K-Line')
        T.eq(#events, 0, 'not the listing')
        c:recv(hybrid and ':srv 725 me I 0 *@* :users | ' or ':srv 215 me I users * *@* 0 users :')
        for _, l in ipairs(fence) do c:recv(l) end
        T.eq({events[1].listing.command, #events[1].listing.messages}, {'TESTLINE ~u@192.0.2.4', 1}, 'its own')
        T.eq(next(HUB.tasks), nil, 'finished')
    end
end)

T.case('on OFTC hybrid, /testline sends masks with empty parts', function()
    local c = boot({'chat', 'snotice', 'oper'}, false, 'oftc-hybrid')
    T.command 'testline ~u@'
    T.command 'testline nick!'
    T.eq(c:take(), {'TESTLINE ~u@', 'ISON me', 'TESTLINE nick!', 'ISON me'}, 'hybrid takes an empty part as *')
end)

T.case('with labels, each of /testline, /testkline and /testgecos reads its own reply', function()
    local c = boot({'chat', 'snotice', 'oper'}, true)
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    T.command 'testline ~u@192.0.2.70'
    T.command 'testkline ~u@192.0.2.71'
    T.command 'testgecos bad*'
    T.command 'testkline ~u@192.0.2.72'
    T.command 'testline ~u@192.0.2.73'
    T.eq(c:take(), {'@label=sc1 TESTLINE ~u@192.0.2.70', '@label=sc2 TESTKLINE ~u@192.0.2.71',
        '@label=sc3 TESTGECOS bad*', '@label=sc4 TESTKLINE ~u@192.0.2.72', '@label=sc5 TESTLINE ~u@192.0.2.73'},
        'labeled, nothing fenced')

    -- answered out of order: the label says whose
    c:recv '@label=sc2 :srv BATCH +b labeled-response'
    c:recv '@batch=b :srv 725 me ! 5 192.0.2.71 :Throttled'
    c:recv '@batch=b :srv 725 me k 60 *@192.0.2.71 :spam|by alice'
    c:recv ':srv BATCH -b'
    c:recv '@label=sc1 :srv 215 me I users * *@* 0 users :'
    c:recv '@label=sc3 :srv 725 me X 0 bad* :spambot'
    local shown = {}
    for _, ev in ipairs(events) do
        table.insert(shown, {ev.listing.kind, ev.listing.command, #ev.listing.messages})
    end
    T.eq(shown, {{'testkline', 'TESTKLINE ~u@192.0.2.71', 2}, {'testline', 'TESTLINE ~u@192.0.2.70', 1},
        {'testgecos', 'TESTGECOS bad*', 1}}, 'the throttle and K-Line, the auth block, the X-Line')

    c:recv '@label=sc4 :srv 726 me ~u@192.0.2.72 :No matches'
    T.eq(last 'testkline', 'TESTKLINE ~u@192.0.2.72: No matches', 'nothing matches')
    c:recv '@label=sc5 :srv 723 me testline :Insufficient oper privs'
    T.eq(last 'testline', 'TESTLINE ~u@192.0.2.73: Insufficient oper privs', 'refused')
    T.eq(#events, 3, 'no table for those')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('while a network is down a nick in the store can be staged, but not looked up or sent', function()
    local c, oper = boot()
    c:recv ':srv 221 me +o'
    c:recv ':a.example NOTICE * :*** Notice -- Client connecting: known (u@h.example) [192.0.2.1] {users} <*> [g]'
    T.eq({oper.can_kline_nick('test', 'Someone'), oper.can_send 'test'}, {true, false}, 'connected, nothing staged')
    T.eq(oper.can_kline_nick('nowhere', 'known'), false, 'not without the feature')
    oper.kline_nick('test', 'known')
    T.eq(oper.can_send 'test', true, 'staged')
    c:recv ':srv 221 me +i'
    T.eq({oper.can_send 'test', oper.can_kline_nick('test', 'known')}, {false, true},
        'without operator status it can be staged, not sent')
    c:recv ':srv 221 me +o'
    c:finish 'reset'
    T.eq({oper.can_kline_nick('test', 'Someone'), oper.can_kline_nick('test', 'known')}, {false, true},
        'a lookup needs the server')
    T.eq(oper.can_send 'test', false, 'and so does sending')
end)

T.case('kline stages nothing for a spoofed user, whose address the server gives as 0', function()
    local c, oper = boot()
    T.command 'kline Someone'
    c:take()
    c:recv ':srv 354 me 696 ~u 0 staff/someone Someone'
    T.eq(oper.get('test').staged, nil, 'no *@0')
    T.ok(table.concat(T.log_lines(), '\n'):find('Spoofed IP address', 1, true), 'and says why')
end)

T.run()
