-- Sending IRC lines (net/send.lua): what a line may hold, /raw, tags,
-- and the queue a rate limit holds lines in.
--
-- Run with:  snowcone tests/hub/test-send.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local N = dofile(here .. '/netlib.lua')(T)
local network, boot, rec, manager, record = N.network, N.boot, N.rec, N.manager, N.record

-- A registered network; returns its connection and net/send.lua
local function registered(extra, isupport)
    local fake = T.boot_networks {T.network('test', extra)}
    local c = fake.last()
    T.register(c, {isupport = isupport})
    return c, T.require 'hub.net.send'
end

-- The newest line in the network's console log
local function newest_console()
    for msg in T.require 'hub.lib.OrderedMap'.each(rec().console) do -- luacheck: ignore 512
        return msg
    end
end

T.case('no argument may hold CR, LF or NUL, which would end the line', function()
    local c, send = registered()
    for _, bad in ipairs {'a\rb', 'a\nb', 'a\0b'} do
        T.raises('prohibited character in command argument', send.send, 'test', 'PRIVMSG', '#c', bad)
        T.raises('prohibited character in command argument', send.send, 'test', 'PRIVMSG', bad, 'text')
    end
    T.raises('bad command', send.send, 'test', 'PRIVMSG\r\nQUIT', 'x')
    T.eq(c:take(), {}, 'nothing sent')
end)

T.case('only the last argument may be empty, start with a colon or hold a space', function()
    local c, send = registered()
    send.send('test', 'PRIVMSG', '#c', '')
    send.send('test', 'PRIVMSG', '#c', ':-)')
    send.send('test', 'PRIVMSG', '#c', 'two words')
    send.send('test', 'MODE', '#c', '+o', 'nick')
    T.eq(c:take(), {'PRIVMSG #c :', 'PRIVMSG #c ::-)', 'PRIVMSG #c :two words', 'MODE #c +o nick'},
        'the last one takes a colon when it needs one')
    for _, bad in ipairs {'', ':x', 'a b'} do
        T.raises("an argument before the last can't", send.send, 'test', 'PRIVMSG', bad, 'text')
    end
    T.eq(c:take(), {}, 'nothing sent')
end)

