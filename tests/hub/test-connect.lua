-- A network's connections (net/manager.lua): connecting through layers,
-- how a connection ends and what comes next, liveness, quitting, and
-- what a reload keeps.
--
-- Run with:  snowcone tests/hub/test-connect.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local FakeTransport = dofile(here .. '/fake_transport.lua')
local N = dofile(here .. '/netlib.lua')(T)
local network, boot, rec, manager, record = N.network, N.boot, N.rec, N.manager, N.record
local fire_reconnect = N.fire_reconnect

T.case("the server's ERROR is the reason the connection ended", function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    local closed = record 'net.closed'
    c:recv 'ERROR :Closing Link: 192.0.2.1 (K-Lined)'
    c:finish 'end of stream'
    T.eq(closed[1].reason, 'server: Closing Link: 192.0.2.1 (K-Lined)', 'reason')
    local lines = T.log_lines 'irc'
    local found
    for _, line in ipairs(lines) do
        found = found or line:find('disconnected: server: Closing Link', 1, true)
    end
    T.ok(found, 'in the status log')
    T.ok(rec().reconnect_timer, 'still reconnects')
end)

T.case('progress is logged, and the current step kept until connected', function()
    local fake = boot {network('test')}
    local c = fake.last()
    c:progress('start', 'connecting to irc:6697')
    T.eq(rec().step, 'connecting to irc:6697', 'step')
    c:progress('done', 'TCP connected to 192.0.2.1:6697', {layer = 0, type = 'tcp', endpoint = '192.0.2.1:6697'})
    c:progress('start', 'TLS with irc 100%')
    T.eq(rec().step, 'TLS with irc 100%', 'next step')
    c:progress('done', 'TLS with irc 100% established', {layer = 1, type = 'tls', server_cert = FakeTransport.cert()})
    local found = {}
    for _, line in ipairs(T.log_lines 'irc') do
        if line:find('established', 1, true) or line:find('connected to', 1, true) then
            table.insert(found, line)
        end
    end
    T.eq(found, {'TCP connected to 192.0.2.1:6697', 'TLS with irc 100% established'}, 'finished steps are logged, once')
    c:con()
    T.eq(rec().step, nil, 'cleared once connected')
    T.eq(T.log_lines('irc')[#T.log_lines 'irc'], 'TLS with irc 100% established', 'the last step ends the log')
    T.eq(rec().transport, 'tcp=192.0.2.1:6697 tls', 'described')

    c:finish 'gone'
    fire_reconnect 'test'
    local second = fake.last()
    second:progress('start', 'connecting to irc:6697')
    c:progress('start', 'stale')
    T.eq(rec().step, 'connecting to irc:6697', 'an earlier attempt is ignored')
    local closed = record 'net.closed'
    HUB.current.routes['net.check_liveness'](rec().since + 61)
    T.eq(closed[1].reason, 'connect timeout: connecting to irc:6697', 'a timeout names the step')
    T.eq(rec().step, nil, 'cleared when the attempt ends')
end)

T.case('a ban waits the longest delay, and a stable session resets it', function()
    local fake = boot {network('test')}
    local c = fake.last()
    c:con()
    c:recv ':srv CAP * LS :'
    local closed = record 'net.closed'
    c:recv ':srv 465 * :You are banned from this server- spamming'
    c:recv 'ERROR :Closing Link: 192.0.2.1 (K-Lined)'
    c:finish 'end of stream'
    T.eq(closed[1].kind, 'banned', 'kind')
    T.eq(closed[1].reason, 'banned: You are banned from this server- spamming', 'the 465 text')
    T.eq(rec().backoff, 8, 'at max_delay')
    T.ok(rec().reconnect_at - T.require 'hub.runtime.clock'.now() >= 8, 'retry waits it')
    T.eq(rec().closed.text, closed[1].reason, 'kept for the views')

    fire_reconnect 'test'
    c = fake.last()
    T.register(c)
    T.eq(rec().closed, nil, 'forgotten once registered')
    rec().registered_at = rec().registered_at - 61
    c:finish 'gone'
    T.eq(rec().backoff, 2, 'reset after a stable session, then doubled')
end)

T.case('each way a connection ends has its kind', function()
    local fake = boot {network('test')}
    local closed = record 'net.closed'
    local c = fake.last()
    T.register(c)
    c:finish 'reset by peer'
    fire_reconnect 'test'
    c = fake.last()
    T.register(c)
    manager().reconnect 'test'
    c = fake.last()
    T.register(c)
    manager().disconnect 'test'
    c:finish()
    local kinds = {}
    for _, ev in ipairs(closed) do table.insert(kinds, ev.kind .. ' ' .. ev.reason) end
    T.eq(kinds, {'stream reset by peer', 'local reconnecting', 'local quit'}, 'kinds')
    T.eq(rec().reconnect_timer, nil, 'no reconnect after our own')
end)

T.case('events from an earlier attempt are dropped', function()
    local fake = boot {network('test')}
    local first = fake.last()
    T.register(first)
    first:take()

    manager().reconnect 'test'
    T.ok(first.closed, 'first connection closed')
    local second = fake.last()
    T.ok(second ~= first, 'new connection')
    T.eq(rec().attempt, 2, 'attempt')

    local messages = record 'irc.message'
    first:recv ':srv NOTICE me :stale'
    first:finish 'late end'
    T.eq(messages, {}, 'stale message ignored')
    T.eq(rec().phase, 'connecting', 'stale END ignored')

    second:con()
    T.eq(rec().phase, 'registering', 'new attempt proceeds')
end)

T.case('two networks are independent', function()
    local fake = boot {network('a'), network('b')}
    T.eq(#fake.conns, 2, 'both connect')
    local ca, cb = fake.conns[1], fake.conns[2]
    T.eq({ca.socket.host, cb.socket.host}, {'a.test', 'b.test'}, 'hosts')
    T.register(ca)
    T.register(cb, {isupport = 'CASEMAPPING=ascii'})

    local messages = record 'irc.message'
    ca:recv ':x!u@h PRIVMSG me :to a'
    cb:recv ':y!u@h PRIVMSG me :to b'
    T.eq(#messages, 2, 'two messages')
    T.eq({messages[1].net, messages[1].msg[2]}, {'a', 'to a'}, 'first attributed to a')
    T.eq({messages[2].net, messages[2].msg[2]}, {'b', 'to b'}, 'second attributed to b')

    ca:finish 'reset'
    T.eq(rec('a').phase, 'idle', 'a closed')
    T.eq(rec('b').phase, 'connected', 'b untouched')
    T.ok(not cb.closed, 'b connection open')
end)

T.case('reconnect backoff grows and resets after a stable session', function()
    local fake = boot {network('test')}
    local function drop()
        fake.last():finish 'reset'
        local backoff = rec().backoff
        fire_reconnect 'test'
        return backoff
    end

    T.eq(rec().backoff, 1, 'initial')
    T.eq({drop(), drop(), drop(), drop()}, {2, 4, 8, 8}, 'doubles up to max_delay')

    T.register(fake.last())
    rec().registered_at = rec().registered_at - 61
    T.eq(drop(), 2, 'reset to min_delay after a stable session, then doubled')
end)

T.case('a refused connection retries; a configuration error does not', function()
    local fake = boot({network('test')}, {})
    fake.last():finish 'reset'
    fire_reconnect 'test'
    -- a refusal ends the attempt like any other stream error
    fake.last():finish 'connection refused'
    T.eq(rec().phase, 'idle', 'idle after refusal')
    T.ok(rec().reconnect_timer, 'retry scheduled')

    local fake2 = boot {network('test', {layers = {{type = 'tls', client_cert = 'not a certificate'}}})}
    T.eq(#fake2.conns, 0, 'no attempt with an unreadable certificate')
    T.eq(rec().target, 'idle', 'target dropped to idle')
    T.ok(not rec().reconnect_timer, 'no retry')
end)

T.case('a socks5 password that resolves empty stops the connect', function()
    local fake = boot {network('test', {layers = {{type = 'socks5', host = 'p', port = 1080,
        username = 'u', password = {command = 'printf', arguments = {''}}}}})}
    T.wait_until(function() return rec().target == 'idle' end, 'target dropped to idle')
    T.eq(#fake.conns, 0, 'no attempt')
    T.ok(not rec().reconnect_timer, 'no retry')
    T.ok(table.concat(T.log_lines 'irc', '\n'):find('socks5 password must not be empty', 1, true), 'reason logged')
end)

local cert_a <const>, pin_a <const> = FakeTransport.cert()
local cert_b <const>, pin_b <const> = FakeTransport.cert()

T.case('a TLS key that fails its pin is not retried', function()
    local fake = boot {network('test', {layers = {{type = 'tls', pin = pin_a}}})}
    fake.last():con {{type = 'tls', server_cert = cert_b}}
    T.eq(rec().phase, 'idle', 'dropped')
    T.eq(rec().target, 'idle', 'target dropped to idle')
    T.ok(not rec().reconnect_timer, 'no retry')
    T.eq(T.log_lines('irc')[#T.log_lines 'irc'], 'disconnected: layers[1]: TLS key ' .. pin_b .. ' does not match pin', 'logged')
end)

T.case('a failed pin closes as soon as its layer is established', function()
    local fake = boot {network('test', {layers = {
        {type = 'tls', pin = pin_a},
        {type = 'socks5', host = 'p', port = 1080},
    }})}
    local c = fake.last()
    c:progress('done', 'connected', {layer = 0, type = 'tcp', endpoint = '192.0.2.1:443'})
    T.ok(not c.closed, 'still connecting')
    c:progress('done', 'TLS', {layer = 1, type = 'tls', server_cert = cert_b})
    T.ok(c.closed, 'closed before the next layer')
    T.eq(rec().target, 'idle', 'not retried')
end)

T.case('a pin whose layer was never reported fails at CON', function()
    local fake = boot {network('test', {layers = {{type = 'tls', pin = pin_a}}})}
    local c = fake.last()
    c:con()
    T.ok(c.closed, 'closed')
    T.eq(rec().phase, 'idle', 'not registering')
    T.eq(c:take(), {}, 'nothing sent')

    -- nor does an earlier attempt's key count for a later one
    fake = boot {network('test', {layers = {{type = 'tls', pin = pin_a}}})}
    fake.last():con {{type = 'tls', server_cert = cert_a}}
    T.eq(rec().phase, 'registering', 'matched')
    fake.last():finish 'gone'
    fire_reconnect 'test'
    fake.last():con()
    T.eq(rec().phase, 'idle', 'checked afresh')
end)

T.case('a reload while connecting keeps the pins the attempt began with', function()
    local tls_a = {type = 'tls', pin = pin_a}
    local socks = {type = 'socks5', host = 'p', port = 1080}
    local function change(layers)
        local cfg = T.require('pl.tablex').deepcopy(rec().cfg)
        cfg.layers = layers
        manager().apply_config {networks = {cfg}}
    end

    local fake = boot {network('test', {layers = {tls_a, socks}})}
    change {socks}
    fake.last():progress('done', 'TLS', {layer = 1, type = 'tls', server_cert = cert_b})
    T.ok(fake.last().closed, 'a dropped pin still counts')

    fake = boot {network('test', {layers = {tls_a}})}
    change {{type = 'tls', pin = pin_b}}
    fake.last():con {{type = 'tls', server_cert = cert_a}}
    T.eq(rec().phase, 'registering', 'a new pin waits for the next connection')
end)

T.case('a connection event that raises ends the connection', function()
    for _, ev in ipairs {'PROGRESS', 'CON'} do
        local fake = boot {network('test')}
        local c = fake.last()
        rec().pins = nil -- raises in the pin check
        pcall(function()
            if ev == 'CON' then c:con() else c:progress('done', 'x', {layer = 1, type = 'http'}) end
        end)
        T.ok(c.closed, ev .. ' closed it')
        T.eq(rec().phase, 'idle', ev .. ' not connected')
        T.ok(rec().reconnect_timer, ev .. ' retries')
    end
end)

T.case('nothing can be sent before the connection is established', function()
    local fake = boot {network('test')}
    local send = T.require 'hub.net.send'
    T.ok(not pcall(send.send, 'test', 'PRIVMSG', 'NickServ', 'identify x'), 'refused')
    T.ok(not send.ready 'test', 'not ready')
    T.eq(fake.last():take(), {}, 'nothing sent')
end)

T.case('each pin is checked against its own TLS layer', function()
    local layers = {
        {type = 'tls', pin = pin_a},
        {type = 'socks5', host = 'p', port = 1080},
        {type = 'tls', pin = string.upper(pin_b)},
    }
    local fake = boot {network('test', {layers = layers})}
    fake.last():con {{type = 'tls', server_cert = cert_a}, {type = 'socks5', endpoint = 'p:1080'}, {type = 'tls', server_cert = cert_b}}
    T.eq(rec().phase, 'registering', 'both pins match, in any case')

    fake = boot {network('test', {layers = layers})}
    fake.last():con {{type = 'tls', server_cert = cert_b}, {type = 'socks5', endpoint = 'p:1080'}, {type = 'tls', server_cert = cert_a}}
    T.eq(T.log_lines('irc')[#T.log_lines 'irc'], 'disconnected: layers[1]: TLS key ' .. pin_b .. ' does not match pin',
        'the keys in the wrong order fail')
end)

T.case('a pin names its digest', function()
    local cert, pin = FakeTransport.cert(nil, 'sha512')
    local fake = boot {network('test', {layers = {{type = 'tls', pin = pin:upper()}}})}
    fake.last():con {{type = 'tls', server_cert = cert}}
    T.eq(rec().phase, 'registering', 'a SHA-512 pin matches')

    fake = boot {network('test', {layers = {{type = 'tls', pin = 'SHA512:' .. pin:match ':(.*)'}}})}
    fake.last():con {{type = 'tls', server_cert = cert}}
    T.eq(rec().phase, 'registering', 'the digest name in any case')

    local sha256_cert, sha256_pin = FakeTransport.cert()
    fake = boot {network('test', {layers = {{type = 'tls', pin = 'sha2-256:' .. sha256_pin:match ':(.*)'}}})}
    fake.last():con {{type = 'tls', server_cert = sha256_cert}}
    T.eq(rec().phase, 'registering', 'by another name OpenSSL knows')

    -- an XOF's length is the pin's
    for _, bytes in ipairs {16, 48} do
        local shake_cert, shake_pin = FakeTransport.cert(nil, 'shake256', bytes)
        fake = boot {network('test', {layers = {{type = 'tls', pin = shake_pin}}})}
        fake.last():con {{type = 'tls', server_cert = shake_cert}}
        T.eq(rec().phase, 'registering', 'shake256 in ' .. bytes .. ' bytes')
    end

    fake = boot {network('test', {layers = {{type = 'tls', pin = pin}}})}
    local other = FakeTransport.cert()
    fake.last():con {{type = 'tls', server_cert = other}}
    local line = T.log_lines('irc')[#T.log_lines 'irc']
    T.ok(line:find '^disconnected: layers%[1%]: TLS key sha512:%x+ does not match pin$', line)
    T.eq(#line:match 'sha512:(%x+)', 128, 'the key in the pin digest')
end)

T.case('server.path connects to a local socket', function()
    local fake = boot {network('test', {socket = {type = 'unix', path = '/run/ircd.sock'}})}
    local c = fake.last()
    T.eq(c.socket, {type = 'unix', path = '/run/ircd.sock'}, 'the native call takes just the path')
end)

T.case('liveness: PING once when quiet, close when silent', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    c:take()

    local clock = T.require 'hub.runtime.clock'
    local now = clock.now()
    rec().liveness = now - 31
    HUB.current.routes['net.check_liveness'](now)
    T.ok(c:take()[1]:match '^PING %d+$', 'ping sent')
    HUB.current.routes['net.check_liveness'](now + 1)
    T.eq(c:take(), {}, 'only once')

    rec().liveness = now - 61
    HUB.current.routes['net.check_liveness'](now)
    T.eq(rec().phase, 'idle', 'closed')
    T.ok(c.closed, 'connection closed')
    T.ok(rec().reconnect_timer, 'reconnect scheduled')
end)

T.case('quit sends QUIT and exits when the server closes', function()
    local fake = boot {network('a'), network('b')}
    T.register(fake.conns[1])
    fake.conns[1]:take()

    HUB.current.routes['app.quit']()
    T.eq(fake.conns[1]:take(), {'QUIT quitting'}, 'QUIT sent')
    T.ok(fake.conns[2].closed, 'unregistered connection closed at once')
    T.eq(rec('a').phase, 'closing', 'waiting for the server')
    T.ok(not HUB.shut_down, 'not yet shut down')

    -- a network connected again while quitting doesn't come back when it drops
    T.require 'hub.net.manager'.connect 'b'
    local again = fake.last()
    T.ok(again ~= fake.conns[2], 'connected again')
    again:finish()
    T.eq({rec('b').phase, rec('b').reconnect_timer}, {'idle', nil}, 'no reconnect while quitting')

    fake.conns[1]:finish()
    T.eq(rec('a').phase, 'idle', 'closed')
    T.ok(HUB.shut_down, 'shut down')
    T.eq(rec('a').reconnect_timer, nil, 'no reconnect')
end)

T.case('/disconnect quits and stays down; /connect and /reconnect connect again', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    c:take()
    T.command 'disconnect see you'
    T.eq(c:take(), {'QUIT :see you'}, 'QUIT with the message')
    T.eq({rec().phase, rec().target}, {'closing', 'idle'}, 'closing, to stay down')
    c:finish 'closed'
    T.eq(rec().phase, 'idle', 'down')
    T.eq(rec().reconnect_timer, nil, 'and staying down')

    T.command 'connect'
    T.eq(#fake.conns, 2, 'connecting again')
    c = fake.last()
    T.register(c)
    c:take()
    T.command 'reconnect'
    T.ok(c.closed, 'the connection dropped')
    T.eq(#fake.conns, 3, 'and another made at once')
    T.eq(rec().target, 'connected', 'to stay connected')
end)

T.case('a QUIT the server never answers closes the connection after its grace', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    T.command 'disconnect'
    local r = rec()
    T.ok(r.close_timer, 'waiting for the server')
    T.require 'hub.runtime.timer'.cancel(r.close_timer)
    HUB.current.routes['net.force_close']('test', r.attempt)
    T.ok(c.closed, 'closed')
    T.eq({r.phase, r.closed.kind, r.closed.text}, {'idle', 'local', 'quit timeout'}, 'why')
end)

T.case('/dump writes the console as client and server lines, tags escaped', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    c:recv [[@msgid=x;note=a\sb\:c :srv NOTICE me :hello there]]
    local file = os.tmpname()
    os.remove(file) -- a file that doesn't exist yet is made
    T.cleanup(function() os.remove(file) end)
    T.command('dump ' .. file)
    local lines = {}
    for line in io.lines(file) do table.insert(lines, line) end
    T.eq(lines[1], 'C: CAP LS :302', 'oldest first, our lines as C:')
    local last = lines[#lines]
    T.ok(last:find('^S: @') and last:find('note=a\\sb\\:c', 1, true) and last:find('msgid=x', 1, true)
        and last:find(' :srv NOTICE me :hello there$'), 'server lines as S:, tags as sent: ' .. last)
    T.ok(table.concat(lines, '\n'):find('S: :srv 001 me :Welcome', 1, true), 'numerics as three digits')
end)

T.case('shutdown with a live connection does not reconnect', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    local task = T.require 'hub.runtime.task'
    local child = task.spawn('child', {}, function(t) t:execute('sleep', {'60'}, '') end)
    task.spawn('dns', {}, function(t) t:dnslookup 'localhost' end)
    HUB.current.routes['app.shutdown']()
    T.eq(next(HUB.tasks), nil, 'tasks canceled')
    T.eq(child.process, nil, 'child killed') -- else the script outlives ctest's timeout
    T.ok(c.closed, 'connection closed')
    T.eq(rec().phase, 'idle', 'idle')
    T.eq(rec().target, 'idle', 'target idle')
    c:finish 'end of stream' -- the close arrives afterwards
    T.eq(#fake.conns, 1, 'no new attempt')
    T.eq(rec().reconnect_timer, nil, 'no reconnect scheduled')
    T.eq(next(HUB.resources.items), nil, 'no resources left')
end)

T.case('the websocket reaches the transport after the layers', function()
    local fake = boot {network('test', {
        layers = {{type = 'tls'}, {type = 'socks5', host = 'p', port = 1080}},
        websocket = {path = '/irc', origin = 'https://irc.example', subprotocols = {}},
    })}
    T.eq(#fake.last().layers, 3, 'one more layer')
    T.eq(fake.last().layers[3], {type = 'websocket', path = '/irc', origin = 'https://irc.example', subprotocols = {}},
        'fields passed, last')
end)

T.case('proxy layers reach the transport with where to resolve', function()
    local fake = boot {network('test', {layers = {
        {type = 'socks4', host = 'a', port = 1, resolve = 'client'},
        {type = 'socks5', host = 'b', port = 2},
        {type = 'http', host = 'c', port = 3, resolve = 'proxy'},
    }})}
    T.eq(fake.last().layers, {
        {type = 'socks4', host = 'a', port = 1, resolve = 'client'},
        {type = 'socks5', host = 'b', port = 2, resolve = 'proxy'},
        {type = 'http', host = 'c', port = 3, resolve = 'proxy'},
    }, 'socks4 without credentials, and resolve as given or by default')
end)

T.case('a socks4 layer is described in the transport', function()
    local fake = boot {network('test', {layers = {{type = 'socks4', host = 'p', port = 1080}}})}
    local c = fake.last()
    c:progress('done', 'TCP', {layer = 0, type = 'tcp', endpoint = '192.0.2.7:1080'})
    c:progress('done', 'SOCKS4', {layer = 1, type = 'socks4', endpoint = '192.0.2.1:4321'})
    c:con()
    T.eq(rec().transport, 'tcp=192.0.2.7:1080 socks4=192.0.2.1:4321', 'described')
end)

T.case('an SCTP socket is passed on as configured, and described in the transport', function()
    -- loads only where SCTP is built; this is about the hub, so say it is
    local built = snowcone.sctp
    snowcone.sctp = true
    local ok, err = pcall(function()
        local fake = boot {network('test', {socket = {
            type = 'sctp', host = 'irc.test', port = 6697, local_address = '192.0.2.9'}})}
        local c = fake.last()
        T.eq(c.socket, {type = 'sctp', host = 'irc.test', port = 6697, local_address = '192.0.2.9'},
            'the socket as configured')
        c:progress('done', 'SCTP connected to 192.0.2.1:6697', {layer = 0, type = 'sctp', endpoint = '192.0.2.1:6697'})
        c:con()
        T.eq(rec().transport, 'sctp=192.0.2.1:6697', 'described')
    end)
    snowcone.sctp = built
    if not ok then error(err, 0) end
end)

T.case('a target resolved here follows its proxy in the transport', function()
    local fake = boot {network('test', {layers = {{type = 'socks5', host = 'irc', port = 6697, resolve = 'client'},
        {type = 'http', host = 'irc2', port = 6697, resolve = 'client'}}})}
    local c = fake.last()
    c:progress('done', 'TCP', {layer = 0, type = 'tcp', endpoint = '192.0.2.9:1080'})
    c:progress('done', 'SOCKS5', {layer = 1, type = 'socks5', endpoint = '0.0.0.0:0', target = '192.0.2.7:6697'})
    c:progress('done', 'HTTP', {layer = 2, type = 'http', target = '[2001:db8::7]:6697'})
    c:con()
    T.eq(rec().transport,
        'tcp=192.0.2.9:1080 socks5=0.0.0.0:0 target=192.0.2.7:6697 http target=[2001:db8::7]:6697', 'described')
end)

T.case('lines from one read draw once', function()
    local fake = boot({network('test')}, {
        modules = {'hub.test.screen'},
        overrides = {['hub.test.screen'] =
            "return {routes = {['ui.draw'] = function() HUB.test_draws = (HUB.test_draws or 0) + 1 end}}"},
    })
    local c = fake.last()
    T.register(c)
    HUB.test_draws = 0
    -- nothing drawn lately or held
    HUB.drawn_at, HUB.draw_timer = nil, nil
    c:recv(':x!u@h PRIVMSG me :one', false)
    c:recv(':x!u@h PRIVMSG me :two', false)
    T.eq(HUB.test_draws, 0, 'no draw mid-read')
    c:recv(':x!u@h PRIVMSG me :three', true)
    T.eq(HUB.test_draws, 1, 'one draw at the end of the read')
end)

T.case('reads draw once per interval, other changes at once', function()
    local fake = boot({network('test')}, {
        modules = {'hub.test.screen'},
        overrides = {['hub.test.screen'] =
            "return {routes = {['ui.draw'] = function() HUB.test_draws = (HUB.test_draws or 0) + 1 end, ['test.nothing'] = function() end}}"},
    })
    local c = fake.last()
    T.register(c)
    local pace = T.require 'hub.runtime.pace'
    local dispatch = T.require 'hub.runtime.dispatch'
    -- nothing drawn lately or held, and a hold lasts an interval
    local function start(interval)
        T.require 'hub.runtime.timer'.cancel(HUB.draw_timer)
        pace.interval = interval
        HUB.drawn_at, HUB.draw_timer = nil, nil
        HUB.test_draws = 0
    end

    start(60)
    for _ = 1, 5 do c:recv ':x!u@h PRIVMSG me :hi' end
    T.eq(HUB.test_draws, 1, 'the first read draws, the rest are held')
    -- another callback draws them, whatever it does
    dispatch.trampoline 'test.nothing' ()
    T.eq(HUB.test_draws, 2, 'drawn by another callback')

    start(60)
    c:recv ':x!u@h PRIVMSG me :hi'
    pace.interval = 0.5
    c:recv ':x!u@h PRIVMSG me :hi'
    T.wait_until(function() return HUB.test_draws == 2 end, 'the timer draws')
    T.eq(HUB.dirty, false, 'nothing left to draw')
end)

T.case('reload applies configuration changes per network', function()
    local fake = boot {network('a'), network('b')}
    local ca, cb = fake.conns[1], fake.conns[2]
    T.register(ca)
    T.register(cb)
    cb:take()
    local before = #fake.conns

    local changed = network('a', {
        socket = {type = 'tcp', host = 'a.test', port = 7000},
        reconnect = {min_delay = 2, max_delay = 3},
        features = {snotice = false, oper = false, admin = false, topology = false},
    })
    T.ok(T.reload {config = {networks = {changed, network('c')}}}, 'reload')
    -- subscriptions belong to a generation, so after the reload
    local removed = record 'net.removed'

    -- a: connection settings wait, the rest applies now
    T.eq(rec('a').phase, 'connected', 'a stays connected')
    T.ok(not ca.closed, 'a connection kept')
    T.eq(rec('a').restart_pending, true, 'restart pending')
    T.eq(rec('a').cfg.features, {chat = true}, 'features applied')
    T.eq(rec('a').backoff, 2, 'backoff clamped to the new range')

    -- b: removed, with QUIT, and dropped once closed
    T.eq(cb:take(), {'QUIT quitting'}, 'b sent QUIT')
    T.eq(rec('b').phase, 'closing', 'b quitting')
    cb:finish()
    T.eq(rec('b'), nil, 'b record dropped')
    T.eq(removed, {{net = 'b'}}, 'net.removed')

    -- c: new and autoconnected
    T.eq(#fake.conns, before + 1, 'one new connection')
    T.eq(fake.last().socket.host, 'c.test', 'c connecting')

    -- /reconnect applies the new server settings
    manager().reconnect 'a'
    T.eq(fake.last().socket.port, 7000, 'new port used')
    T.eq(rec('a').restart_pending, false, 'nothing pending')
end)

T.case('a connection setting changed back leaves nothing pending', function()
    local fake = boot {network('a')}
    T.register(fake.last())
    local other = {socket = {type = 'tcp', host = 'other.test', port = 7000}}
    T.ok(T.reload {config = {networks = {network('a', other)}}}, 'changed')
    T.eq(rec('a').restart_pending, true, 'pending')
    T.ok(T.reload {config = {networks = {network('a', other)}}}, 'reloaded as it is')
    T.eq(rec('a').restart_pending, true, 'still pending')
    T.ok(T.reload {config = {networks = {network('a')}}}, 'changed back')
    T.eq(rec('a').restart_pending, false, 'nothing pending')

    T.ok(T.reload {config = {networks = {network('a', other)}}}, 'changed again')
    manager().disconnect 'a'
    fake.last():finish()
    T.eq({rec('a').phase, rec('a').restart_pending}, {'idle', false}, 'none without a connection')
end)

T.case('an attempt registers with the configuration it started with', function()
    local function net(nick, host)
        return network('a', {
            socket = {type = 'tcp', host = host, port = 6667},
            identity = {nick = nick},
            registration = {password = {command = 'echo', arguments = {'pw-' .. nick}}},
        })
    end
    local fake = boot {net('one', 'old.test')}
    T.wait_until(function() return fake.last() end, 'connecting')
    local c = fake.last()
    T.ok(T.reload {config = {networks = {net('two', 'new.test')}}}, 'reload while connecting')
    T.eq(rec('a').restart_pending, true, 'the change waits')

    c:con()
    T.eq(c:take(), {'CAP LS 302', 'PASS pw-one', 'NICK one', 'USER one 0 * one'},
        'at once, with the secrets prepared, and none meant for the new server')
    c:recv ':srv CAP * LS :'
    c:recv ':srv 001 one :Welcome'
    c:recv ':srv 376 one :End of MOTD'
    for _, line in ipairs(c:take()) do
        T.ok(not line:find 'two', 'the new nick is not sought here: ' .. line)
    end

    manager().reconnect 'a'
    T.wait_until(function() return fake.last() ~= c end, 'connecting again')
    T.eq(fake.last().socket.host, 'new.test', 'to the new server')
    fake.last():con()
    T.eq(fake.last():take()[2], 'PASS pw-two', 'with its password')
end)

T.case('settings corrected during an attempt are tried when the old ones fail', function()
    local function net(nick, extra)
        local n = network('a', {identity = {nick = nick}})
        for k, v in pairs(extra or {}) do n[k] = v end
        return n
    end
    local function refuse(c)
        c:con()
        c:recv ':srv CAP * LS :'
        c:recv ':srv 432 * 9bad :Erroneous Nickname'
    end
    local fake = boot {net '9bad'}
    local c = fake.last()
    T.ok(T.reload {config = {networks = {net 'good'}}}, 'corrected while connecting')
    refuse(c)
    T.eq({rec('a').phase, rec('a').target}, {'idle', 'connected'}, 'still wanted')
    T.ok(rec('a').reconnect_timer, 'reconnecting')
    HUB.current.routes['net.reconnect']('a', rec('a').attempt)
    T.ok(fake.last() ~= c, 'a new attempt')
    fake.last():con()
    T.eq(fake.last():take()[2], 'NICK good', 'with the corrected nick')

    -- a change that isn't of the connection corrects nothing
    fake = boot {net '9bad'}
    c = fake.last()
    T.ok(T.reload {config = {networks = {net('9bad', {quit_message = 'bye'})}}}, 'reload')
    refuse(c)
    T.eq({rec('a').phase, rec('a').target, rec('a').reconnect_timer}, {'idle', 'idle'}, 'stays down')

    -- nor does a correction bring back a network we disconnected
    boot {net '9bad'}
    T.ok(T.reload {config = {networks = {net 'good'}}}, 'corrected')
    manager().disconnect 'a'
    T.eq({rec('a').phase, rec('a').target, rec('a').reconnect_timer}, {'idle', 'idle'}, 'as asked')
end)

T.case('automatic OPER sends no credentials meant for a server still to come', function()
    local function net(host, password)
        return network('a', {
            socket = {type = 'tcp', host = host, port = 6667},
            oper = password and {
                automatic = {'password'},
                credentials = {{mechanism = 'password', username = 'op', password = password}},
            },
        })
    end
    local function opers_with(before, after)
        local fake = boot {before}
        local c = fake.last()
        T.ok(T.reload {config = {networks = {after}}}, 'reload while connecting')
        c:con()
        c:recv ':srv CAP * LS :'
        c:recv ':srv 001 me :Welcome'
        c:recv ':srv 376 me :End of MOTD'
        for _, line in ipairs(c:take()) do
            if line:find '^OPER' then return line end
        end
    end
    T.eq(opers_with(net('old.test', 'old'), net('new.test', 'new')), 'OPER op old', "the attempt's own")
    T.eq(opers_with(net 'old.test', net('new.test', 'new')), nil, 'none, when it had none')
    T.eq(opers_with(net('old.test', 'old'), net('old.test', 'new')), 'OPER op new', 'the new ones for the same server')
end)

T.case('an idle network is removed at once', function()
    local fake = boot {network('a'), network('b', {autoconnect = false})}
    T.eq(#fake.conns, 1, 'b not autoconnected')
    T.eq(rec('b').target, 'idle', 'b idle')
    T.ok(T.reload {config = {networks = {network('a')}}}, 'reload')
    T.eq(rec('b'), nil, 'gone')
    T.eq(rec('a').phase, 'connecting', 'a untouched')
end)

T.case('lag is measured with a PING of our own', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    c:take()
    local now = T.require 'hub.runtime.clock'.now()
    HUB.current.routes['net.check_liveness'](now)
    local token = T.ok(c:take()[1]:match '^PING (%d+)$', 'lag ping')
    HUB.current.routes['net.check_liveness'](now + 1)
    T.eq(c:take(), {}, 'one at a time')
    c:recv(':srv PONG srv ' .. token)
    T.ok(rec().lag and rec().lag >= 0, 'lag recorded')
    T.eq(rec().lag_token, nil, 'answered')
    HUB.current.routes['net.check_liveness'](now + 30)
    T.eq(c:take(), {}, 'not again until lag_every')
    rec().liveness = now + 60 -- traffic kept flowing
    HUB.current.routes['net.check_liveness'](now + 61)
    T.ok(c:take()[1]:match '^PING %d+$', 'measured again')
end)

T.case('reload keeps connections and console, and new code handles messages', function()
    local marker = function(version)
        return {
            modules = {'hub.test.marker'},
            overrides = {['hub.test.marker'] = string.format([[
return {subscribe = function(sub)
    sub.on('irc.message', function(ev) table.insert(HUB.test_seen, {%q, ev.msg[2]}) end)
end}]], version)},
        }
    end
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {network('test')}},
        modules = marker('v1').modules, overrides = marker('v1').overrides}
    HUB.test_seen = {}
    local c = fake.last()
    T.register(c)
    HUB.test_seen = {}
    c:recv ':x!u@h PRIVMSG me :before'

    T.ok(T.reload(marker 'v2'), 'reload')
    T.eq(#fake.conns, 1, 'no new connection')
    T.ok(not c.closed, 'connection kept')
    c:recv ':x!u@h PRIVMSG me :after'

    T.eq(HUB.test_seen, {{'v1', 'before'}, {'v2', 'after'}}, 'handled by each generation')
    local texts = {}
    for msg in T.require 'hub.lib.OrderedMap'.reveach(rec().console) do
        if msg.command == 'PRIVMSG' then table.insert(texts, msg[2]) end
    end
    T.eq(texts, {'before', 'after'}, 'console has both')
end)

T.case('/connect while a QUIT waits connects again once the server closes', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    T.command 'disconnect'
    T.command 'connect'
    T.eq({rec().phase, rec().target}, {'closing', 'connected'}, 'on its way down, wanted again')
    c:finish 'closed'
    T.eq(rec().phase, 'idle', 'down')
    fire_reconnect 'test'
    T.eq(#fake.conns, 2, 'and back')
end)

T.case('a network removed and added back while it closes connects again', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    local cfg = {networks = {rec().cfg}}
    manager().apply_config {networks = {}}
    T.eq({rec().phase, rec().target}, {'closing', 'removed'}, 'going')
    manager().apply_config(cfg)
    c:finish 'closed'
    T.ok(rec(), 'kept')
    fire_reconnect 'test'
    T.eq(#fake.conns, 2, 'and back')
end)

T.case('stating a default leaves nothing pending', function()
    local fake = boot {network('a')}
    T.register(fake.last())
    local stated = network('a')
    stated.identity.bot = false
    T.ok(T.reload {config = {networks = {stated}}}, 'reloaded')
    T.eq(rec('a').restart_pending, false, 'nothing changed')
end)

T.run()
