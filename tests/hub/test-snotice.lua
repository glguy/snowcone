-- Golden replay of server notices.
--
-- Each fixtures/*.log is replayed through a fake network with the snotice
-- feature; the snote events must equal fixtures/*.expected.lua.
-- snotes-live.log comes from a live network through
-- tests/hub/tools/anonymize-snotes.lua; snotes-synthetic.log is written by
-- hand, for notices that didn't occur. tests/hub/tools/expect-snotes.lua
-- writes the expectations as the parser reads the notices, and its diff
-- is checked by hand.
--
-- Run with:  snowcone tests/hub/test-snotice.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local FakeTransport = dofile(here .. '/fake_transport.lua')

local fixtures = {'snotes-live', 'snotes-synthetic'}

-- Notice names the fixtures must cover between them
local required = {
    'connect', 'disconnect', 'nick', 'kline', 'xline', 'dline', 'resv',
    'filter', 'kline_active', 'dline_active', 'xline_active', 'expired', 'removed',
    'rejected', 'netsplit', 'netjoin', 'kill', 'newmaxlocal', 'flooder',
    'spambot', 'targetchange', 'create_channel', 'operspy', 'override',
    'toomany', 'badlogin', 'oper', 'grant', 'ungrant', 'modload',
    'modunload', 'shedding_on', 'shedding_off', 'ban_added', 'ban_removed',
    'filtering_enabled', 'filtering_disabled', 'filtering_loaded', 'rehash_motd', 'rehash_config',
}

local function boot(features)
    return (T.boot_registered {features = features})
end

local function record(topic)
    local seen = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, topic, 'test', function(ev)
        table.insert(seen, ev)
    end)
    return seen
end

local function lines_of(name)
    local lines = {}
    for line in io.lines(here .. '/fixtures/' .. name .. '.log') do
        if line ~= '' and line:sub(1, 1) ~= '#' then
            table.insert(lines, line)
        end
    end
    return lines
end

local covered = {}

for _, name in ipairs(fixtures) do
    T.case('replay ' .. name, function()
        local c = boot {'snotice'}
        local events = record 'snote'
        local expected = dofile(here .. '/fixtures/' .. name .. '.expected.lua')
        local lines = lines_of(name)
        T.eq(#lines, #expected, 'one expectation per line')

        for i, line in ipairs(lines) do
            local before = #events
            c:recv(line)
            local want = expected[i]
            if want then
                T.eq(#events, before + 1, 'event for line ' .. i)
                local got = events[#events]
                T.eq(got.net, 'test', 'network')
                T.ok(got.timestamp, 'timestamp')
                T.eq(os.date('!%H:%M:%S', got.epoch), got.time, 'epoch, the same time')
                got.net, got.timestamp, got.epoch = nil, nil, nil
                T.eq(got, want, 'line ' .. i .. ': ' .. line)
                covered[want.name] = true
            else
                T.eq(#events, before, 'no event for line ' .. i .. ': ' .. line)
            end
        end
    end)
end

T.case('fixtures cover every notice', function()
    local missing = {}
    for _, name in ipairs(required) do
        if not covered[name] then table.insert(missing, name) end
    end
    T.eq(missing, {}, 'notices without a fixture')
end)

T.case('per-name events, and nothing without the feature', function()
    local c = boot {'snotice'}
    local connects = record 'snote.connect'
    c:recv ':gold.example NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [Real Name]'
    T.eq(#connects, 1, 'snote.connect')
    T.eq(connects[1].nick, 'n', 'parsed')

    -- a notice from a user is not a server notice
    c:recv ':n!u@h NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [x]'
    T.eq(#connects, 1, 'ignored')

    c = boot {'chat'}
    local any = record 'snote'
    c:recv ':gold.example NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [Real Name]'
    T.eq(any, {}, 'snotice disabled')
end)

-- Store semantics ====================================================

local function notice(c, server, text)
    c:recv(':' .. server .. ' NOTICE * :*** Notice -- ' .. text)
end

local function stores()
    return T.require 'hub.features.snotice.stores'.get 'test'
end

local function keys(om)
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local list = {}
    for _, k in OrderedMap.reveach(om) do table.insert(list, k) end
    return list
end

T.case('connections, nick changes and exits', function()
    local c = boot {'snotice'}
    T.require 'hub.features.queries.ip_org'.set_impl(function(ip)
        if ip == '192.0.2.1' then return 'Example Org', 64496 end
    end)
    local OrderedMap = T.require 'hub.lib.OrderedMap'

    notice(c, 'a.example', 'Client connecting: Alice (~al@h.example) [192.0.2.1] {users} <acct> [Alice A]')
    notice(c, 'a.example', 'Nick change: From Alice to Alice_ [~al@h.example]')
    notice(c, 'a.example', 'FILTER: Alice_!~al@h.example [192.0.2.1]')
    notice(c, 'a.example', 'Client exiting: alice_ (~al@h.example) [Quit: bye] [192.0.2.1]')

    local S = stores()
    local user = OrderedMap.lookup(S.users, 'ALICE_')
    T.ok(user, 'found by folded nick after the rename')
    T.eq({user.nick, user.reason, user.filters, user.count}, {'Alice_', 'Quit: bye', 1, 1}, 'entry')
    T.eq({user.org, user.asn, user.account}, {'Example Org', 64496, 'acct'}, 'org and account')
    T.eq(user.mask, 'Alice_!~al@h.example#Alice A', 'mask follows the nick')

    local exit = OrderedMap.each(S.exits)()
    T.eq({exit.nick, exit.gecos, exit.reason, exit.org}, {'alice_', 'Alice A', 'Quit: bye', 'Example Org'}, 'exit')

    notice(c, 'a.example', 'Client connecting: Alice_ (~al@h.example) [192.0.2.1] {users} <*> [Alice A]')
    T.eq(OrderedMap.lookup(S.users, 'alice_').count, 2, 'reconnects counted')
    T.require 'hub.features.queries.ip_org'.set_impl(nil)
end)

T.case('the life of a K-Line', function()
    local c = boot {'snotice'}
    notice(c, 'a.example', 'Client connecting: n1 (~u@h1) [192.0.2.9] {users} <*> [g]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [spam]')
    notice(c, 'a.example', 'Disconnecting K-Lined user n1[~u@h1] (*@192.0.2.9)')
    notice(c, 'b.example', 'Rejecting K-Lined user n1[~u@h1] [192.0.2.9] (*@192.0.2.9)')
    notice(c, 'b.example', 'Rejecting K-Lined user n2[~u@h2] [192.0.2.9] (*@192.0.2.9)')

    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    local kline = OrderedMap.lookup(S.klines, 'kline *@192.0.2.9')
    T.eq({kline.oper, kline.duration, kline.reason, kline.kind}, {'op', 60, 'spam', 'kline'}, 'kline')
    T.eq({kline.setter, kline.server}, {'op!o@staff/op', 'a.example'}, 'who set it, and where it was reported')
    T.eq(kline.hits, {
        n1 = {count = 2, user = '~u', host = 'h1', ip = '192.0.2.9'},
        n2 = {count = 1, user = '~u', host = 'h2', ip = '192.0.2.9'},
    }, 'hits by nick, as the latest notice showed each user')

    -- the user it disconnected knows which ban it was, and keeps it on exit
    T.eq(OrderedMap.lookup(S.users, 'n1').ban_key, 'kline *@192.0.2.9', 'on the connection')
    notice(c, 'a.example', 'Client exiting: n1 (~u@h1) [K-Lined] [192.0.2.9]')
    T.eq(OrderedMap.each(S.exits)().ban_key, 'kline *@192.0.2.9', 'and on the exit')
    T.ok(OrderedMap.each(S.exits)().ban == kline, 'the entry itself')

    -- every server reports the removal; one entry is enough
    notice(c, 'a.example', 'op!o@staff/op{op} has removed the global K-Line for: [*@192.0.2.9]')
    notice(c, 'b.example', 'other!o@staff/other{other} has removed the global K-Line for: [*@192.0.2.9]')
    T.eq({kline.kind, kline.ended, kline.removed_by, kline.removed_by_setter},
        {'kline', 'removed', 'op', 'op!o@staff/op'}, 'removed, by the first to say so')
    T.eq(keys(S.klines), {'kline *@192.0.2.9', 'unkline *@192.0.2.9'}, 'one unkline entry')
    local unkline = OrderedMap.lookup(S.klines, 'unkline *@192.0.2.9')
    T.eq({unkline.kind, unkline.undoes, unkline.oper, unkline.setter, unkline.server},
        {'removed', 'kline', 'op', 'op!o@staff/op', 'a.example'}, 'the removal')
    T.ok(unkline.removes == kline, 'linked to the ban it removed')

    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.8] [spam]')
    notice(c, 'a.example', 'Temporary K-line for [*@192.0.2.8] expired')
    local expired = OrderedMap.lookup(S.klines, 'kline *@192.0.2.8')
    T.eq({expired.kind, expired.ended, expired.removed_by}, {'kline', 'expired', nil}, 'expired')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.8] [again]')
    T.eq(OrderedMap.lookup(S.klines, 'kline *@192.0.2.8').ended, nil, 'set again: in force')
    T.eq(expired.ended, 'expired', 'beside the one that expired')

    -- the same D-Line reported twice is kept once
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. D-Line for [198.51.100.0/24] [x]')
    notice(c, 'b.example', 'op!o@staff/op{op} added global 60 min. D-Line for [198.51.100.0/24] [x]')
    local n = 0
    for _, k in ipairs(keys(S.klines)) do
        if k == 'dline 198.51.100.0/24' then n = n + 1 end
    end
    T.eq(n, 1, 'one dline')
    T.eq(OrderedMap.size(S.klines), 5, 'entries')
end)

T.case('the life of a D-Line', function()
    local c = boot {'snotice'}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. D-Line for [198.51.100.0/24] [x]')
    -- solanum reports it as a K-Line's, on *@address
    notice(c, 'a.example', 'Temporary K-line for [*@198.51.100.0/24] expired')
    local dline = OrderedMap.lookup(S.klines, 'dline 198.51.100.0/24')
    T.eq({dline.kind, dline.ended}, {'dline', 'expired'}, 'expired')

    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. D-Line for [198.51.100.0/24] [y]')
    dline = OrderedMap.lookup(S.klines, 'dline 198.51.100.0/24')
    T.eq({dline.reason, dline.ended}, {'y', nil}, 'set again after it ended')

    notice(c, 'a.example', 'op!o@staff/op{op} has removed the temporary D-Line for: [198.51.100.0/24]')
    T.eq({dline.ended, dline.removed_by}, {'removed', 'op'}, 'removed')
    T.eq(keys(S.klines), {'dline 198.51.100.0/24', 'dline 198.51.100.0/24', 'undline 198.51.100.0/24'},
        'the expired D-Line, the one removed, and the removal')
end)

T.case('the life of an X-Line and a RESV', function()
    local c = boot {'snotice'}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    local function entry(key) return OrderedMap.lookup(S.klines, key) end
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. X-Line for [*bot*] [bots]')
    notice(c, 'a.example', 'op!o@staff/op{op} added RESV for [#spam] [spam]')
    notice(c, 'b.example', 'op!o@staff/op{op} added RESV for [#spam] [spam]')
    local xline = entry 'xline *bot*'
    T.eq({xline.kind, xline.oper, xline.duration, xline.reason}, {'xline', 'op', 60, 'bots'}, 'the X-Line')
    T.eq({entry 'resv #spam'.kind, entry 'resv #spam'.duration}, {'resv', nil}, 'a permanent RESV')
    T.eq(keys(S.klines), {'xline *bot*', 'resv #spam'}, 'a RESV each server reports, once')

    notice(c, 'a.example', 'Rejecting X-Lined user b1[~b@h1] [192.0.2.1] (*bot*)')
    notice(c, 'a.example', 'Disconnecting X-Lined user b2[~b@h2] (*bot*)')
    T.eq(xline.hits, {
        b1 = {count = 1, user = '~b', host = 'h1', ip = '192.0.2.1'},
        b2 = {count = 1, user = '~b', host = 'h2'},
    }, 'hits, rejected and disconnected')

    notice(c, 'a.example', 'Temporary X-line for [*bot*] expired')
    T.eq(xline.ended, 'expired', 'expired')
    notice(c, 'a.example', 'op!o@staff/op{op} has removed the RESV for: [#spam]')
    T.eq(entry 'resv #spam'.ended, 'removed', 'removed')
    T.eq(entry 'unresv #spam'.undoes, 'resv', 'and the removal')

    -- a propagated expiry: the X-Line before a RESV of the same mask
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. X-Line for [spambot] [x]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. RESV for [spambot] [r]')
    notice(c, 'a.example', 'Propagated ban for [spambot] expired')
    T.eq({entry 'xline spambot'.ended, entry 'resv spambot'.ended}, {'expired', nil}, 'the X-Line')
    notice(c, 'a.example', 'Propagated ban for [spambot] expired')
    T.eq(entry 'resv spambot'.ended, 'expired', 'then the RESV')
end)

T.case('an expiry ends the ban in force it can be about', function()
    local c = boot {'snotice'}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    local function ended(key) return OrderedMap.lookup(S.klines, key).ended end
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [k]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. D-Line for [192.0.2.9] [d]')

    notice(c, 'a.example', 'Temporary K-line for [*@192.0.2.9] expired')
    T.eq({ended 'kline *@192.0.2.9', ended 'dline 192.0.2.9'}, {'expired', nil}, 'the K-Line it names first')
    notice(c, 'a.example', 'Temporary K-line for [*@192.0.2.9] expired')
    T.eq(ended 'dline 192.0.2.9', 'expired', 'then the D-Line on the address')

    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [~u@192.0.2.10] [k]')
    notice(c, 'a.example', 'Propagated ban for [~u@192.0.2.10] expired')
    T.eq(ended 'kline ~u@192.0.2.10', 'expired', 'a propagated ban, found as a K-Line')

    notice(c, 'a.example', 'Propagated ban for [*@192.0.2.11] expired')
    notice(c, 'a.example', 'Temporary K-line for [*@192.0.2.11] expired')
    T.eq(OrderedMap.size(S.klines), 3, 'nothing for a ban not seen')
end)

T.case('only a timed ban expires', function()
    local c = boot {'snotice'}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    local function ended(key) return OrderedMap.lookup(S.klines, key).ended end
    notice(c, 'a.example', 'op!o@staff/op{op} added K-Line for [*@192.0.2.9] [k]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. D-Line for [192.0.2.9] [d]')
    notice(c, 'a.example', 'Temporary K-line for [*@192.0.2.9] expired')
    T.eq({ended 'kline *@192.0.2.9', ended 'dline 192.0.2.9'}, {nil, 'expired'},
        "a temporary D-Line's expiry, past a permanent K-Line on its address")
end)

T.case('a ban set again on its mask replaces the one in force, unless it repeats it', function()
    local c = boot {'snotice'}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    local function rows()
        local xs = {}
        for e in OrderedMap.reveach(S.klines) do
            table.insert(xs, {e.kind, e.duration or false, e.ended or false})
        end
        return xs
    end
    -- solanum supersedes a K-Line with a longer one without a notice of its own
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [k]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 1440 min. K-Line for [*@192.0.2.9] [k]')
    -- a cluster of servers each reports one D-Line
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. D-Line for [192.0.2.10] [d]')
    notice(c, 'b.example', 'op!o@staff/op{op} added global 60 min. D-Line for [192.0.2.10] [d]')
    -- another D-Line on the mask
    notice(c, 'a.example', 'op!o@staff/op{op} added global 120 min. D-Line for [192.0.2.10] [d2]')
    T.eq(rows(), {
        {'kline', 60, 'replaced'},
        {'kline', 1440, false},
        {'dline', 60, 'replaced'},
        {'dline', 120, false},
    }, 'the replaced ones ended, a repeat not kept')

    notice(c, 'a.example', 'op!o@staff/op{op} has removed the global K-Line for: [*@192.0.2.9]')
    T.eq(OrderedMap.lookup(S.klines, 'kline *@192.0.2.9').ended, 'removed', 'the newer one removed')
end)

T.case("a removal each server reports is one row, whatever comes between", function()
    local c = boot {'snotice'}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    local function removals()
        local xs = {}
        for e in OrderedMap.reveach(S.klines) do
            if e.kind == 'removed' then table.insert(xs, {e.mask, e.removes and e.removes.reason or false}) end
        end
        return xs
    end
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. D-Line for [192.0.2.10] [d]')
    notice(c, 'a.example', 'op!o@staff/op{op} has removed the D-Line for: [192.0.2.10]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.11] [k]')
    notice(c, 'b.example', 'op!o@staff/op{op} has removed the D-Line for: [192.0.2.10]')
    -- one the store never saw
    notice(c, 'a.example', 'op!o@staff/op{op} has removed the D-Line for: [192.0.2.12]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.13] [k]')
    notice(c, 'b.example', 'op!o@staff/op{op} has removed the D-Line for: [192.0.2.12]')
    T.eq(removals(), {{'192.0.2.10', 'd'}, {'192.0.2.12', false}}, 'one row each')

    -- set again, and removed again: a row of its own
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. D-Line for [192.0.2.10] [again]')
    notice(c, 'a.example', 'op!o@staff/op{op} has removed the D-Line for: [192.0.2.10]')
    T.eq(removals(), {{'192.0.2.10', 'd'}, {'192.0.2.12', false}, {'192.0.2.10', 'again'}}, 'a new removal')
end)

T.case("a user's ban is the entry that disconnected them, when the store holds it", function()
    local c = boot {'snotice'}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    notice(c, 'a.example', 'Client connecting: n1 (~u@h1) [192.0.2.9] {users} <*> [g]')
    notice(c, 'a.example', 'Client connecting: n2 (~u@h2) [192.0.2.10] {users} <*> [g]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [k]')
    notice(c, 'a.example', 'Disconnecting K-Lined user n1[~u@h1] (*@192.0.2.9)')
    local first = OrderedMap.lookup(S.klines, 'kline *@192.0.2.9')
    notice(c, 'a.example', 'op!o@staff/op{op} has removed the global K-Line for: [*@192.0.2.9]')
    notice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [again]')
    T.ok(OrderedMap.lookup(S.users, 'n1').ban == first, 'the first K-Line, not the one set again on its mask')

    -- a K-Line set before the store saw it
    notice(c, 'a.example', 'Disconnecting K-Lined user n2[~u@h2] (*@192.0.2.10)')
    local n2 = OrderedMap.lookup(S.users, 'n2')
    T.eq({n2.ban, n2.ban_key}, {}, 'none')
end)

T.case('new channels, flooders and spambots group by nick', function()
    local c = boot {'snotice'}
    notice(c, 'a.example', 'm is creating new channel #one')
    notice(c, 'a.example', 'Possible Flooder m[~u@h] on a.example target: #one')
    notice(c, 'a.example', 'User m (~u@h) trying to join #two is a possible spambot')
    notice(c, 'a.example', 'z is creating new channel #three')

    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local entries = {}
    for e in OrderedMap.reveach(stores().new_channels) do
        table.insert(entries, {e.nick, e.channels, e.flags})
    end
    T.eq(entries, {
        {'m', {'#one', '#two'}, {1 | 2, 4}},
        {'z', {'#three'}, {1}},
    }, 'entries')
end)

T.case('trackers sample once a second', function()
    local c = boot {'snotice'}
    for _ = 1, 3 do
        notice(c, 'a.example', 'Client connecting: n (u@h) [192.0.2.1] {users} <*> [g]')
    end
    notice(c, 'b.example', 'Client exiting: n (u@h) [Client Quit] [192.0.2.1]')
    HUB.current.routes['app.tick']()
    local S = stores()
    T.eq(S.trackers.conn.global.recent[1], 3, 'connections this second')
    T.eq(S.trackers.conn.detail['a.example'].recent[1], 3, 'by server')
    T.eq(S.trackers.exit.global.recent[1], 1, 'exits')
    HUB.current.routes['app.tick']()
    T.eq(S.trackers.conn.global.recent[2], 0, 'next second')
end)

T.case('watches mark entries and alert', function()
    local c = boot {'snotice'}
    local alerts = record 'notify.alert'
    table.insert(stores().watches, {pattern = 'badguy', active = true, hits = 0, color = 'yellow', beep = true})
    notice(c, 'a.example', 'Client connecting: BadGuy (u@h) [192.0.2.1] {users} <*> [g]')
    notice(c, 'a.example', 'Client connecting: fine (u@h) [192.0.2.1] {users} <*> [g]')
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    T.eq(OrderedMap.lookup(stores().users, 'BadGuy').mark, 'yellow', 'marked')
    T.eq(stores().watches[1].hits, 1, 'hits')
    T.eq(#alerts, 1, 'one alert')
    T.eq({alerts[1].net, alerts[1].kind, alerts[1].beep}, {'test', 'watch', true}, 'alert')
end)

T.case('watches from configuration', function()
    local function config(watches)
        return {networks = {{
            id = 'test', socket = {type = 'tcp', host = 'test.example', port = 6667},
            identity = {nick = 'me'}, features = {oper = false, admin = false, topology = false, chat = false}, watches = watches,
        }}}
    end
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = config {{pattern = 'evil', color = 'magenta', beep = true}}}
    local c = fake.last()
    T.register(c)

    -- one added by hand stays across reloads
    table.insert(stores().watches, {pattern = 'manual', active = true, hits = 0})
    notice(c, 'a.example', 'Client connecting: EvilBot (u@h) [192.0.2.1] {users} <*> [g]')
    local w = stores().watches[1]
    T.eq({w.pattern, w.color, w.beep, w.hits, w.from_config}, {'evil', 'magenta', true, 1, true}, 'configured watch hit')

    T.ok(T.reload {config = config {{pattern = 'evil', color = 'red'}, {pattern = 'other'}}}, 'reload')
    local patterns = {}
    for _, watch in ipairs(stores().watches) do
        table.insert(patterns, watch.pattern .. ':' .. watch.hits)
    end
    T.eq(patterns, {'evil:1', 'other:0', 'manual:0'}, 'configured first, hits kept, manual kept')
    T.eq(stores().watches[1].color, 'red', 'updated')

    T.ok(T.reload {config = config {}}, 'reload')
    T.eq(#stores().watches, 1, 'only the manual one is left')

    -- shelved, it starts again as at startup
    T.ok(T.reload {config = config {{pattern = 'evil'}}}, 'reload')
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    T.eq(OrderedMap.size(stores().users), 1, 'a notice kept before')
    T.command 'shelve'
    c:finish()
    T.eq(OrderedMap.size(stores().users), 0, 'no notices kept')
    local after = stores().watches
    T.eq({#after, after[1].pattern, after[1].hits}, {1, 'evil', 0},
        'the configured watch, and not the manual one')
end)

T.case('a removed network leaves no stores behind', function()
    local c = boot {'snotice'}
    notice(c, 'a.example', 'Client connecting: n (u@h) [192.0.2.5] {users} <*> [g]')
    T.ok(T.reload {config = {networks = {}}}, 'reload')
    c:finish()
    T.eq(HUB.state.nets.test, nil, 'removed')
    T.eq(T.require 'hub.features.common'.get_state('snotice', 'test'), nil, 'and its stores')
end)

T.case('network trackers count connections by range', function()
    local c = boot {'snotice'}
    local nettrack = T.require 'hub.features.snotice.nettrack'
    local trackers = stores().net_trackers
    nettrack.add(trackers, 'docs', '192.0.2.0/25')
    nettrack.add(trackers, 'docs', '2001:db8::/32')
    nettrack.set(trackers, '192.0.2.0/25', 10)

    notice(c, 'a.example', 'Client connecting: n (u@h) [192.0.2.5] {users} <*> [g]')
    notice(c, 'a.example', 'Client connecting: n (u@h) [192.0.2.200] {users} <*> [g]')
    notice(c, 'a.example', 'Client connecting: n (u@h) [2001:db8::1] {users} <*> [g]')
    notice(c, 'a.example', 'Client exiting: n (u@h) [Client Quit] [192.0.2.6]')
    T.eq(trackers.docs['192.0.2.0/25'].count, 10, 'in, in, out')
    T.eq(trackers.docs['2001:db8::/32'].count, 1, 'ipv6')
    T.eq(nettrack.total(trackers.docs), 11, 'total')
    T.raises('bad address range', nettrack.new_range, 'nonsense')
end)

T.case('an address solanum hides is no address', function()
    local c = boot {'snotice'}
    local events = record 'snote'
    -- show_ip false: 255.255.255.255; a remote spoofed client, or a
    -- "Too many" notice: 0
    notice(c, 'a.example', 'Client connecting: n (u@h) [255.255.255.255] {users} <*> [g]')
    notice(c, 'a.example', 'Client exiting: n (u@h) [Client Quit] [255.255.255.255]')
    notice(c, 'a.example', 'Rejecting K-Lined user n[u@h] [255.255.255.255] (*@h)')
    notice(c, 'a.example', 'Too many local connections for n[u@h] [0]')
    notice(c, 'a.example', 'Client connecting: s (u@spoof/x) [0] {?} <*> [g]')
    T.eq(#events, 5, 'each parsed')
    for i, ev in ipairs(events) do
        T.eq(ev.ip, nil, 'no address in ' .. ev.name .. ' ' .. i)
    end
    T.eq(T.require 'hub.lib.OrderedMap'.lookup(stores().users, 'n').ip, nil, 'nor in the store')
end)

T.case('a connection counts in every range it is in', function()
    local c = boot {'snotice'}
    local nettrack = T.require 'hub.features.snotice.nettrack'
    local trackers = stores().net_trackers
    nettrack.add(trackers, 'wide', '192.0.2.0/24')
    nettrack.add(trackers, 'wide', '192.0.2.128/25')
    nettrack.add(trackers, 'other', '192.0.0.0/16')
    notice(c, 'a.example', 'Client connecting: n (u@h) [192.0.2.200] {users} <*> [g]')
    T.eq({trackers.wide['192.0.2.0/24'].count, trackers.wide['192.0.2.128/25'].count,
        trackers.other['192.0.0.0/16'].count}, {1, 1, 1}, 'each range')
    T.eq(nettrack.total(trackers.wide), 2, 'so a tracker of overlapping ranges counts it twice')
end)

T.case('a range with a prefix out of range is refused without a traceback', function()
    boot {'snotice'}
    local nettrack = T.require 'hub.features.snotice.nettrack'
    local ok, err = pcall(nettrack.new_range, '192.0.2.0/99999999999999999999')
    T.ok(not ok and err == 'bad address range: 192.0.2.0/99999999999999999999', tostring(err))
end)

T.case('a watch matches what the cliconn filter matches', function()
    local c = boot {'snotice'}
    local ip = T.require 'hub.lib.matching'.kind == 'pcre2' and '^192\\.0\\.2\\.' or '^192%.0%.2%.'
    T.command "addwatch '^Real' red"
    T.command("addwatch '" .. ip .. "' blue")
    notice(c, 'a.example', 'Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [Real Name]')
    local hits = {}
    for _, watch in ipairs(stores().watches) do hits[watch.pattern] = watch.hits end
    T.eq({hits['^Real'], hits[ip]}, {1, 1}, 'gecos and IP alone')
end)

T.case('the bans filter matches each field of an entry alone', function()
    local c = boot {'snotice'}
    notice(c, 'a.example', 'op!o@staff/op{longopername} added global 60 min. K-Line for [*@192.0.2.9] [spam]')
    notice(c, 'a.example', 'Disconnecting K-Lined user n1[~u@h1] (*@192.0.2.9)')
    notice(c, 'a.example', 'Received KILL message for v!u@h.example. From killer Path: x!killer (go away)')
    local ban_matches = T.require 'hub.features.snotice.stores'.ban_matches
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    local kline = OrderedMap.lookup(S.klines, 'kline *@192.0.2.9')
    local kill = OrderedMap.lookup(S.klines, 'kill v')
    T.eq({kill.user, kill.host, kill.server}, {'u', 'h.example', 'a.example'}, 'whom it killed, and where')
    local function hits(pattern)
        return {ban_matches(kline, pattern), ban_matches(kill, pattern)}
    end
    T.eq(hits 'longopername', {true, false}, 'the oper past what its column shows')
    T.eq(hits '^killer$', {false, true}, 'the killer')
    T.eq(hits '^kill$', {false, true}, 'the kind, anchored to it alone')
    T.eq(hits '^kline$', {true, false}, 'a timed K-Line by kind')
    T.eq(hits '^n1$', {true, false}, 'a nick it hit')
    notice(c, 'a.example', 'Temporary K-line for [*@192.0.2.9] expired')
    T.eq(hits '^expired$', {true, false}, 'how it ended')
    T.eq(hits 'away', {false, true}, 'the reason')
    T.eq(hits 'nobody', {false, false}, 'nothing else')
end)

T.case('/editwatch changes a watch by number', function()
    boot {'snotice'}
    local S = stores()
    T.command "addwatch 'one' red"
    local n = #S.watches
    T.command(string.format("editwatch %d beep 'uno'", n))
    T.eq({S.watches[n].pattern, S.watches[n].color, S.watches[n].beep}, {'uno', 'red', true}, 'changed, the rest kept')
    local errors = #T.log_lines 'error'
    T.command(string.format('editwatch %d', n))
    T.eq({#T.log_lines 'error', S.watches[n].pattern}, {errors, 'uno'}, 'none changes nothing')
    T.command(string.format('editwatch %d', n + 1) .. ' red')
    T.command "addwatch 2 'two'"
    local lines = T.log_lines 'error'
    T.eq({lines[#lines - 1], lines[#lines]},
        {'/editwatch: no such watch: ' .. (n + 1), '/addwatch: unexpected token: 2'}, 'refused')
end)

T.case('/savewatches writes the watches into the configuration file', function()
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.path'.mkdir(dir))
    T.cleanup(function() require 'pl.dir'.rmtree(dir) end)
    local file = dir .. '/hub.toml'
    local text = [==[
[[networks]]
id = 'test'
socket = {type = 'tcp', host = 'test.example', port = 6667}
identity = {nick = 'me'}
features = {oper = false, admin = false, topology = false, chat = false}
autoconnect = false

# the bad ones
[[networks.watches]]
pattern = 'evil'
beep = false

[[networks.watches]]
pattern = 'gone'
]==]
    assert(require 'pl.file'.write(file, text))
    T.boot {transport = FakeTransport.new()}
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    local S = stores()
    T.require 'hub.features.snotice.stores'.set_watch_flag(S.watches[1], 'active', false)
    S.watches[1].hits = 3
    T.command "delwatch 2"
    T.command "addwatch 'new' red flash"
    local generation = HUB.current.id
    T.command 'savewatches'
    T.eq(T.log_lines 'error', {}, 'no errors')

    T.eq(require 'pl.file'.read(file), [==[
[[networks]]
id = 'test'
socket = {type = 'tcp', host = 'test.example', port = 6667}
identity = {nick = 'me'}
features = {oper = false, admin = false, topology = false, chat = false}
autoconnect = false

# the bad ones
[[networks.watches]]
pattern = 'evil'
beep = false
active = false

[[networks.watches]]
pattern = "new"
color = "red"
flash = true
]==], 'kept its comment and fields; the deleted one gone; the new one in order')

    T.wait_until(function() return HUB.current.id ~= generation end, 'reloaded')
    local now = {}
    for _, w in ipairs(stores().watches) do
        table.insert(now, string.format('%s:%s:%d:%s', w.pattern, tostring(w.active), w.hits, tostring(w.config_index)))
    end
    T.eq(now, {'evil:false:3:1', 'new:true:0:2'}, 'all from the file now, hits kept, none twice')
end)

T.case('/savewatches keeps a list written inline as it is', function()
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.path'.mkdir(dir))
    T.cleanup(function() require 'pl.dir'.rmtree(dir) end)
    local file = dir .. '/hub.toml'
    assert(require 'pl.file'.write(file, [==[
[[networks]]
id = 'test'
socket = {type = 'tcp', host = 'test.example', port = 6667}
identity = {nick = 'me'}
features = {oper = false, admin = false, topology = false, chat = false}
autoconnect = false
watches = [
  {pattern = 'evil'},
]
]==]))
    T.boot {transport = FakeTransport.new()}
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    T.command "addwatch 'new'"
    T.command 'savewatches'
    T.eq(T.log_lines 'error', {}, 'no errors')
    T.ok(require 'pl.file'.read(file):find("watches = [\n  {pattern = 'evil'},\n  {pattern = \"new\"},\n]\n", 1, true),
        require 'pl.file'.read(file))
end)

T.case('/savewatches refuses when the file changed since it was loaded', function()
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.path'.mkdir(dir))
    T.cleanup(function() require 'pl.dir'.rmtree(dir) end)
    local file = dir .. '/hub.toml'
    local network = [==[
[[networks]]
id = 'test'
socket = {type = 'tcp', host = 'test.example', port = 6667}
identity = {nick = 'me'}
features = {oper = false, admin = false, topology = false, chat = false}
autoconnect = false
]==]
    assert(require 'pl.file'.write(file, network .. "\n[[networks.watches]]\npattern = 'evil'\n"))
    T.boot {transport = FakeTransport.new()}
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    -- a watch added in front, by hand, after the load
    local changed = network .. "\n[[networks.watches]]\npattern = 'fresh'\n\n[[networks.watches]]\npattern = 'evil'\n"
    assert(require 'pl.file'.write(file, changed))
    T.command 'savewatches'
    local lines = T.log_lines 'error'
    T.ok(lines[#lines] and lines[#lines]:find('changed since it was loaded', 1, true), tostring(lines[#lines]))
    T.eq(require 'pl.file'.read(file), changed, 'left alone')
end)

T.case('a watch is removed by identity, whatever its place now', function()
    boot {'snotice'}
    local S = stores()
    local stores_m = T.require 'hub.features.snotice.stores'
    T.command "addwatch 'one'"
    T.command "addwatch 'two'"
    local two = S.watches[#S.watches]
    table.insert(S.watches, 1, {pattern = 'new', hits = 0, active = true})
    stores_m.remove_watch('test', two)
    local patterns = {}
    for _, w in ipairs(S.watches) do patterns[#patterns + 1] = w.pattern end
    T.ok(not table.concat(patterns, ' '):find 'two', 'two gone: ' .. table.concat(patterns, ' '))
    T.ok(table.concat(patterns, ' '):find 'one', 'one kept')
end)

T.case('an address the database rejects is unknown', function()
    local c = boot {'snotice'}
    local ip_org = T.require 'hub.features.queries.ip_org'
    ip_org.set_impl(function() error 'bad address' end)
    notice(c, 'a.example', 'Client connecting: n (u@h) [1.2.3] {users} <*> [g]')
    ip_org.set_impl(nil)
    T.eq(T.require 'hub.lib.OrderedMap'.lookup(stores().users, 'n').org, nil, 'no organization')
end)

T.case('a ban keeps a bounded number of nicks by name', function()
    local c = boot {'snotice'}
    local stores_m = T.require 'hub.features.snotice.stores'
    notice(c, 'a.example', 'op!o@staff.example{op} added global 60 min. K-Line for [*@192.0.2.9] [spam]')
    for i = 1, stores_m.max_names + 20 do
        notice(c, 'a.example', 'Disconnecting K-Lined user n' .. i .. '[~u@192.0.2.9] (*@192.0.2.9)')
    end
    local entry = T.require 'hub.lib.OrderedMap'.lookup(stores().klines, 'kline *@192.0.2.9')
    local n = 0
    for _ in pairs(entry.hits or {}) do n = n + 1 end
    T.eq({n, entry.more_hits}, {stores_m.max_names, 20}, 'the rest counted')
end)

T.case('the stores fold nicks with the casemapping the server announces', function()
    local c = boot {'snotice'}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    notice(c, 'a.example', 'Client connecting: a[b] (u@h) [192.0.2.1] {users} <*> [g]')
    c:recv ':srv 005 me CASEMAPPING=ascii :are supported'
    notice(c, 'a.example', 'Client connecting: a{b} (u@h) [192.0.2.2] {users} <*> [g]')
    T.eq(OrderedMap.lookup(stores().users, 'A[B]').ip, '192.0.2.1', 'a[b] its own')
    T.eq(OrderedMap.lookup(stores().users, 'a{b}').ip, '192.0.2.2', 'a{b} its own')
end)

T.case('the live replay builds consistent stores', function()
    local c = boot {'snotice'}
    for _, line in ipairs(lines_of 'snotes-live') do
        c:recv(line)
    end
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = stores()
    local expected = dofile(here .. '/fixtures/snotes-live.expected.lua')
    local count = {}
    for _, ev in ipairs(expected) do
        if ev then count[ev.name] = (count[ev.name] or 0) + 1 end
    end
    T.eq(S.users.n, count.connect, 'every connection recorded')
    T.eq(S.exits.n, count.disconnect, 'every exit recorded')
    T.eq(S.new_channels.n > 0, true, 'channel creations')

    local hits, klines = 0, 0
    for entry in OrderedMap.each(S.klines) do
        if entry.kind == 'kline' then klines = klines + 1 end
        for _, hit in pairs(entry.hits or {}) do hits = hits + hit.count end
    end
    T.eq(klines, count.kline, 'every K-Line recorded')
    T.ok(hits > 0, 'rejections matched to their K-Lines')
end)

-- Making fixtures ====================================================

T.case('the anonymizer keeps nothing personal before a slash', function()
    local dir = os.tmpname()
    os.remove(dir)
    local capture, out = dir .. '.capture', dir .. '.log'
    local notices = {
        'bigoper!opuser@staff.host{opername} has removed the X-Line for: [me@Alice Smith/x]',
        'bigoper!opuser@staff.host{opername} added X-Line for [sales@alicehome.example/page] [spam]',
        'bigoper!opuser@staff.host{opername} added global 5 min. K-Line for [*@*alicehome*/*] [spam]',
        'bigoper!opuser@staff.host{opername} added global 5 min. K-Line for [*@user/alice] [spam]',
        'bigoper!opuser@staff.host{opername} added global 5 min. K-Line for [*@203.0.113.0/24] [spam]',
    }
    local f = assert(io.open(capture, 'w'))
    for _, body in ipairs(notices) do f:write('a.example\t*** Notice -- ', body, '\n') end
    f:close()

    -- run as the script it is, without its report
    local tool = here .. '/tools/anonymize-snotes.lua'
    local env = setmetatable({arg = {[0] = tool, capture, out}, print = function() end}, {__index = _G})
    assert(loadfile(tool, 't', env))()

    local masks, text = {}, ''
    for line in io.lines(out) do
        table.insert(masks, line:match 'for:? %[(.-)%]')
        text = text .. line:lower()
    end
    os.remove(capture)
    os.remove(out)
    T.ok(not text:find 'alice' and not text:find 'smith', text)
    T.eq(masks, {
        'user2@project1/anon1', 'user3@project2/anon2', '*@project3/anon3', '*@user/anon4', '*@198.18.0.1/24',
    }, 'the namespace of a real cloak and the length of a range stay')
