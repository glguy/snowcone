-- Queries: WHO, WHOIS, WHOWAS, and the listings (STATS, TRACE and its
-- kin, MOTD, INFO, HELP, LUSERS, PRIVS, SCAN, LIST, ACCEPT), on any
-- network whatever its features: what each sends, how it gathers its
-- reply, with labels and without, and what it logs and emits.
-- test-details.lua checks how the detail pane draws them.
--
-- Run with:  snowcone tests/hub/test-queries.lua

-- A test reads what it expects to be there, and a nil fails it
---@diagnostic disable: need-check-nil

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
-- for the keymap, which Tab completion goes through
dofile(here .. '/fake_ncurses.lua').install()

-- Network test with the features named (default all) and the servers
-- fixture, registered, with labeled-response when labeled
local function boot(features, labeled, ircd)
    local c = T.boot_registered {features = features, net = {ircd = ircd}, servers = true,
        caps = labeled and 'batch labeled-response' or nil}
    return c, T.require 'hub.features.oper'
end

T.case('whois reports a refused remote whois', function()
    local c = boot()
    local task = T.require 'hub.runtime.task'
    local whois = T.require 'hub.features.queries.whois'
    task.spawn('whois', {net = 'test'}, whois, 'Nick', true)
    T.eq(c:take(), {'WHOIS Nick Nick'}, 'remote')
    c:recv ':srv 263 me WHOIS :Server load is temporarily too heavy.'
    T.eq(T.log_lines 'whois', {'whois Nick failed: Server load is temporarily too heavy.'}, 'refused')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('whois of !nick is an operspy whois of nick', function()
    local c = boot()
    local task = T.require 'hub.runtime.task'
    local whois = T.require 'hub.features.queries.whois'
    local seen = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.whois', 'test', function(ev) seen[#seen + 1] = ev.whois end)
    task.spawn('whois', {net = 'test'}, whois, '!Nick')
    T.eq(c:take(), {'WHOIS !Nick'}, 'asked')
    c:recv ':srv 311 me Nick ~n h.example * :Real'
    c:recv ':srv 319 me Nick :#open !@#secret'
    c:recv ':srv 318 me !Nick :End of /WHOIS list.'
    local w = seen[1]
    T.eq({w and w.nick, w and w.operspy, w and w.channels}, {'Nick', true, {'#open', '!@#secret'}}, 'read')
    T.eq(T.log_lines 'whois', {'Nick!~n@h.example operspy, 2 channels'}, 'logged')
    T.eq(next(HUB.tasks), nil, 'finished')

    -- remotely it goes to nick's server; without oper:spy, !nick is no one
    task.spawn('whois', {net = 'test'}, whois, '!Nick', true)
    T.eq(c:take(), {'WHOIS Nick !Nick'}, 'remote')
    c:recv ':srv 401 me !Nick :No such nick/channel'
    T.eq(T.log_lines 'whois', {'Nick!~n@h.example operspy, 2 channels', 'whois failed: no such nickname'}, 'refused')
    T.eq(next(HUB.tasks), nil, 'finished too')
end)

T.case('whois keeps no address for a spoofed client', function()
    local c = boot()
    local task = T.require 'hub.runtime.task'
    local whois = T.require 'hub.features.queries.whois'
    local seen = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.whois', 'test', function(ev) seen[#seen + 1] = ev.whois end)
    task.spawn('whois', {net = 'test'}, whois, 'Nick')
    c:take()
    c:recv ':srv 311 me Nick ~n spoof.example * :Real'
    c:recv ':srv 338 me Nick 0 :actually using host'
    c:recv ':srv 318 me Nick :End of /WHOIS list.'
    T.eq({seen[1].mask, seen[1].ip}, {'*', nil}, 'hidden')
end)

T.case('whois reads OFTC hybrid replies', function()
    local c = boot(nil, false, 'oftc-hybrid')
    local task = T.require 'hub.runtime.task'
    local whois = T.require 'hub.features.queries.whois'
    local seen = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.whois', 'test', function(ev) seen[#seen + 1] = ev.whois end)
    task.spawn('whois', {net = 'test'}, whois, 'Nick')
    T.eq(c:take(), {'WHOIS Nick'}, 'asked')
    c:recv ':srv 311 me Nick ~n cloak.example * :Real'
    c:recv ':srv 307 me Nick :user has identified and verified with services'
    c:recv ':srv 320 me Nick :is really (~n@real.example)'
    c:recv ':srv 338 me Nick 192.0.2.5 :actually using host'
    c:recv ':srv 275 me Nick :is connected via SSL (secure link)'
    c:recv ':srv 318 me Nick :End of /WHOIS list.'
    local w = seen[1]
    T.eq({w.mask, w.ip, w.secure, w.specials}, {'~n@real.example', '192.0.2.5', true,
        {'user has identified and verified with services'}}, 'read')
end)

T.case('whowas gathers every past entry, and reports failures', function()
    local c = boot()
    local task = T.require 'hub.runtime.task'
    local whowas = T.require 'hub.features.queries.whowas'
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.whowas', 'test', function(ev) table.insert(events, ev) end)

    task.spawn('whowas', {net = 'test'}, whowas, 'Old')
    T.eq(c:take(), {'WHOWAS Old'}, 'sent')
    c:recv ':srv 314 me old u1 h1.example * :First'
    c:recv ':srv 338 me old 192.0.2.7 :actually using host'
    c:recv ':srv 330 me old acct :was logged in as'
    c:recv ':srv 312 me old srv.example :Fri Oct 30 10:00:00 2026'
    c:recv ':srv 314 me old u2 h2.example * :Second'
    c:recv ':srv 312 me old other.example :Thu Oct 29 09:00:00 2026'
    c:recv ':srv 369 me old :End of WHOWAS'
    T.eq(#events, 1, 'emitted')
    local w = events[1].whowas
    T.eq(#w.entries, 2, 'both entries')
    local first, second = w.entries[1], w.entries[2]
    T.eq({first.user, first.host, first.gecos, first.ip, first.account, first.server, first.signoff},
        {'u1', 'h1.example', 'First', '192.0.2.7', 'acct', 'srv.example', 'Fri Oct 30 10:00:00 2026'}, 'first')
    T.eq({second.user, second.server, second.account}, {'u2', 'other.example', nil}, 'second')
    T.eq(T.log_lines 'whowas', {'old!u1@h1.example Fri Oct 30 10:00:00 2026, 2 entries'}, 'one line')
    T.eq(next(HUB.tasks), nil, 'finished')

    task.spawn('whowas', {net = 'test'}, whowas, 'gone')
    c:take()
    c:recv ':srv 406 me gone :There was no such nickname'
    c:recv ':srv 369 me gone :End of WHOWAS'
    T.eq(T.log_lines 'whowas'[2], 'whowas gone: no such nickname', 'no such nick')

    task.spawn('whowas', {net = 'test'}, whowas, 'busy')
    c:take()
    c:recv ':srv 263 me WHOWAS :Server load is temporarily too heavy.'
    T.eq(T.log_lines 'whowas'[3], 'whowas busy failed: Server load is temporarily too heavy.', 'refused')
    T.eq(#events, 1, 'failures open nothing')
    T.eq(next(HUB.tasks), nil, 'finished')

    -- the command takes a count of entries
    T.command 'whowas Old 3'
    T.eq(c:take(), {'WHOWAS Old 3'}, 'with a count')
    c:recv ':srv 369 me Old :End of WHOWAS'
    T.command 'whowas Old'
    T.eq(c:take(), {'WHOWAS Old'}, 'without')
    c:recv ':srv 369 me Old :End of WHOWAS'
    T.command 'whowas Old x'
    T.eq(c:take(), {}, 'a bad count sends nothing')
    T.ok(T.log_lines 'error'[1]:find('usage: /whowas nick [count]', 1, true), 'not a number: the usage')
    T.command 'whowas Old 0'
    T.eq(c:take(), {}, 'nor a count below one')
    T.ok(T.log_lines 'error'[2]:find 'count must be a positive number', 'and says why')
end)

T.case('who reads its options as Solanum does', function()
    boot()
    local who = T.require 'hub.features.queries.who'
    local function parse(options) return {who.parse_options(options)} end
    T.eq(parse(nil), {false}, 'none')
    T.eq(parse 'o', {true}, 'operators only')
    T.eq(parse '%rnct,42', {false, {'t', 'c', 'n', 'r'}, '42'}, 'fields in reply order, and the token')
    T.eq(parse 'o%na', {true, {'n', 'a'}}, 'o then a format; no t, no token')
    T.eq(parse '%tn', {false, {'t', 'n'}, '0'}, 'a missing token is 0')
    T.eq(parse '%tn,1234', {false, {'t', 'n'}, '0'}, 'as is one too long')
    T.eq(parse '%xyz', {false}, 'no field letters is no format')
end)

T.case('who gathers a plain or WHOX reply, and reports failures', function()
    local c = boot()
    c:recv ':srv 005 me BOT=B PREFIX=(ov)@+ WHOX :are supported'
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.who', 'test', function(ev) table.insert(events, ev) end)

    T.command 'who #chan'
    T.eq(c:take(), {'WHO #chan'}, 'one argument')
    c:recv ':srv 352 me #chan ~a a.example srv.example alice H@ :0 Alice A'
    c:recv ':srv 352 me #chan b b.example far.example bob GB*+ :2 Bob'
    c:recv ':srv 315 me #chan :End of /WHO list.'
    T.eq(#events, 1, 'emitted')
    local w = events[1].who
    T.eq(w.fields, {'c', 'u', 'h', 's', 'n', 'f', 'd', 'r'}, 'the fields of a 352')
    local alice, bob = w.rows[1], w.rows[2]
    T.eq({alice.nick, alice.user, alice.hops, alice.realname, alice.away, alice.bot, alice.oper, alice.prefixes},
        {'alice', '~a', 0, 'Alice A', false, false, false, '@'}, 'alice')
    T.eq({bob.server, bob.hops, bob.away, bob.bot, bob.oper, bob.prefixes},
        {'far.example', 2, true, true, true, '+'}, 'bob: away, bot, oper and voiced')
    T.eq(T.log_lines 'who', {'who #chan: 2 users'}, 'one line')
    T.eq(next(HUB.tasks), nil, 'finished')

    T.command 'who alice %tcuihsnfdlaor,42'
    T.eq(c:take(), {'WHO alice %tcuihsnfdlaor,42'}, 'two arguments')
    c:recv ':srv 354 me 696 x 192.0.2.1 x.example alice' -- another WHO's
    c:recv ':srv 354 me 42 * ~a 255.255.255.255 a.example srv.example alice H 0 75 0 n/a :Alice A'
    c:recv ':srv 315 me alice :End of /WHO list.'
    w = events[2].who
    T.eq(#w.rows, 1, 'only its own token')
    alice = w.rows[1]
    T.eq({alice.channel, alice.ip, alice.account, alice.idle, alice.oplevel, alice.realname, alice.token},
        {nil, nil, nil, 75, 'n/a', 'Alice A', nil}, 'none is nil')
    T.eq(w.token, '42', 'the token')

    -- operspy: the end names the channel without its !
    T.command 'who !#secret %na'
    T.eq(c:take(), {'WHO !#secret %na'}, 'operspy')
    c:recv ':srv 354 me carol acct'
    c:recv ':srv 315 me #secret :End of /WHO list.'
    T.eq(events[3].who.rows[1].account, 'acct', 'read without a token')

    -- a mask's runs of * are collapsed in the end
    T.command 'who **.example'
    c:take()
    c:recv ':srv 315 me *.example :End of /WHO list.'
    T.eq(#events[4].who.rows, 0, 'ended, empty')

    -- without operspy the ! stays in the mask, and in the end
    T.command 'who !foo'
    c:take()
    c:recv ':srv 315 me !foo :End of /WHO list.'
    T.eq(#events, 5, 'a ! mask as sent ends it')

    -- two WHOs at once: the rows before the first's end are its own
    T.command 'who #a'
    T.command 'who #b'
    T.eq(c:take(), {'WHO #a', 'WHO #b'}, 'both sent')
    c:recv ':srv 352 me #a a a.example srv.example alice H :0 Alice'
    c:recv ':srv 315 me #a :End of /WHO list.'
    c:recv ':srv 352 me #b b b.example srv.example bob H :0 Bob'
    c:recv ':srv 315 me #b :End of /WHO list.'
    T.eq({events[6].who.mask, #events[6].who.rows, events[6].who.rows[1].nick}, {'#a', 1, 'alice'}, '#a its own')
    T.eq({events[7].who.mask, #events[7].who.rows, events[7].who.rows[1].nick}, {'#b', 1, 'bob'}, '#b its own')

    -- another WHO's 354s, before its end, aren't taken for rows of a
    -- format without a token
    local lookup = T.require 'hub.features.queries.lookup'
    local task = T.require 'hub.runtime.task'
    task.spawn('lookup', {net = 'test'}, lookup, 'xnick')
    T.command 'who #c %cnf'
    T.eq(c:take(), {'WHO xnick %tuihn,696', 'WHO #c %cnf'}, 'both sent')
    c:recv ':srv 354 me 696 ~x 192.0.2.1 x.example xnick'
    c:recv ':srv 315 me xnick :End of /WHO list.'
    c:recv ':srv 354 me #c carol H@'
    c:recv ':srv 315 me #c :End of /WHO list.'
    T.eq({#events[8].who.rows, events[8].who.rows[1].nick}, {1, 'carol'}, 'only its own')
    T.eq(next(HUB.tasks), nil, 'both finished')

    -- a server without WHOX ends a channel that doesn't exist this way
    T.command 'who #nope'
    c:take()
    c:recv ':srv 403 me #nope :No such channel'
    T.eq(T.log_lines 'who'[#T.log_lines 'who'], 'who #nope: no such channel', 'no such channel')
    T.eq(next(HUB.tasks), nil, 'finished')

    -- a server's limit of matches marks the WHO truncated: Solanum's,
    -- then OFTC hybrid's
    T.command 'who *.example'
    c:take()
    c:recv ':srv 352 me * a a.example srv.example alice H :0 Alice'
    c:recv ':srv 416 me WHO :output too large, truncated'
    c:recv ':srv 315 me *.example :End of /WHO list.'
    T.eq({#events[9].who.rows, events[9].who.truncated}, {1, true}, 'truncated')
    T.eq(T.log_lines 'who'[#T.log_lines 'who'], 'who *.example: 1 user, truncated', 'and says so')
    T.command 'who 0'
    c:take()
    c:recv ':srv 523 me 500 :WHO search limit exceeded.'
    c:recv ':srv 315 me * :End of /WHO list.'
    T.eq(events[10].who.truncated, true, "OFTC's")
    T.eq(T.require 'hub.ui.details.who'.modes {vs = {data = events[10].who}}, {'truncated'}, 'shown on the rule')

    T.command 'who #big o'
    c:take()
    c:recv ':srv 263 me WHO :Server load is temporarily too heavy.'
    T.eq(T.log_lines 'who'[#T.log_lines 'who'], 'who #big failed: Server load is temporarily too heavy.', 'refused')
    T.eq(#events, 10, 'failures open nothing')
    T.eq(next(HUB.tasks), nil, 'finished')

    T.command 'who alice %n extra'
    T.eq(c:take(), {}, 'a third word sends nothing')
    T.ok(T.log_lines 'error'[1]:find('usage: /who mask [options]', 1, true), 'the usage')

    -- a format goes only to a server that says it has WHOX
    c:recv ':srv 005 me -WHOX :are supported'
    T.command 'who #chan %cnf'
    T.eq(c:take(), {}, 'no WHOX, no format sent')
    T.ok(T.log_lines 'error'[2]:find 'test does not support WHOX formats', 'and says why')
    T.command 'who +n alice'
    T.eq(c:take(), {}, 'nor a search by flags')
    T.ok(T.log_lines 'error'[3]:find('reads +n as a search by flags', 1, true), 'and says why')

    -- there o lists only operators with the mask 0
    T.command 'who 0 o'
    T.eq(c:take(), {'WHO 0 o'}, 'options without a format still go')
    c:recv ':srv 315 me * :End of /WHO list.'
    T.eq(events[#events].who.opers_only, true, 'operators only with 0')
    T.command 'who #chan o'
    c:take()
    c:recv ':srv 315 me #chan :End of /WHO list.'
    T.eq(events[#events].who.opers_only, false, 'not with a channel')
end)

T.case("Tab on who's options offers formats that fit the mask and our modes", function()
    local c = boot()
    c:recv ':srv 005 me WHOX :are supported'
    T.eq(T.complete_args('who ', 'al'), nil, 'the mask: the default, nicks and channels')
    T.eq(T.complete_args('who alice ', ''), {'%cuhsnfdlar', '%cnfar', '%nuhar', 'o', 'o%cuhsnfdlar'},
        'no address while not opered')
    T.eq(T.complete_args('who #chan ', ''), {'%uhsnfdlar', '%nfar', '%nuhar', 'o', 'o%uhsnfdlar'},
        "no channel for a channel's WHO")
    T.eq(T.complete_args('who !#chan ', 'o'), {'o', 'o%uhsnfdlar'}, 'operspy too, and the seed narrows')
    c:recv ':me MODE me :+o'
    T.eq(T.complete_args('who *.example ', '%n'), {'%nuihar'}, 'the address while opered')
    T.eq(T.complete_args('who alice %cn ', ''), {}, 'nothing past the options')

    c:recv ':srv 005 me -WHOX :are supported'
    T.eq(T.complete_args('who 0 ', ''), {'o'}, 'without WHOX, o after 0')
    T.eq(T.complete_args('who alice ', ''), {}, 'and nothing elsewhere')
end)

T.case('STATS gathers its replies until its letter ends, and keeps the errors the end follows', function()
    local c = boot({'chat', 'snotice', 'oper'})
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    T.command 'stats k'
    T.eq(c:take(), {'STATS k'}, 'sent')
    c:recv ':srv 216 me k bad.example * ~u :spam|by alice'
    c:recv ':srv 216 me k worse.example * * :flood'
    c:recv ':srv 219 me k :End of /STATS report'
    T.eq(#events, 1, 'emitted')
    local l = events[1].listing
    T.eq({l.kind, l.command, #l.messages, #l.errors}, {'stats', 'STATS k', 2, 0}, 'its replies')
    T.eq(T.log_lines 'stats', {'STATS k: 2 replies'}, 'one line')

    -- refused: the end follows the error
    T.command 'stats z'
    c:take()
    c:recv ':srv 481 me :Permission Denied - You\'re not an IRC operator'
    c:recv ':srv 219 me z :End of /STATS report'
    T.eq({#events[2].listing.messages, #events[2].listing.errors}, {0, 1}, 'the error kept')
    T.eq(last 'stats', 'STATS z: 0 replies, refused', 'said so')

    -- disabled, and the end follows
    T.command 'stats e'
    c:take()
    c:recv ':srv 517 me STATS e :This command has been administratively disabled'
    c:recv ':srv 219 me e :End of /STATS report'
    T.eq(#events[3].listing.errors, 1, 'disabled is kept')

    -- another server's, which isn't there
    T.command 'stats u far.example'
    T.eq(c:take(), {'STATS u far.example'}, 'to a server')
    c:recv ':srv 402 me other.example :No such server'
    c:recv ':srv 402 me far.example :No such server'
    T.eq(last 'stats', 'STATS u far.example: No such server', 'only its own error fails it')
    T.eq(#events, 3, 'and opens nothing')

    -- two at once without labels: the rows before another's end are its own
    T.command 'stats K'
    T.command 'stats o'
    c:take()
    c:recv ':srv 216 me K a.example * * :a'
    c:recv ':srv 219 me K :End of /STATS report'
    c:recv ':srv 243 me O *@* * alice admin -1'
    c:recv ':srv 219 me o :End of /STATS report'
    T.eq({#events[4].listing.messages, #events[5].listing.messages}, {1, 1}, 'each its own')
    T.eq(events[5].listing.messages[1].command, 243, 'the O-line')

    -- the same letter twice: each end goes to the first waiting
    T.command 'stats q'
    T.command 'stats q'
    c:take()
    c:recv ':srv 217 me q 1 first :x'
    c:recv ':srv 219 me q :End of /STATS report'
    c:recv ':srv 217 me q 1 second :x'
    c:recv ':srv 219 me q :End of /STATS report'
    T.eq({events[6].listing.messages[1][4], events[7].listing.messages[1][4]}, {'first', 'second'},
        'in the order sent')

    -- a server's answer is told from ours by its source, whichever comes first
    T.command 'stats k far.example'
    T.command 'stats k'
    c:take()
    c:recv ':srv 216 me k near.example * * :ours'
    c:recv ':srv 219 me k :End of /STATS report'
    c:recv ':far.example 216 me k remote.example * * :theirs'
    c:recv ':far.example 219 me k :End of /STATS report'
    T.eq({events[8].listing.command, events[8].listing.messages[1][3]}, {'STATS k', 'near.example'}, 'ours first')
    T.eq({events[9].listing.command, events[9].listing.messages[1][3]}, {'STATS k far.example', 'remote.example'},
        "then the server's")
    T.eq(next(HUB.tasks), nil, 'finished')

    T.command 'stats kk'
    T.eq(c:take(), {}, 'a word is no letter')
    T.ok(T.log_lines 'error'[1]:find 'one ASCII character', 'and says why')
    T.command 'stats é'
    T.eq(c:take(), {}, 'nor is a letter past ASCII, as the server names a byte')
end)

T.case('listings sent before and after a reload each get their own reply', function()
    local c = boot {}
    local events = {}
    local function listen()
        T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev)
            table.insert(events, ev.listing)
        end)
    end
    T.command 'stats q'
    T.command 'trace a.example'
    T.command 'stats k far.example'
    T.reload()
    listen()
    T.command 'stats q'
    T.command 'trace b.example'
    T.command 'stats k'
    c:take()
    c:recv ':srv 217 me q 1 first :x'
    c:recv ':srv 219 me q :End of /STATS report'
    c:recv ':srv 217 me q 1 second :x'
    c:recv ':srv 219 me q :End of /STATS report'
    c:recv ':srv 262 me b.example :End of TRACE'
    c:recv ':srv 262 me a.example :End of TRACE'
    c:recv ':srv 219 me k :End of /STATS report'
    c:recv ':far.example 219 me k :End of /STATS report'
    local commands = {}
    for i, l in ipairs(events) do commands[i] = l.command end
    T.eq(commands, {'STATS q', 'STATS q', 'TRACE b.example', 'TRACE a.example', 'STATS k', 'STATS k far.example'},
        'each ended by its own')
    T.eq({events[1].messages[1][4], events[2].messages[1][4]}, {'first', 'second'}, 'in the order sent')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('GeoIP databases are held as resources, opened once, and closed by a reload', function()
    T.boot {}
    local opens, closed = {}, {}
    local real = rawget(_G, 'mygeoip')
    rawset(_G, 'mygeoip', {
        GEOIP_ISP_EDITION = 4, GEOIP_ASNUM_EDITION_V6 = 21,
        open_db = function(edition)
            table.insert(opens, edition)
            if edition ~= 4 then error 'no such database' end
            local db = {n = #opens}
            function db.close(d) table.insert(closed, d.n) end
            return db
        end,
    })
    T.cleanup(function() rawset(_G, 'mygeoip', real) end)
    local geoip = T.require 'hub.runtime.geoip'
    local resources = T.require 'hub.runtime.resources'

    local db = T.ok(geoip.open(4), 'opened')
    T.eq(geoip.open(4), db, 'the same, again')
    T.eq(geoip.open(21), nil, 'one that fails')
    T.eq(geoip.open(21), nil, 'fails again')
    T.eq(opens, {4, 21}, 'each opened once')
    local kinds = {}
    for _, entry in resources.each() do kinds[entry.kind] = (kinds[entry.kind] or 0) + 1 end
    T.eq(kinds.geoip, 1, 'held as a resource')

    T.reload()
    geoip = T.require 'hub.runtime.geoip'
    T.eq(closed, {1}, 'closed by the reload')
    T.ok(geoip.open(4) ~= db, 'opened afresh')
    T.eq(geoip.open(21), nil, 'the one that failed, tried again')
    T.eq(opens, {4, 21, 4, 21}, 'once each in the new generation')
end)

T.case('queries and our modes need no feature', function()
    local c = boot {}
    for _, line in ipairs {'whois bob', 'wii bob', 'who #a', 'whowas bob', 'stats k', 'trace', 'etrace',
        'masktrace *@h.example', 'umode +i'}
    do
        T.command(line)
    end
    T.eq(c:take(), {'WHOIS bob', 'WHOIS bob bob', 'WHO #a', 'WHOWAS bob', 'STATS k', 'TRACE', 'ETRACE',
        'MASKTRACE *@h.example', 'MODE me +i'}, 'sent')
    T.eq(T.log_lines 'error', {}, 'none refused')
end)

T.case('on OFTC hybrid, a STATS refused for load ends there', function()
    local c = boot({'chat', 'snotice', 'oper'}, false, 'oftc-hybrid')
    T.command 'stats k'
    c:take()
    c:recv ':srv 263 me STATS :Server load is temporarily too heavy. Please wait a while and try again.'
    T.eq(T.log_lines 'stats', {'STATS k: Server load is temporarily too heavy. Please wait a while and try again.'},
        'failed')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('a VERSION, ADMIN or LUSERS refused for load ends there, as Solanum sends no end after', function()
    local c = boot({'chat', 'snotice', 'oper'})
    T.command 'version far.example'
    c:take()
    c:recv ':srv 263 me VERSION :Server load is temporarily too heavy. Please wait a while and try again.'
    T.eq(T.log_lines 'version', {'VERSION far.example: Server load is temporarily too heavy. Please wait a while and try again.'},
        'failed')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('on OFTC hybrid, a MOTD refused for load ends there', function()
    local c = boot({'chat', 'snotice', 'oper'}, false, 'oftc-hybrid')
    T.command 'motd far.example'
    c:take()
    c:recv ':srv 263 me MOTD :Server load is temporarily too heavy. Please wait a while and try again.'
    T.eq(T.log_lines 'motd', {'MOTD far.example: Server load is temporarily too heavy. Please wait a while and try again.'},
        'failed')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case("our ADMIN ends after its last line, which needn't be the email", function()
    local c = boot({'chat', 'snotice', 'oper'})
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    T.command 'admin'
    T.eq(c:take(), {'ADMIN', 'ISON me'}, 'fenced')
    c:recv ':srv 256 me srv.example :Administrative info'
    c:recv ':srv 257 me :Example Network'
    c:recv ':srv 303 me :me'
    T.eq(#events, 1, 'shown')
    T.eq(#events[1].listing.messages, 2, 'both lines')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case("with labels an ADMIN, ours or another server's, ends with its labeled reply", function()
    local c = boot({'chat', 'snotice', 'oper'}, true)
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    T.command 'admin'
    T.eq(c:take(), {'@label=sc1 ADMIN'}, 'labeled, not fenced')
    c:recv '@label=sc1 :srv BATCH +b labeled-response'
    c:recv '@batch=b :srv 256 me srv.example :Administrative info'
    c:recv '@batch=b :srv 257 me :Example Network'
    c:recv ':srv BATCH -b'
    T.command 'admin far.example'
    T.eq(c:take(), {'@label=sc2 ADMIN far.example'}, 'labeled')
    c:recv '@label=sc2 :srv BATCH +r labeled-response'
    c:recv '@batch=r :far.example 256 me far.example :Administrative info'
    c:recv ':srv BATCH -r'
    T.eq({#events, #events[1].listing.messages, #events[2].listing.messages}, {2, 2, 1}, 'each shown')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case("our ADMIN and an OFTC hybrid TESTLINE, both fenced, each take their own fence", function()
    local c = boot({'chat', 'snotice', 'oper'}, false, 'oftc-hybrid')
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    T.command 'admin'
    T.command 'testline *@192.0.2.1'
    T.eq(c:take(), {'ADMIN', 'ISON me', 'TESTLINE *@192.0.2.1', 'ISON me'}, 'both fenced')
    c:recv ':srv 256 me srv.example :Administrative info'
    c:recv ':srv 303 me :me'
    c:recv ':srv 725 me K 0 *@192.0.2.1 :spam | '
    c:recv ':srv 303 me :me'
    T.eq({events[1].listing.kind, #events[1].listing.messages}, {'admin', 1}, 'the ADMIN')
    T.eq({events[2].listing.kind, #events[2].listing.messages}, {'testline', 1}, 'the TESTLINE')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('TRACE, ETRACE and MASKTRACE end at RPL_ENDOFTRACE, each its own', function()
    local c, oper = boot({'chat', 'snotice', 'oper'})
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    T.command 'trace'
    T.eq(c:take(), {'TRACE'}, 'TRACE')
    c:recv ':srv 204 me Oper opers alice[a@192.0.2.1] (192.0.2.1) 5 0'
    c:recv ':srv 205 me User users bob[b@192.0.2.2] (192.0.2.2) 9 60'
    c:recv ':srv 209 me Class users 1'
    c:recv ':srv 262 me srv.example :End of TRACE'
    T.eq(#events[1].listing.messages, 3, 'every row')

    -- no such target: no end follows
    T.command 'trace nowhere'
    c:take()
    c:recv ':srv 402 me nowhere :No such server'
    T.eq(last 'trace', 'TRACE nowhere: No such server', 'failed')

    -- an oper command's refusal isn't TRACE's
    T.command 'trace'
    c:take()
    c:recv ':srv 481 me :Permission Denied'
    c:recv ':srv 262 me srv.example :End of TRACE'
    T.eq(#events, 2, 'still ended')

    -- two traces at once: each end goes to the first waiting
    T.command 'trace'
    T.command 'etrace'
    T.eq(c:take(), {'TRACE', 'ETRACE'}, 'both sent')
    c:recv ':srv 205 me User users bob[b@192.0.2.2] (192.0.2.2) 9 60'
    c:recv ':srv 262 me srv.example :End of TRACE'
    c:recv ':srv 709 me User users bob b h.example 192.0.2.2 :Bob'
    c:recv ':srv 262 me srv.example :End of TRACE'
    T.eq({events[3].listing.kind, events[3].listing.messages[1].command}, {'trace', 205}, 'TRACE its own')
    T.eq({events[4].listing.kind, events[4].listing.messages[1].command}, {'etrace', 709}, 'ETRACE its own')

    T.command 'etrace -full'
    T.eq(c:take(), {'ETRACE -full'}, 'ETRACE')
    c:recv ':srv 708 me User users bob b h.example 192.0.2.2 cap-notify :Bob'
    c:recv ':srv 262 me srv.example :End of TRACE'
    T.eq(#events[5].listing.messages, 1, 'its row')

    -- anything but its options is a nick
    T.command 'etrace -ful'
    c:take()
    c:recv ':srv 401 me -ful :No such nick/channel'
    T.eq(last 'etrace', 'ETRACE -ful: No such nick/channel', 'no such nick')

    T.command 'masktrace *@h.example Bob*'
    T.eq(c:take(), {'MASKTRACE *@h.example Bob*'}, 'MASKTRACE with a realname')
    c:recv ':srv 709 me User leaf.example bob b h.example 192.0.2.2 :Bob'
    c:recv ':srv 262 me srv.example :End of TRACE'
    T.eq({#events[6].listing.messages, events[6].listing.relabel}, {1, {class = 'server'}}, 'the server in the class')

    local listing = T.require 'hub.features.queries.listing'
    T.eq({listing.masktrace_mask 'n!u@h', listing.masktrace_mask 'u@h!x', listing.masktrace_mask '*!@h',
        listing.masktrace_mask 'u@', listing.masktrace_mask 'nobody'}, {true, true, false, false, false},
        'masks as the server splits them')
    T.command 'masktrace nobody'
    T.eq(c:take(), {}, 'a mask MASKTRACE refuses sends nothing')
    T.ok(T.log_lines 'error'[1]:find('not a [nick!]user@host mask', 1, true), 'and says why')

    -- the staged K-Line's trace opens the table too
    oper.prepare_kline('test', 'n', '~u', 'h.example', '192.0.2.9')
    c:take()
    oper.trace('test')
    T.eq(c:take(), {'MASKTRACE *@192.0.2.9'}, 'the staged mask')
    c:recv ':srv 262 me srv.example :End of TRACE'
    T.eq(#events, 7, 'shown')
    for _, t in pairs(HUB.tasks) do T.ok(t.name ~= 'masktrace', 'finished') end
end)

T.case('MOTD and INFO list their lines, each told by its end', function()
    local c = boot {}
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    T.command 'motd'
    T.command 'info'
    T.eq(c:take(), {'MOTD', 'INFO'}, 'sent')
    c:recv ':srv 375 me :- srv Message of the Day -'
    c:recv ':srv 372 me :- hello'
    c:recv ':srv 371 me :Solanum'
    c:recv ':srv 372 me :- world'
    c:recv ':srv 376 me :End of /MOTD command.'
    c:recv ':srv 374 me :End of /INFO list.'
    T.eq({events[1].listing.kind, #events[1].listing.messages, events[1].listing.messages[2][2]},
        {'motd', 2, '- world'}, 'the MOTD lines, not their start')
    T.eq({events[2].listing.kind, #events[2].listing.messages}, {'info', 1}, 'the INFO line')
    T.eq(T.log_lines 'motd', {'MOTD: 2 replies'}, 'one line')

    -- a server's MOTD is told from ours by its source
    T.command 'motd far.example'
    T.command 'motd'
    c:take()
    c:recv ':srv 372 me :- ours'
    c:recv ':srv 376 me :End of /MOTD command.'
    c:recv ':far.example 372 me :- theirs'
    c:recv ':far.example 376 me :End of /MOTD command.'
    T.eq({events[3].listing.command, events[3].listing.messages[1][2]}, {'MOTD', '- ours'}, 'ours first')
    T.eq({events[4].listing.command, events[4].listing.messages[1][2]}, {'MOTD far.example', '- theirs'},
        "then the server's")

    -- a STATS pending keeps its rows through a MOTD's end
    T.command 'stats k'
    T.command 'motd'
    c:take()
    c:recv ':srv 216 me k bad.example * ~u :spam'
    c:recv ':srv 422 me :MOTD File is missing'
    c:recv ':srv 219 me k :End of /STATS report'
    T.eq(last 'motd', 'MOTD: MOTD File is missing', 'no MOTD fails it')
    T.eq({events[5].listing.kind, #events[5].listing.messages}, {'stats', 1}, 'the STATS its own')

    T.command 'info nowhere'
    c:take()
    c:recv ':srv 402 me nowhere :No such server'
    T.eq(last 'info', 'INFO nowhere: No such server', 'no such server')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('HELP lists its lines, and fails on a topic it has none of', function()
    local c = boot {}
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)

    T.command 'serverhelp'
    T.command 'serverhelp nosuch'
    T.eq(c:take(), {'HELP', 'HELP nosuch'}, 'sent')
    c:recv ':srv 704 me index :Help topics available to users:'
    c:recv ':srv 705 me index :ADMIN    AWAY'
    c:recv ':srv 706 me index :End of /HELP.'
    c:recv ':srv 524 me nosuch :Help not found'
    T.eq({events[1].listing.kind, #events[1].listing.messages}, {'help', 2}, 'the start and the text')
    T.eq(T.log_lines 'help', {'HELP: 2 replies', 'HELP nosuch: Help not found'}, 'and the topic not found')
    T.eq(#events, 1, 'opens nothing')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('/accept shows the accept list, and changes it then shows it', function()
    local events
    local function listen()
        events = {}
        T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.accept', 'test',
            function(ev) table.insert(events, ev) end)
    end
    local c = boot {}
    listen()

    T.command 'accept'
    T.eq(c:take(), {'ACCEPT *'}, 'with none, the list')
    -- Solanum: a nick an argument, the last with a space after
    c:recv ':srv 281 me alice bob '
    c:recv ':srv 281 me carol'
    c:recv ':srv 282 me :End of /ACCEPT list.'
    T.eq(events[1].accept.nicks, {'alice', 'bob', 'carol'}, 'every nick')
    T.eq(T.log_lines 'accept', {'accept list: 3 nicks'}, 'logged as a line that opens it')

    T.command 'accept dave -bob'
    T.eq(c:take(), {'ACCEPT dave,-bob', 'ACCEPT *'}, 'changes in one ACCEPT, then the list')
    c:recv ':srv 282 me :End of /ACCEPT list.'
    T.eq(events[2].accept.nicks, {}, 'an empty list')

    T.command 'accept a,b'
    T.command 'accept *'
    T.command 'accept --x'
    T.eq(c:take(), {}, 'what the server would read otherwise goes nowhere')
    T.eq(next(HUB.tasks), nil, 'finished')

    -- without labels, one fetch at a time: one asked for meanwhile follows
    T.command 'accept -alice'
    T.command 'accept -bob'
    T.eq(c:take(), {'ACCEPT -alice', 'ACCEPT *', 'ACCEPT -bob'}, 'the second fetch waits')
    c:recv ':srv 281 me bob carol '
    c:recv ':srv 282 me :End of /ACCEPT list.'
    T.eq(events[3].accept.nicks, {'bob', 'carol'}, 'the first list')
    T.eq(c:take(), {'ACCEPT *'}, 'then the second fetch')
    c:recv ':srv 281 me carol '
    c:recv ':srv 282 me :End of /ACCEPT list.'
    T.eq({#events, events[4].accept.nicks}, {4, {'carol'}}, 'the list as it is now')
    T.eq(next(HUB.tasks), nil, 'one task, finished')

    -- OFTC hybrid: the nicks in the last argument
    c = boot({}, false, 'oftc-hybrid')
    listen()
    T.command 'accept'
    c:take()
    c:recv ':srv 281 me :alice bob'
    c:recv ':srv 282 me :End of /ACCEPT list.'
    T.eq(events[1].accept.nicks, {'alice', 'bob'}, "hybrid's list")

    -- a server without ACCEPT
    T.command 'accept'
    c:take()
    c:recv ':srv 421 me ACCEPT :Unknown command'
    T.eq(T.log_lines 'accept'[#T.log_lines 'accept'], 'ACCEPT: Unknown command', 'refused')
    T.eq(next(HUB.tasks), nil, 'and done')

    -- with labeled-response, the list comes in the reply's batch
    c = boot({}, true)
    listen()
    T.command 'accept'
    local line = c:take()[1]
    local label = line:match '^@label=([^ ;]+) ACCEPT %*$'
    T.ok(label, line)
    c:recv('@label=' .. label .. ' :srv BATCH +b labeled-response')
    c:recv '@batch=b :srv 281 me alice '
    c:recv '@batch=b :srv 282 me :End of /ACCEPT list.'
    c:recv ':srv BATCH -b'
    T.eq(events[1].accept.nicks, {'alice'}, 'the labeled list')

    T.require 'hub.net.manager'.disconnect 'test'
    T.require 'hub.features.queries'.accept('test', {'bob'})
    T.eq(T.log_lines 'accept'[#T.log_lines 'accept'], 'test is not connected', 'nor while not connected')
end)

T.case('LUSERS, PRIVS and SCAN gather as listings, and FINDFORWARDS is sent', function()
    local c = boot {}
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    local function last(category) local l = T.log_lines(category) return l[#l] end

    T.command 'lusers'
    T.command 'lusers far.example'
    T.eq(c:take(), {'LUSERS', 'LUSERS * far.example'}, 'the mask before a server')
    c:recv ':srv 251 me :There are 1 users and 2 invisible on 3 servers'
    c:recv ':srv 252 me 4 :IRC Operators online'
    c:recv ':srv 255 me :I have 3 clients and 1 servers'
    c:recv ':srv 265 me 3 10 :Current local users 3, max 10'
    c:recv ':srv 266 me 3 10 :Current global users 3, max 10'
    c:recv ':srv 250 me :Highest connection count: 11 (10 clients) (50 connections received)'
    c:recv ':far.example 251 me :There are 9 users'
    c:recv ':far.example 250 me :Highest connection count: 1'
    T.eq({events[1].listing.kind, #events[1].listing.messages}, {'lusers', 6}, 'every line, to the end')
    T.eq({events[2].listing.command, #events[2].listing.messages}, {'LUSERS * far.example', 2}, "the server's")

    -- the last line is the one without "* "; a nick's server answers
    T.command 'privs'
    T.command 'privs bob'
    T.eq(c:take(), {'PRIVS', 'PRIVS bob'}, 'sent')
    c:recv ':far.example 270 me bob :* oper:general oper:kline'
    c:recv ':srv 270 me me :oper:general'
    c:recv ':far.example 270 me bob :operator:bob privset:local_op'
    T.eq({events[3].listing.command, #events[3].listing.messages}, {'PRIVS', 1}, 'ours')
    T.eq({events[4].listing.command, #events[4].listing.messages}, {'PRIVS bob', 2}, "bob's, both lines")

    T.command 'privs alice'
    c:take()
    c:recv ':srv 723 me privs :Insufficient oper privs'
    T.eq(last 'privs', 'PRIVS alice: Insufficient oper privs', 'refused')

    T.command 'scan +o-i global list-max 5 mask *!*@*.example'
    T.eq(c:take(), {'SCAN UMODES +o-i global list-max 5 mask *!*@*.example'}, 'SCAN with options')
    c:recv ':srv 751 me alice a h.example 192.0.2.1 srv.example +ow :Alice'
    c:recv ':srv 750 me 1 :matches'
    T.eq({events[5].listing.kind, #events[5].listing.messages}, {'scan', 2}, 'the user and the count')

    T.command 'scan +o globl'
    T.command 'scan o'
    T.command 'scan +o list-max'
    T.eq(c:take(), {}, 'a SCAN the server would refuse sends nothing')

    T.command 'findforwards #a'
    T.eq(c:take(), {'FINDFORWARDS #a'}, 'FINDFORWARDS')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('a labeled PRIVS with nothing to show is an empty listing', function()
    local c = boot({}, true)
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    T.command 'privs bob'
    local line = c:take()[1]
    local label = line:match '^@label=([^ ;]+)'
    T.ok(label, line)
    c:recv('@label=' .. label .. ' :srv ACK')
    T.eq({#events, #events[1].listing.messages}, {1, 0}, 'shown empty')
end)

T.case('LUSERS goes without a label, as Solanum batches none of it for an oper', function()
    local c = boot({}, true)
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    T.command 'lusers'
    T.eq(c:take(), {'LUSERS'}, 'unlabeled')
    c:recv ':srv 251 me :There are 1 users and 2 invisible on 3 servers'
    c:recv ':srv 252 me 4 :IRC Operators online'
    c:recv ':srv 250 me :Highest connection count: 11'
    T.eq({#events, events[1] and #events[1].listing.messages}, {1, 3}, 'every line')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('CHANTRACE lists a channel like MASKTRACE, and fails on its channel errors', function()
    local c = boot({'chat', 'snotice', 'oper'})
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)

    T.command 'chantrace #a'
    T.eq(c:take(), {'CHANTRACE #a'}, 'sent')
    c:recv ':srv 709 me User leaf.example bob b h.example 192.0.2.2 :Bob'
    c:recv ':srv 709 me Oper srv.example alice a h.example 192.0.2.1 :Alice'
    -- the end names our server, not the channel
    c:recv ':srv 262 me srv.example :End of TRACE'
    T.eq({events[1].listing.kind, #events[1].listing.messages, events[1].listing.relabel},
        {'chantrace', 2, {class = 'server'}}, 'every user, the server in the class')

    T.command 'chantrace !#b'
    T.eq(c:take(), {'CHANTRACE !#b'}, 'operspy')
    c:recv ':srv 403 me #b :No such channel'
    T.eq(T.log_lines 'chantrace', {'CHANTRACE #a: 2 replies', 'CHANTRACE !#b: No such channel'},
        'no such channel, named without the !')

    -- without operspy the ! stays in the name looked up
    T.command 'chantrace !#d'
    c:take()
    c:recv ':srv 403 me !#d :No such channel'
    T.eq(T.log_lines 'chantrace'[3], 'CHANTRACE !#d: No such channel', 'no such channel, named with the !')

    T.command 'chantrace #c'
    c:take()
    c:recv ':srv 442 me #c :You\'re not on that channel'
    T.eq(T.log_lines 'chantrace'[4], "CHANTRACE #c: You're not on that channel", 'not on it')
    T.eq(next(HUB.tasks), nil, 'finished')

    T.command 'chantrace bob'
    T.eq(c:take(), {}, 'a nick sends nothing')
    T.ok(T.log_lines 'error'[1]:find('not a channel', 1, true), 'and says why')
end)

T.case('CHANTRACE is not on OFTC hybrid', function()
    local c = boot({'chat', 'snotice', 'oper'}, false, 'oftc-hybrid')
    T.command 'chantrace #a'
    T.eq(c:take(), {}, 'nothing sent')
    T.ok(T.log_lines 'error'[1]:find('no CHANTRACE', 1, true), 'said so')
end)

T.case('with labeled-response a listing takes its own reply', function()
    local c = boot({'chat', 'snotice', 'oper'}, true)
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    T.command 'trace'
    local sent = c:take()[1]
    local label = sent:match '^@label=([^ ]+) TRACE$'
    T.ok(label, 'labeled')
    c:recv('@label=' .. label .. ' :srv BATCH +b labeled-response')
    c:recv '@batch=b :srv 205 me User users bob[b@192.0.2.2] (192.0.2.2) 9 60'
    c:recv '@batch=b :srv 262 me srv.example :End of TRACE'
    c:recv ':srv BATCH -b'
    T.eq(#events[1].listing.messages, 1, 'its rows')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('/list sends the filters ELIST offers, in an order every server reads alike', function()
    local c = boot {'chat'}
    local function last(category) local l = T.log_lines(category) return l[#l] end
    local function list(args)
        T.command('list ' .. args)
        T.require 'hub.runtime.task'.cancel_all()
        return c:take()
    end

    -- before ELIST, only a channel by name
    T.eq(list '#chan', {'LIST #chan'}, 'a channel needs no ELIST')
    T.eq(list '>10', {}, 'nothing else')
    T.eq(last 'error', '/list: test has no LIST by user count (ELIST=none)', 'said so')
    T.eq(T.require 'hub.runtime.log'.errors().total, 0, 'a failure, not an error')

    c:recv ':srv 005 me CHANTYPES=#& ELIST=MNU :are supported'
    T.eq(list '>9 <100', {'LIST >9,<100'}, 'users')
    T.eq(list 'C<60', {}, 'no creation time')
    T.eq(last 'error', '/list: test has no LIST by creation time (ELIST=MNU)', 'said so')

    c:recv ':srv 005 me ELIST=cmntu :are supported'
    T.eq(list '!*bot* T<60 #a* C>5,<3', {'LIST <3,C>5,T<60,#a*,!*bot*'}, 'the masks last, commas or spaces')
    T.eq(list '!*bot*', {'LIST *,!*bot*'}, 'the exclusion never first')
    T.eq(list '&x*', {'LIST &x*'}, 'any channel type')
    T.eq(list '>0', {'LIST >0'}, 'more than none')

    for _, bad in ipairs {
        {'foo*', 'a mask starts with a channel type (#&), * or ?: foo*'},
        {'!bar', 'a mask starts with a channel type (#&), * or ?: !bar'},
        {'<0', '<0 lists nothing'},
        {'>x', 'not a number: >x'},
        {'>99999999', 'too large: >99999999'},
        {'T<', 'not a number: T<'},
        {'#a* #b*', 'one mask filter: #b*'},
        {'>1 >2', 'one >n filter: >2'},
        {'>1 <9 C<1 C>1 T<1 T>1 #a* !#b*', 'at most 7 filters'},
        {'-x', 'a mask starts with a channel type (#&), * or ?: -x'},
    } do
        T.eq(list(bad[1]), {}, bad[1] .. ' not sent')
        T.eq(last 'error', '/list: ' .. bad[2], bad[1])
    end

    -- OFTC hybrid reads C the other way about
    c = boot({'chat'}, false, 'oftc-hybrid')
    c:recv ':srv 005 me CHANTYPES=# ELIST=CMNTU :are supported'
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)
    T.command 'list C<60 T<60'
    T.eq(c:take(), {'LIST C>60,T<60'}, 'C turned around')
    c:recv ':srv 323 me :End of /LIST'
    T.eq({events[1].listing.command, last 'list'}, {'LIST C<60,T<60', 'LIST C<60,T<60: 0 replies'}, 'shown as typed')
end)

T.case('LIST lists its channels to the end, one at a time, and fails on refusals', function()
    local c = boot({'chat'}, true)
    c:recv ':srv 005 me CHANTYPES=# ELIST=CMNTU :are supported'
    local function last(category) local l = T.log_lines(category) return l[#l] end
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'query.listing', 'test', function(ev) table.insert(events, ev) end)

    T.command 'list'
    T.eq(c:take(), {'@label=sc1 LIST'}, 'labeled')
    T.command 'list'
    T.eq(c:take(), {}, 'another would stop it')
    T.eq(last 'error', '/list: a LIST is running on test', 'said so')
    c:recv '@label=sc1 :srv BATCH +b labeled-response'
    c:recv '@batch=b :srv 321 me Channel :Users  Name'
    c:recv '@batch=b :srv 322 me #a 12 :topic a'
    c:recv '@batch=b :srv 322 me #b 3 :'
    c:recv '@batch=b :srv 323 me :End of /LIST'
    c:recv ':srv BATCH -b'
    local l = events[1].listing
    T.eq({l.kind, l.command, #l.messages, l.sort}, {'list', 'LIST', 2, {header = 'users', descending = true}},
        'its channels, the biggest first')
    T.eq(last 'list', 'LIST: 2 replies', 'logged')

    -- paced: refused, the end after
    T.command 'list >0'
    c:take()
    c:recv '@label=sc2 :srv BATCH +b labeled-response'
    c:recv '@batch=b :srv 263 me LIST :This command could not be completed because it has been used recently, and is rate-limited.'
    c:recv '@batch=b :srv 323 me :End of /LIST'
    c:recv ':srv BATCH -b'
    T.eq(last 'list', 'LIST >0: This command could not be completed because it has been used recently, and is rate-limited.',
        'failed')

    -- a channel named alone that isn't there
    T.command 'list #gone'
    c:take()
    c:recv '@label=sc3 :srv BATCH +b labeled-response'
    c:recv '@batch=b :srv 321 me Channel :Users  Name'
    c:recv '@batch=b :srv 401 me #gone :No such nick/channel'
    c:recv '@batch=b :srv 323 me :End of /LIST'
    c:recv ':srv BATCH -b'
    T.eq(last 'list', 'LIST #gone: No such nick/channel', 'no such channel')
    T.eq(#events, 1, 'neither shown')

    -- OFTC hybrid: no end after either refusal
    c = boot({'chat'}, false, 'oftc-hybrid')
    T.command 'list'
    c:take()
    c:recv ':srv 263 me LIST :Server load is temporarily too heavy. Please wait a while and try again.'
    T.eq(next(HUB.tasks), nil, 'paced ends it')
    c:recv ':srv 005 me CHANTYPES=# ELIST=CMNTU :are supported'
    T.command 'list >1'
    c:take()
    c:recv ':srv 521 me :Bad list syntax, type /QUOTE HELP LIST'
    T.eq(last 'list', 'LIST >1: Bad list syntax, type /QUOTE HELP LIST', 'bad syntax ends it')
    T.eq(next(HUB.tasks), nil, 'finished')
end)

T.case('a lookup falls back to WHOWAS for a user who has left', function()
    local c = boot()
    local lookup = T.require 'hub.features.queries.lookup'
    local task = T.require 'hub.runtime.task'
    -- lookup(nick) in a network task, and what it found or why not
    local function run(nick)
        local result = {}
        task.spawn('lookup', {net = 'test'}, function(t)
            result.found, result.why = lookup(t, nick)
        end)
        return result
    end
    -- the user left: WHO finds nobody, WHOWAS asks after them
    local function gone(nick)
        local r = run(nick)
        T.eq(c:take(), {'WHO ' .. nick .. ' %tuihn,696'}, 'WHO first')
        c:recv(':srv 315 me ' .. nick .. ' :End of /WHO list.')
        T.eq(c:take(), {'WHOWAS ' .. nick .. ' 1'}, 'then WHOWAS')
        return r
    end

    local r = gone 'a'
    c:recv ':srv 314 me a u h.example * :Real Name'
    c:recv ':srv 338 me a 192.0.2.5 :actually using host'
    T.eq(r.found, {nick = 'a', user = 'u', host = 'h.example', ip = '192.0.2.5'}, 'with the address an oper sees')

    r = gone 'b'
    c:recv ':srv 314 me b u h.example * :Real Name'
    c:recv ':srv 369 me b :End of WHOWAS'
    T.eq(r.found, {nick = 'b', user = 'u', host = 'h.example'}, 'without it')

    r = gone 'c'
    c:recv ':srv 406 me c :There was no such nickname'
    T.eq({r.found, r.why}, {nil, 'Failed to find c'}, 'never here')

    r = gone 'd'
    c:recv ':srv 369 me d :End of WHOWAS'
    T.eq({r.found, r.why}, {nil, 'Failed to find d'}, 'no entry')

    r = gone 'e'
    c:recv ':srv 338 me e 192.0.2.6 :actually using host'
    T.eq({r.found, r.why}, {nil, 'Missing 314 response for e'}, 'an address without the user')
end)

T.case('on OFTC hybrid, a lookup asks WHOIS, and WHOWAS when there is no such nick', function()
    local c = boot(nil, false, 'oftc-hybrid')
    local lookup = T.require 'hub.features.queries.lookup'
    local result = {}
    T.require 'hub.runtime.task'.spawn('lookup', {net = 'test'}, function(t)
        result.found, result.why = lookup(t, 'gone')
    end)
    T.eq(c:take(), {'WHOIS gone'}, 'WHOIS for WHO')
    c:recv ':srv 401 me gone :No such nick/channel'
    T.eq(c:take(), {'WHOWAS gone 1'}, 'then WHOWAS')
    c:recv ':srv 406 me gone :There was no such nickname'
    T.eq({result.found, result.why}, {nil, 'Failed to find gone'}, 'not found')
end)

T.run()