T.case('a line must fit the server\'s LINELEN, and every argument be given', function()
    local c, send = registered(nil, 'CHANTYPES=# LINELEN=40')
    send.send('test', 'PRIVMSG', '#c', string.rep('x', 27)) -- 40 bytes with CRLF
    T.eq(#c:take(), 1, 'a line that just fits')
    T.raises('message too long: 41', send.send, 'test', 'PRIVMSG', '#c', string.rep('x', 28))
    T.raises('missing argument 2 to PRIVMSG', send.send, 'test', 'PRIVMSG', '#c', nil, 'x')
    T.eq(c:take(), {}, 'nothing sent')
end)

T.case('typed text too long, or a network not connected, is a failure; a bad line from code is an error', function()
    local c, send = registered({features = {chat = true}}, 'CHANTYPES=# LINELEN=40')
    local fail = T.require 'hub.lib.fail'
    local log = T.require 'hub.runtime.log'
    local function failure(f, ...) return fail.message(select(2, pcall(f, ...))) end

    T.eq(send.too_long('test', nil, 'PRIVMSG', '#c', string.rep('x', 27)), nil, 'fits')
    T.eq(send.too_long('test', nil, 'PRIVMSG', '#c', string.rep('x', 28)), 'message too long: 41', 'too long')
    T.eq(failure(send.send_typed, 'test', nil, 'PRIVMSG', '#c', string.rep('x', 28)), 'message too long: 41',
        'typed: a failure')
    T.command('msg #c ' .. string.rep('x', 28))
    local errors = T.log_lines 'error'
    T.eq(errors[#errors], '/msg: message too long: 41', '/msg says so')
    -- a bad line is the caller's, typed text or not
    T.raises('bad command', send.too_long, 'test', nil, 'PRIV MSG', 'x')
    T.eq(failure(send.send_typed, 'test', nil, 'PRIV MSG', 'x'), nil, 'an error, not a failure')
    T.raises('no such network: nope', send.send, 'nope', 'PING', 'x')
    -- with its position, whoever calls: under fail.call too, an error
    local fault = select(2, pcall(T.require 'hub.lib.fail'.call, send.check, 'nope', {}, 'PING', 'x'))
    T.eq(failure(function() error(fault, 0) end), nil, 'not a failure under fail.call')
    T.ok(tostring(fault):find('send%.lua:%d+: no such network: nope'), tostring(fault))
    fault = select(2, pcall(send.send_tagged, 'nope', {}, 'PING', 'x'))
    T.ok(tostring(fault):find('send%.lua:%d+: no such network: nope'), 'positioned from pcall too')
    T.eq(c:take(), {}, 'nothing sent')

    c:finish 'reset'
    T.eq(failure(send.send, 'test', 'PING', 'x'), 'test is not connected', 'offline: a failure, from any caller')
    T.eq(send.too_long('test', nil, 'PRIVMSG', '#c', string.rep('x', 28)), nil, 'nothing to measure against')
    T.command 'msg #c hi'
    errors = T.log_lines 'error'
    T.eq(errors[#errors], '/msg: test is not connected', '/msg says so')
    T.eq(log.errors().total, 0, 'none counted as an error')
end)

T.case('a secret argument is masked where the line is recorded; a plain one is not', function()
    local c, send = registered()
    send.send('test', 'PASS', {content = 'hunter2', secret = true})
    T.eq(c:take(), {'PASS hunter2'}, 'sent as given')
    T.eq(newest_console()[1], '\x0304*', 'masked in the console')
    send.send('test', 'PRIVMSG', '#c', {content = 'shown'})
    c:take()
    T.eq(newest_console()[2], 'shown', 'a table without secret is shown')
end)

T.case('/raw sends a line as typed, recorded as typed', function()
    local c = registered()
    T.command 'raw PRIVMSG #c :hello there'
    T.eq(c:take(), {'PRIVMSG #c :hello there'}, 'sent')
    local msg = newest_console()
    T.eq({msg.command, msg[1]}, {'RAW', 'PRIVMSG #c :hello there'}, 'recorded')
end)

T.case('/raw refuses CR, LF and NUL, and a line longer than the server takes', function()
    local c, send = registered(nil, 'CHANTYPES=# LINELEN=20')
    for _, bad in ipairs {'PING a\rQUIT', 'PING a\nQUIT', 'PING a\0'} do
        T.raises('prohibited character in raw line', send.raw, 'test', bad)
    end
    send.raw('test', '@tag=' .. string.rep('t', 50) .. ' PING :123456789012') -- 20 with CRLF
    T.eq(#c:take(), 1, 'a line that just fits; tags do not count')
    T.raises('line too long: 21', send.raw, 'test', 'PING :1234567890123')
    T.eq(c:take(), {}, 'nothing sent')
end)

T.case('/raw lines say what we want, as typed commands do', function()
    local c = registered()
    T.command 'raw JOIN #k :sekrit'
    c:recv ':me!u@h JOIN #k'
    T.eq(rec().intent.channels, {{name = '#k', key = 'sekrit'}}, 'the key it joined with')
    T.command 'raw AWAY :out to lunch'
    T.eq(rec().intent.away, 'out to lunch', 'away')
    T.command 'raw NICK other'
    c:take()
    c:recv ':me!u@h NICK other'
    T.eq(rec().irc.recover_nick, nil, 'a NICK we sent is ours, not one to undo')
end)

-- Run a network's pending send-queue drain now instead of waiting for its
-- timer
local function fire_drain(id)
    local r = rec(id)
    T.ok(r.sendq and r.sendq.timer, 'drain scheduled')
    T.require 'hub.runtime.timer'.cancel(r.sendq.timer)
    HUB.current.routes['net.send_drain'](r.id, r.attempt)
end

-- A registered network whose lines the rate limit paces from now on, with
-- the clock stopped
local function limited(limit)
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    c:take()
    local advance = T.stop_clock()
    advance(100) -- a full burst
    rec().cfg.rate_limit = limit
    return c, advance, T.require 'hub.net.send'
end

T.case('a line typed as is may not be longer than the server takes', function()
    local fake = boot {network('test')}
    T.register(fake.last())
    local send = T.require 'hub.net.send'
    T.raises('line too long: 513', send.raw, 'test', 'PRIVMSG #c :' .. ('x'):rep(499))
    send.raw('test', '@label=x PRIVMSG #c :' .. ('x'):rep(498))
end)

T.case('a bare PING gets a PONG, and a command must be a word', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    c:take()
    c:recv ':srv PING'
    T.eq(c:take(), {'PONG :'}, 'answered')
    local send = T.require 'hub.net.send'
    T.ok(not pcall(send.send, 'test', 'PRIVMSG x\r\nQUIT', 'y'), 'a command with a line break refused')
    T.ok(not pcall(send.send, 'test', 'PRIVMSG', nil, 'x'), 'a missing argument refused')
    T.eq(c:take(), {}, 'nothing sent')
end)

T.case('a recorded message has its line again', function()
    boot {network('test')}
    local send = T.require 'hub.net.send'
    -- a parse is a message as the connection records it, less what it adds
    local msg = assert(snowcone.parse_irc '@time=t;+typing :n!u@h PRIVMSG #c :hi there')
    ---@cast msg hub.Message
    T.eq(send.wire(msg), '@+typing;time=t :n!u@h PRIVMSG #c :hi there', 'tags, source, the last argument after a colon')
    local numeric = assert(snowcone.parse_irc ':srv 001 me :Welcome')
    ---@cast numeric hub.Message
    T.eq(send.wire(numeric), ':srv 001 me :Welcome', 'a numeric as three digits')
    local _, ours = send.build('PASS', {content = 'hunter2', secret = true})
    T.eq(send.wire(ours), 'PASS :\x0304*', 'ours without a source, a secret as masked')
end)

T.case('tags are escaped and not counted in the line length', function()
    local fake = boot {network('test')}
    local send = T.require 'hub.net.send'
    T.eq(send.tag_prefix {}, '', 'no tags')
    T.eq(send.tag_prefix {b = 'x y;z\\', a = ''}, '@a;b=x\\sy\\:z\\\\ ', 'escaped, in order')
    T.eq(send.tag_prefix {a = true}, '@a ', 'a tag the parser gives without a value')
    T.eq({pcall(send.tag_prefix, {a_b = '1'})}, {false, 'bad tag key: "a_b"'}, 'a key not to send')
    local odd = assert(snowcone.parse_irc '@a_b=1 PING :x')
    ---@cast odd hub.Message
    T.eq(send.wire(odd), '@a_b=1 PING :x', 'which a server may have')

    local c = fake.last()
    T.register(c, {caps = 'batch labeled-response'})
    local long = string.rep('x', 512 - #'PRIVMSG #c \r\n')
    local task = T.require 'hub.runtime.task'
    task.spawn('long', {net = 'test'}, function(t)
        t:request({}, 1000, 'PRIVMSG', '#c', long)
    end)
    T.eq(c:take(), {'@label=sc1 PRIVMSG #c ' .. long}, 'a full line still goes')
    c:recv '@label=sc1 :srv ACK'
    T.eq(next(HUB.tasks), nil, 'answered')
end)

T.case('a rate limit sends a burst, then a line per interval', function()
    local c, advance, send = limited {burst = 3, interval = 2}
    local sent = record 'irc.sent'
    for i = 1, 5 do send.send('test', 'PRIVMSG', '#c', 'm' .. i) end
    T.eq(c:take(), {'PRIVMSG #c m1', 'PRIVMSG #c m2', 'PRIVMSG #c m3'}, 'the burst')
    T.eq(#sent, 5, 'every line reported at once')
    T.eq(sent[1].msg.delivery, nil, 'a line written at once has no delivery')
    T.eq(sent[4].msg.delivery, {state = 'queued'}, 'queued')
    T.ok(not send.ready('test'), 'not ready while lines wait')

    advance(1.5)
    fire_drain()
    T.eq(c:take(), {}, 'too early')
    advance(0.5)
    fire_drain()
    T.eq(c:take(), {'PRIVMSG #c m4'}, 'one interval later')
    T.eq(sent[4].msg.delivery, {state = 'sent', delay = 2}, 'sent after its wait')
    advance(2)
    fire_drain()
    T.eq(c:take(), {'PRIVMSG #c m5'}, 'and the next')
    T.eq({#rec().sendq.lines, rec().sendq.timer}, {0, nil}, 'nothing pending')

    rec().cfg.rate_limit = nil
    for i = 6, 9 do send.send('test', 'PRIVMSG', '#c', 'm' .. i) end
    T.eq(#c:take(), 4, 'no limit, no waiting')
end)

T.case('PONG goes ahead of queued lines and QUIT drops them', function()
    local c, advance, send = limited {burst = 1, interval = 10}
    local sent = record 'irc.sent'
    for i = 1, 3 do send.send('test', 'PRIVMSG', '#c', 'm' .. i) end
    T.eq(c:take(), {'PRIVMSG #c m1'}, 'the burst')
    c:recv 'PING :tok'
    advance(10)
    fire_drain()
    T.eq(c:take(), {'PONG tok'}, 'PONG first')
    advance(10)
    fire_drain()
    T.eq(c:take(), {'PRIVMSG #c m2'}, 'then the queue in order')

    manager().disconnect('test')
    T.eq(c:take(), {'QUIT quitting'}, 'QUIT at once')
    T.eq(sent[3].msg.delivery.state, 'dropped', 'the line still queued is dropped')
    T.eq(rec().sendq, nil, 'queue gone')
end)

T.case('an ended connection marks its queued lines dropped', function()
    local c, _, send = limited {burst = 1, interval = 10}
    local sent = record 'irc.sent'
    for i = 1, 3 do send.send('test', 'PRIVMSG', '#c', 'm' .. i) end
    c:take()
    local drain = rec().sendq.timer
    c:finish 'reset'
    T.eq({sent[2].msg.delivery.state, sent[3].msg.delivery.state}, {'dropped', 'dropped'}, 'dropped')
    T.eq(rec().sendq, nil, 'queue gone')
    T.eq(T.require 'hub.runtime.resources'.get(drain), nil, 'drain timer canceled')
    local lines = T.log_lines 'irc'
    T.ok(lines[#lines - 2]:find('dropped 2 queued lines', 1, true), 'logged: ' .. lines[#lines - 2])
end)

T.case('the lag PING waits for the send queue to empty', function()
    local c, advance, send = limited {burst = 1, interval = 10}
    send.send('test', 'PRIVMSG', '#c', 'm1')
    send.send('test', 'PRIVMSG', '#c', 'm2')
    c:take()
    local now = T.require 'hub.runtime.clock'.now()
    rec().liveness = now -- not silent, just unmeasured
    manager().check_liveness(now)
    T.eq({#rec().sendq.lines, rec().lag_token}, {1, nil}, 'no PING behind the queue')
    advance(20)
    fire_drain()
    T.eq(c:take(), {'PRIVMSG #c m2'}, 'drained')
    rec().liveness = now + 20
    manager().check_liveness(now + 20)
    T.eq(c:take(), {}, 'nor while the burst is used up')
    advance(10)
    rec().liveness = now + 30
    manager().check_liveness(now + 30)
    local lines = c:take()
    T.eq(#lines, 1, 'one line')
    T.ok(lines[1]:find '^PING ', 'then the PING: ' .. lines[1])
end)

T.case('the drain timer writes queued lines', function()
    local fake = boot {network('test', {rate_limit = {burst = 1, interval = 0.02}})}
    local c = fake.last()
    T.register(c)
    local function drained()
        return not (rec().sendq and #rec().sendq.lines > 0)
    end
    T.wait_until(drained, 'registration drained')
    c:take()
    local send = T.require 'hub.net.send'
    for i = 1, 3 do send.send('test', 'PRIVMSG', '#c', 'm' .. i) end
    T.ok(not drained(), 'held back by the rate limit')
    T.wait_until(drained, 'the queue drained')
    T.eq(c:take(), {'PRIVMSG #c m1', 'PRIVMSG #c m2', 'PRIVMSG #c m3'}, 'all sent, in order')
end)

T.case('a command typed in lower case is known for what it is', function()
    local c = registered()
    T.command 'quote nick zed'
    T.eq(c:take(), {'NICK zed'}, 'sent')
    c:recv ':me!u@h NICK zed'
    T.eq(rec().irc.recover_nick, nil, 'a nick we asked for, not one to undo')
    T.command 'quote join #k sekrit'
    c:recv ':zed!u@h JOIN #k'
    T.eq(rec().intent.channels, {{name = '#k', key = 'sekrit'}}, 'the key it joined with')
    T.command 'quote away lunch'
    T.eq(rec().intent.away, 'lunch', 'away')
end)

T.case('NICK without a nick is sent and recorded', function()
    local c, send = registered()
    send.send('test', 'NICK')
    T.eq(c:take(), {'NICK'}, 'sent')
    T.eq(newest_console().command, 'NICK', 'recorded')
end)

T.run()