end)

-- OFTC hybrid ========================================================

local function boot_hybrid(features)
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {{
        id = 'test',
        ircd = 'oftc-hybrid',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
        features = T.features(features or {'snotice'}),
    }}}}
    local c = fake.last()
    T.register(c)
    return c
end

-- Each OFTC hybrid notice as its server sends it, and its record: the
-- network's notices (gnotices) come without the header, a server's own
-- to its opers with it
local O <const> = 'op!o@staff.example{op}'
local function by_oper(t)
    t.nick, t.user, t.host, t.oper = 'op', 'o', 'staff.example', 'op'
    return t
end
local function headed(text) return ':a.example NOTICE me :*** Notice -- ' .. text end
local function bare(text) return ':a.example NOTICE me :' .. text end
local hybrid_notices = {
    {bare 'Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real Name]',
     {name = 'connect', server = 'a.example', nick = 'n', user = '~u', host = 'h.example',
      ip = '192.0.2.1', class = 'users', gecos = 'Real Name'}},
    {bare 'Client connecting: s (~u@spoof/x) [255.255.255.255] {users} [S]',
     {name = 'connect', server = 'a.example', nick = 's', user = '~u', host = 'spoof/x',
      class = 'users', gecos = 'S'}},
    {bare 'Client exiting: n (~u@h.example) [Quit: bye] [192.0.2.1]',
     {name = 'disconnect', server = 'a.example', nick = 'n', user = '~u', host = 'h.example',
      reason = 'Quit: bye', ip = '192.0.2.1'}},
    {bare 'Nick change: From n to m [~u@h.example]',
     {name = 'nick', server = 'a.example', old = 'n', new = 'm', user = '~u', host = 'h.example'}},
    {headed(O .. ' added temporary 60 min. K-Line for [*@192.0.2.9] [spam]'),
     by_oper {name = 'kline', server = 'a.example', mask = '*@192.0.2.9', duration = 60, reason = 'spam'}},
    {headed(O .. ' added K-Line for [*@bad.example] [forever]'),
     by_oper {name = 'kline', server = 'a.example', mask = '*@bad.example', reason = 'forever'}},
    {headed(O .. ' added temporary 30 min. D-Line for [198.51.100.0/24] [x]'),
     by_oper {name = 'dline', server = 'a.example', mask = '198.51.100.0/24', duration = 30, reason = 'x'}},
    {headed(O .. ' added X-Line for [*bot*] [bots]'),
     by_oper {name = 'xline', server = 'a.example', mask = '*bot*', reason = 'bots'}},
    {headed(O .. ' has placed a 10 minute local RESV on channel: #bad [no]'),
     by_oper {name = 'resv', server = 'a.example', mask = '#bad', duration = 10, reason = 'no'}},
    {headed(O .. ' has placed a local RESV on nick badnick : [no]'),
     by_oper {name = 'resv', server = 'a.example', mask = 'badnick', reason = 'no'}},
    {headed(O .. ' has removed the temporary K-Line for: [*@192.0.2.9]'),
     by_oper {name = 'removed', server = 'a.example', kind = 'k-line', mask = '*@192.0.2.9'}},
    {headed(O .. ' has removed the D-Line for: [198.51.100.0/24]'),
     by_oper {name = 'removed', server = 'a.example', kind = 'd-line', mask = '198.51.100.0/24'}},
    {headed 'Temporary K-line for [*@192.0.2.8] expired',
     {name = 'expired', server = 'a.example', kind = 'k-line', mask = '*@192.0.2.8'}},
    {bare 'KLINE *@192.0.2.9 (spam) active for n[~u@192.0.2.9]',
     {name = 'kline_active', server = 'a.example', nick = 'n', user = '~u', host = '192.0.2.9', mask = '*@192.0.2.9'}},
    {bare 'KLINE *@192.0.2.9 (spam) active for a[b[~u@192.0.2.9]',
     {name = 'kline_active', server = 'a.example', nick = 'a[b', user = '~u', host = '192.0.2.9', mask = '*@192.0.2.9'}},
    {headed 'Possible Flooder [f][~f@h.example] on a.example target: #c',
     {name = 'flooder', server = 'a.example', nick = '[f]', user = '~f', host = 'h.example', target = '#c'}},
    {bare 'DLINE *@198.51.100.7 (x) active for n[~u@198.51.100.7]',
     {name = 'dline_active', server = 'a.example', nick = 'n', user = '~u', host = '198.51.100.7', mask = '198.51.100.7'}},
    {bare 'XLINE botnet (bots) active for b[~b@192.0.2.3]',
     {name = 'xline_active', server = 'a.example', nick = 'b', user = '~b', host = '192.0.2.3', mask = 'botnet'}},
    {bare 'X-line Rejecting [botnet] [bots], user b[~b@h.example] [192.0.2.3]',
     {name = 'rejected', server = 'a.example', nick = 'b', user = '~b', host = 'h.example', mask = 'botnet',
      ip = '192.0.2.3', kind = 'x-line'}},
    {bare 'Received KILL message for n. From op Path: a.example (go away)',
     {name = 'kill', server = 'a.example', nick = 'n', from = 'op', reason = 'go away'}},
    {headed 'Received KILL message for n. From op Path: a.example!staff.example!o!op (go away)',
     {name = 'kill', server = 'a.example', nick = 'n', from = 'op', reason = 'go away'}},
    {headed 'Received KILL message for n. From op Path: a.example!staff.example!o!op go away',
     {name = 'kill', server = 'a.example', nick = 'n', from = 'op', reason = 'go away'}},
    {headed 'Received KILL message for n. From NickServ Ghost command used by m',
     {name = 'kill', server = 'a.example', nick = 'n', from = 'NickServ', reason = 'Ghost command used by m'}},
    {bare 'b.example was connected for 3600 seconds.  12/34 sendK/recvK.',
     {name = 'netsplit', server = 'a.example', server1 = 'a.example', server2 = 'b.example'}},
    {bare 'Link with b.example[unknown@255.255.255.255] established: (TS EX) link',
     {name = 'netjoin', server = 'a.example', server1 = 'a.example', server2 = 'b.example'}},
    {bare 'New Max Local Clients: 1234',
     {name = 'newmaxlocal', server = 'a.example', clients = 1234}},
    {headed 'Possible Flooder f[~f@h.example] on a.example target: #c',
     {name = 'flooder', server = 'a.example', nick = 'f', user = '~f', host = 'h.example', target = '#c'}},
    {bare 'Possible Join Flooder f[~f@h.example] on a.example target: #c',
     {name = 'flooder', server = 'a.example', nick = 'f', user = '~f', host = 'h.example', target = '#c'}},
    {bare 'User s (~s@h.example) trying to join #c is a possible spambot',
     {name = 'spambot', server = 'a.example', nick = 's', user = '~s', host = 'h.example', target = '#c'}},
    {bare 'op (o@staff.example) is now an operator (op)',
     by_oper {name = 'oper', server = 'a.example'}},
    {headed('OPERSPY ' .. O .. ' WHOIS victim'),
     by_oper {name = 'operspy', server = 'a.example', token = 'WHOIS', arg = 'victim'}},
    {bare 'Too many on IP for n[~u@192.0.2.4] (192.0.2.4). (generic too_many)',
     {name = 'toomany', server = 'a.example', nick = 'n', user = '~u', host = '192.0.2.4', kind = 'too_many',
      ip = '192.0.2.4'}},
    {bare 'Too many connections from IP (number_per_ip) n[~u@192.0.2.4] [192.0.2.4] {users}',
     {name = 'toomany', server = 'a.example', nick = 'n', user = '~u', host = '192.0.2.4', kind = 'number_per_ip',
      ip = '192.0.2.4', class = 'users'}},
    {bare 'Module m_foo.so [version: 1] loaded at 0x1234',
     {name = 'modload', server = 'a.example', module = 'm_foo.so'}},
    {bare 'Module m_foo.so unloaded',
     {name = 'modunload', server = 'a.example', module = 'm_foo.so'}},
    {bare 'User shedding ENABLED by op (o@staff.example); interval: 30 seconds, opers: no, reason: "maintenance"',
     by_oper {name = 'shedding_on', server = 'a.example', interval = 30, reason = 'maintenance'}},
    {bare 'User shedding DISABLED by op (o@staff.example)',
     by_oper {name = 'shedding_off', server = 'a.example'}},
}

T.case('OFTC hybrid notices', function()
    local c = boot_hybrid()
    local events = record 'snote'
    for i, case in ipairs(hybrid_notices) do
        local before = #events
        c:recv(case[1])
        T.eq(#events, before + 1, 'event for notice ' .. i .. ': ' .. case[1])
        local got = events[#events]
        if got then
            got.net, got.timestamp, got.time, got.epoch = nil, nil, nil, nil
            T.eq(got, case[2], case[1])
        end
    end

    local n = #events
    -- the server's other notices to us aren't server notices, nor
    -- notices to someone else or to *
    c:recv ':a.example NOTICE me :Added K-Line [*@192.0.2.9]'
    c:recv ':a.example NOTICE other :Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real Name]'
    c:recv ':x!y@z NOTICE me :Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real Name]'
    c:recv ':a.example NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [Real]'
    c:recv ':a.example NOTICE * :Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real Name]'
    c:recv ':a.example NOTICE * :*** Notice -- Possible Flooder f[~f@h.example] on a.example target: #c'
    T.eq(#events, n, 'nothing else')
end)

T.case('OFTC hybrid notices fill the stores', function()
    local c = boot_hybrid()
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    c:recv ':a.example NOTICE me :Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real Name]'
    c:recv ':a.example NOTICE me :Nick change: From n to m [~u@h.example]'
    c:recv ':a.example NOTICE me :Client exiting: m (~u@h.example) [Quit: bye] [192.0.2.1]'
    local S = stores()
    local user = OrderedMap.lookup(S.users, 'm')
    T.eq({user.nick, user.reason, user.ip, user.account}, {'m', 'Quit: bye', '192.0.2.1', nil}, 'connection')

    c:recv ':a.example NOTICE me :*** Notice -- op!o@staff.example{op} added temporary 60 min. K-Line for [*@192.0.2.9] [spam]'
    c:recv ':a.example NOTICE me :KLINE *@192.0.2.9 (spam) active for n1[~u@192.0.2.9]'
    local kline = OrderedMap.lookup(S.klines, 'kline *@192.0.2.9')
    T.eq({kline.oper, kline.setter, kline.duration}, {'op', 'op!o@staff.example', 60}, 'K-Line')
    T.eq(kline.hits, {n1 = {count = 1, user = '~u', host = '192.0.2.9'}}, 'its hit')
    c:recv ':a.example NOTICE me :*** Notice -- op!o@staff.example{op} has removed the temporary K-Line for: [*@192.0.2.9]'
    T.eq(kline.ended, 'removed', 'removed')

    c:recv ':a.example NOTICE me :*** Notice -- op!o@staff.example{op} added X-Line for [*bot*] [bots]'
    c:recv ':a.example NOTICE me :XLINE *bot* (bots) active for b[~b@192.0.2.3]'
    T.eq(OrderedMap.lookup(S.klines, 'xline *bot*').hits,
        {b = {count = 1, user = '~b', host = '192.0.2.3'}}, 'an X-Line hit')
end)

T.case('OFTC hybrid sets user modes after opering, and counts with TESTMASK', function()
    local c = boot_hybrid()
    c:recv ':a.example 381 me :You have entered... the Twilight Zone!'
    T.eq(c:take()[1], 'MODE me +bcfknrs', 'user modes, not a snomask')

    local S = stores()
    T.require 'hub.features.snotice.nettrack'.add(S.net_trackers, 'doc', '192.0.2.0/24')
    c:recv ':a.example 724 me *@192.0.2.0/24 3 4 :Local/remote clients match.'
    T.eq(S.net_trackers.doc['192.0.2.0/24'].count, 7, 'counted')
    -- Solanum's count means something else here
    c:recv ':a.example 727 me 5 5 *!*@192.0.2.0/24 * :Is Captured.'
    T.eq(S.net_trackers.doc['192.0.2.0/24'].count, 7, 'not a count')
end)

T.case('an unknown ircd is refused', function()
    local ok, err = pcall(T.boot, {transport = FakeTransport.new(), config = {networks = {{
        id = 'test', ircd = 'unreal',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}})
    T.eq(ok, false, 'refused')
    T.ok(tostring(err):find('networks.test.ircd must be one of oftc-hybrid, solanum, not unreal', 1, true), tostring(err))
end)

T.case('a server notice is marked on a network without snotice, before anything sees it', function()
    local fake = T.boot_networks {T.network('test', {features = {snotice = false, oper = false, admin = false, topology = false}})}
    local c = fake.last()
    T.register(c)
    local seen = {}
    local bus = T.require 'hub.runtime.bus'
    bus.on(HUB.current.bus, 'irc.message', 'test', function(ev) table.insert(seen, ev.msg.snote) end)
    T.require 'hub.runtime.task'.spawn('test', {net = 'test'}, function(t)
        table.insert(seen, t:wait_irc({NOTICE = true}, 1000).snote)
    end)
    c:recv ':srv NOTICE * :*** Notice -- something happened'
    T.eq(seen, {'something happened', 'something happened'}, 'by the task, then the event')
    c:recv ':alice!u@h NOTICE me :hello'
    T.eq(seen[3], false, 'a notice from a user is none')
end)

T.case('Tab offers watch numbers and the options not yet given', function()
    boot {'snotice'}
    local S = stores()
    T.command "addwatch 'one' red"
    local n = tostring(#S.watches)
    T.eq(T.complete_args('delwatch ', n), {n}, 'a watch by number')
    T.eq(T.complete_args('delwatch ', '99'), {}, 'none past the last')
    T.eq(T.complete_args('addwatch ', 'f'), {'filter', 'flash'}, 'filter and the switches')
    T.eq(T.complete_args("addwatch 'x' ", 'b'), {'beep', 'black', 'blue'}, 'switches and colors')
    T.eq(T.complete_args("addwatch 'x' red beep ", ''), {'flash', 'noflash'}, 'but for what is given')
    T.eq(T.complete_args("addwatch 'two ", 'b'), {}, "nothing in a pattern's quotes")
    T.eq(T.complete_args('editwatch ', n), {n}, "editwatch's number")
    T.eq(T.complete_args('editwatch ' .. n .. ' ', 'fi'), {'filter'}, 'then its options')
    T.eq(T.complete_args('editwatch ' .. n .. " 'x' red ", 'b'), {'beep'}, 'but for what is given')
    T.eq(T.complete_args("addwatch red 'x' beep flash ", ''), {}, 'nothing once all is given')

    -- the cliconn filter, as the UI puts it in the context
    local run = T.require 'hub.commands.run'
    local with_filter = {net = 'test', context = function(ctx) ctx.filter = '^x' end}
    T.eq(run.complete_args('addwatch filter ', 'f', with_filter), {'flash'}, 'filter sets the pattern')

    for _ = #S.watches + 1, 12 do T.command "addwatch 'more'" end
    local tens = {}
    for i = 10, #S.watches do table.insert(tens, tostring(i)) end
    table.insert(tens, 1, '1')
    table.sort(tens)
    T.eq(T.complete_args('delwatch ', '1'), tens, 'every number the seed starts')
end)

T.run()
