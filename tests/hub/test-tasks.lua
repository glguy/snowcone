-- Tasks on a network (runtime/task.lua): waits, timeouts, cancellation,
-- and requests with and without labeled-response.
--
-- Run with:  snowcone tests/hub/test-tasks.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local N = dofile(here .. '/netlib.lua')(T)
local network, boot, rec, record = N.network, N.boot, N.rec, N.record
local requester = N.requester

T.case('task timeouts, cancellation and DNS', function()
    local fake = boot {network('test')}
    T.register(fake.last())
    local task = T.require 'hub.runtime.task'
    local results = {}

    task.spawn('waiter', {net = 'test'}, function(t)
        results.wait = t:wait_irc({'NEVER'}, 20) or 'timed out'
    end)
    local sleeper = task.spawn('sleeper', {}, function(t)
        t:sleep(20)
        results.slept = true
    end)
    task.cancel(sleeper.id)
    -- canceling the task cancels its lookup
    local dns = task.spawn('dns', {}, function(t)
        results.dns = {t:dnslookup 'localhost'}
    end)
    T.eq(type(dns.lookup), 'userdata', 'lookup handle kept')
    task.cancel(dns.id)
    T.eq(dns.lookup, nil, 'lookup canceled')
    task.spawn('dns2', {}, function(t)
        local err, addr = t:dnslookup 'localhost'
        results.dns2 = err == nil and addr ~= nil
    end)

    T.wait_until(function() return results.wait and results.dns2 ~= nil end, 'the timeout and the lookup')
    T.eq(results, {wait = 'timed out', dns2 = true},
        'timeout resumed with nil; canceled tasks never resumed')
    T.eq(next(HUB.tasks), nil, 'no tasks left')
end)

T.case('a timer whose delay is no integer raises and is not held', function()
    T.boot {strict = false}
    local timer = T.require 'hub.runtime.timer'
    local task = T.require 'hub.runtime.task'
    T.raises('no integer representation', timer.start, 'test', 0.5, 'runtime.none')
    T.eq(next(HUB.resources.items), nil, 'not held')
    task.spawn('sleeper', {}, function(t) t:sleep(0.5) end)
    T.eq(next(HUB.tasks), nil, 'the task ended')
    T.eq(next(HUB.resources.items), nil, 'and left no timer')
end)

T.case('a handle that fails to close is logged, and the rest still close', function()
    T.boot {}
    local resources = T.require 'hub.runtime.resources'
    local closed = 0
    local good = {close = function() closed = closed + 1 end}
    resources.add('thing', 'test', good, 'close')
    resources.add('thing', 'test', {close = function() error 'stuck' end}, 'close')
    resources.add('thing', 'test', {}, 'close')
    resources.add('thing', 'test', good, 'close')
    resources.close_owner 'test'
    T.eq(closed, 2, 'the others closed')
    T.eq(next(HUB.resources.items), nil, 'none held')
    local errors = T.log_lines 'error'
    T.eq(#errors, 2, 'both logged')
    T.ok(table.concat(errors, '\n'):find('closing thing %(test%): .-stuck'), errors[1])
    T.eq(T.require 'hub.runtime.log'.errors().by_origin['closing thing (test)'], 2, 'and counted')
end)

T.case('an error logged once the client is shutting down goes to stderr too', function()
    T.boot {}
    local log = T.require 'hub.runtime.log'
    local written = {}
    local real = io.stderr
    T.cleanup(function() rawset(io, 'stderr', real) end)
    rawset(io, 'stderr', {write = function(_, ...) table.insert(written, table.concat {...}) end})
    log.add('error', 'before')
    T.eq(written, {}, 'not while the log can be seen')
    HUB.current.routes['app.shutdown']()
    log.add('app', 'not an error')
    log.error('late', 'boom\nstack traceback:\n\tx')
    T.eq(written, {'snowcone: late: boom\n'}, 'the error, on one line')
end)

T.case('task.pcall catches errors, and lets a cancel through', function()
    T.boot {}
    local task = T.require 'hub.runtime.task'
    local caught, after
    task.spawn('catcher', {}, function(t)
        caught = {task.pcall(error, 'oops', 0)}
        task.cancel(t.id)
        task.pcall(t.sleep, t, 1)
        after = true
    end)
    T.eq(caught, {false, 'oops'}, 'an error caught')
    T.eq(after, nil, 'the canceled task ended at its wait')
    T.eq(T.log_lines 'error', {}, 'quietly')
end)

T.case('a QUIT that cannot be sent is logged, and the connection closed', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    T.require 'hub.net.manager'.disconnect('test', 'a\nb')
    T.ok(c.closed, 'closed')
    T.ok(table.concat(T.log_lines 'irc', '\n'):find('QUIT not sent: ', 1, true), 'and why logged')
end)

T.case('a task is found while it lives, by id or by name and network', function()
    T.boot {} -- no network, so no connect task
    local task = T.require 'hub.runtime.task'
    local a = task.spawn('waiter', {net = 'test'}, function(t) t:sleep(60000) end)
    local b = task.spawn('waiter', {}, function(t) t:sleep(60000) end)
    T.eq({task.alive(a.id), task.alive(nil)}, {true, false}, 'alive by id')
    T.eq(task.find('waiter', 'test'), a, 'by name and network')
    T.eq(task.find('waiter', nil), b, 'without a network')
    T.eq(task.find('waiter', 'other'), nil, 'not on another network')
    local list = task.list()
    table.sort(list, function(x, y) return x.id < y.id end)
    T.eq(list, {a, b}, 'listed')
    table.insert(list, 'mine')
    T.eq(#task.list(), 2, "the list is the caller's own")
    task.cancel(a.id)
    T.eq({task.alive(a.id), task.find('waiter', 'test')}, {false, nil}, 'gone once canceled')
end)

T.case('a labeled request gets its whole reply', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c, {caps = 'batch labeled-response'})
    local sent = record 'irc.sent'

    local result = requester({311, 318}, 1000, 'WHOIS', 'nick', 'nick')
    T.eq(c:take(), {'@label=sc1 WHOIS nick nick'}, 'sent with a label')
    T.eq(sent[1].msg.tags, {label = 'sc1'}, 'label recorded')

    c:recv ':srv 311 me other u h * :someone else' -- not ours
    c:recv '@label=sc1 :srv BATCH +b labeled-response'
    c:recv '@batch=b :remote 311 me nick u h * :Real'
    c:recv '@batch=b :remote 312 me nick remote :info'
    T.eq(result, {}, 'nothing before the batch closes')
    c:recv ':srv BATCH :-b'
    T.eq(result, {'311 nick', done = true}, 'only its reply, filtered by command')

    local acked = requester({311}, 1000, 'WHOIS', 'gone')
    T.eq(c:take(), {'@label=sc2 WHOIS gone'}, 'labels count up')
    c:recv '@label=sc2 :srv ACK'
    T.eq(acked, {done = true}, 'ACK is an empty reply')

    local single = requester({401}, 1000, 'WHOIS', 'x')
    c:recv '@label=sc3 :srv 401 me x :No such nick'
    T.eq(single, {'401 x', done = true}, 'a single labeled message')

    local late = requester({401}, 20, 'WHOIS', 'y')
    T.wait_until(function() return late.done end, 'the timeout')
    T.eq(late, {done = true}, 'a timeout ends the iteration')
    c:recv '@label=sc4 :srv 401 me y :No such nick' -- late, and harmless
    T.eq(next(HUB.tasks), nil, 'no tasks left')
end)

T.case('a label inside its own batch waits for the batch', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c, {caps = 'batch labeled-response'})
    local result = requester({311, 312}, 1000, 'WHOIS', 'nick')
    c:recv '@label=sc1 :srv BATCH +b labeled-response'
    c:recv '@batch=b;label=sc1 :srv 311 me nick u h * :Real'
    T.eq(result, {}, 'not yet')
    c:recv '@batch=b :srv 312 me nick srv :info'
    c:recv ':srv BATCH -b'
    T.eq(result, {'311 nick', '312 nick', done = true}, 'the whole batch')
end)

T.case('a request from outside its task sends nothing', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c, {caps = 'batch labeled-response'})
    local task = T.require 'hub.runtime.task'
    local t = task.spawn('idle', {net = 'test'}, function(t) t:sleep(1000) end)
    T.raises('own coroutine', t.request, t, {401}, 1000, 'WHOIS', 'x')
    T.eq(c:take(), {}, 'nothing sent')
    T.eq(t.wait, 'sleep', 'its wait untouched')
    task.cancel(t.id)
end)

T.case('without labeled-response a request waits for each reply', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    c:take()

    local result = requester({311, 318}, 1000, 'WHOIS', 'nick')
    T.eq(c:take(), {'WHOIS nick'}, 'sent without a label')
    c:recv ':srv 311 me nick u h * :Real'
    T.eq(result, {'311 nick'}, 'each reply as it arrives')
    c:recv ':srv 318 me nick :End of WHOIS'
    T.eq(result, {'311 nick', '318 nick', done = true}, 'the body ends it')

    local late = requester({311}, 20, 'WHOIS', 'y')
    T.wait_until(function() return late.done end, 'the timeout')
    T.eq(late, {done = true}, 'a timeout ends the iteration')
end)

T.case('canceling a task kills its child and returns the terminal', function()
    boot {}
    local task = T.require 'hub.runtime.task'
    local tty = T.require 'hub.runtime.tty'
    local piped = task.spawn('piped', {}, function(t)
        t:execute('sleep', {'60'}, '')
        error 'canceled execute resumed'
    end)
    local terminal = task.spawn('terminal', {}, function(t)
        t:execute('sleep', {'60'})
        error 'canceled execute resumed'
    end)
    T.eq(type(piped.process), 'userdata', 'process handle kept')
    T.eq(tty.suspended(), true, 'terminal lent to the child')
    task.cancel(piped.id)
    task.cancel(terminal.id)
    T.eq(piped.process, nil, 'process canceled')
    T.eq(tty.suspended(), false, 'terminal returned')
    -- a child left running would keep the script past ctest's timeout
end)

-- A holds the terminal with a child that never exits on its own; the
-- others run `true` once it is theirs, recording in order their names,
-- exit codes, and whom the terminal passed to as their child exited
local function terminal_tasks(...)
    local task = T.require 'hub.runtime.task'
    local ran = {}
    local holder = task.spawn('holder', {}, function(t)
        t:execute('sleep', {'60'})
        error 'canceled execute resumed'
    end)
    local queued = {}
    for _, name in ipairs {...} do
        queued[name] = task.spawn(name, {}, function(t)
            local code = t:execute('true', {})
            table.insert(ran, {name, code, HUB.tty_holder or false})
        end)
    end
    return task, holder, queued, ran
end

T.case('terminal children take turns, in the order they asked', function()
    boot {}
    local tty = T.require 'hub.runtime.tty'
    local task, holder, q, ran = terminal_tasks('b', 'c')
    T.eq(holder.wait, 'execute', 'the first runs at once')
    T.eq({q.b.wait, q.c.wait}, {'tty', 'tty'}, 'the others wait for the terminal')
    T.eq(q.b.process, nil, 'no child started for a queued task')
    T.eq(HUB.tty_queue, {q.b.id, q.c.id}, 'queued in order')

    task.cancel(holder.id)
    T.eq(HUB.tty_holder, q.b.id, 'handed to the next')
    T.eq(tty.suspended(), true, 'the UI stays suspended through the handoff')
    T.eq(q.b.wait, 'tty', 'woken later, not inside the cancel')

    T.wait_until(function() return #ran == 2 end, 'both queued children')
    T.eq(ran, {{'b', 0, q.c.id}, {'c', 0, false}}, 'each in turn, b handing it to c')
    T.eq(tty.suspended(), false, 'terminal returned after the last')
    T.eq(HUB.tty_queue, {}, 'queue empty')
end)

T.case('a canceled task gives up its place for the terminal', function()
    boot {}
    local tty = T.require 'hub.runtime.tty'
    local task, holder, q, ran = terminal_tasks('b', 'c', 'd')

    task.cancel(q.c.id)
    T.eq(HUB.tty_queue, {q.b.id, q.d.id}, 'left the queue')

    -- given the terminal, then canceled before its wakeup: it passes on
    task.cancel(holder.id)
    T.eq(HUB.tty_holder, q.b.id, 'b given it')
    task.cancel(q.b.id)
    T.eq(HUB.tty_holder, q.d.id, 'b passed it to d')

    T.wait_until(function() return #ran == 1 end, 'the last child')
    T.sleep(20) -- b's wakeup timer, had it survived the cancel
    T.eq(ran, {{'d', 0, false}}, 'only d ran')
    T.eq(tty.suspended(), false, 'terminal returned')
end)

T.case('canceling every task starts no queued child', function()
    boot {}
    local tty = T.require 'hub.runtime.tty'
    local task, _, q, ran = terminal_tasks('b', 'c')
    task.cancel_all()
    T.eq({q.b.process, q.c.process}, {nil, nil}, 'no child started')
    T.eq(tty.suspended(), false, 'terminal returned')
    T.eq(HUB.tty_queue, {}, 'queue empty')
    T.sleep(20)
    T.eq(ran, {}, 'nothing ran')
end)

T.case('a task canceled while it runs never takes the terminal', function()
    boot {}
    local task = T.require 'hub.runtime.task'
    local tty = T.require 'hub.runtime.tty'
    local reached = false
    task.spawn('self-canceling', {}, function(t)
        task.cancel(t.id)
        t:execute('true', {})
        reached = true
    end)
    T.eq(reached, false, 'execute ended it')
    T.eq(tty.suspended(), false, 'terminal never taken')
    T.eq(next(HUB.tasks), nil, 'no tasks left')
end)

T.case('a closing network cancels its tasks', function()
    local fake = boot {network('test')}
    local c = fake.last()
    T.register(c)
    local task = T.require 'hub.runtime.task'
    local t = task.spawn('scoped', {net = 'test'}, function(t) t:wait_irc {'NEVER'} end)
    c:finish 'reset'
    T.eq(HUB.tasks[t.id], nil, 'canceled')
end)

T.case('a task waiting on wait_irc resumes after a reload', function()
    local fake = boot {network('test')}
    local c = fake.last()
    c:con()
    c:recv ':srv CAP * LS :'
    c:take()

    T.ok(T.reload {}, 'reload while registration waits for 001')
    local sent = record 'irc.sent'
    c:recv ':srv 001 me :Welcome'
    c:recv ':srv 376 me :End of MOTD'
    T.eq(rec().phase, 'connected', 'registration finished')
    T.eq(#sent, 1, 'its MODE went through the new generation')
    T.eq(sent[1].msg.command, 'MODE', 'command')
end)

T.case('a task that ends with an error closes its <close> variables', function()
    T.boot {strict = false}
    local task = T.require 'hub.runtime.task'
    local fail = T.require 'hub.lib.fail'
    local closed = {}
    local function resource(name)
        return setmetatable({}, {__close = function() table.insert(closed, name) end})
    end
    task.spawn('broken', {}, function()
        local _ <close> = resource 'error'
        error 'went wrong'
    end)
    task.spawn('refused', {}, function()
        local _ <close> = resource 'failure'
        fail.raise 'cannot do that'
    end)
    task.spawn('quitter', {}, function(t)
        local _ <close> = resource 'canceled'
        t:cancel()
        t:sleep(1000)
    end)
    T.eq(closed, {'error', 'failure', 'canceled'}, 'each closed once')
    local errors = T.log_lines 'error'
    T.eq(#errors, 2, 'each error reported once, the cancel not at all')
    local text = table.concat(errors, '\n')
    T.ok(text:find('went wrong', 1, true), text)
    T.ok(text:find('refused: cannot do that', 1, true), text)
end)

T.case('wait_irc takes a set holding numeric 001', function()
    boot {network('test')}
    local task = T.require 'hub.runtime.task'
    local got = {}
    local function wait(t)
        table.insert(got, t:wait_irc({[1] = true, [433] = true}).command)
    end
    task.spawn('first', {net = 'test'}, wait)
    task.deliver_irc('test', {command = 1})
    task.spawn('second', {net = 'test'}, wait)
    task.deliver_irc('test', {command = 433})
    T.eq(got, {1, 433}, 'either wakes it')
end)

T.case('a wait begun during a delivery is not woken by it', function()
    boot {network('test')}
    local task = T.require 'hub.runtime.task'
    local got = {}
    -- the first task's wakeup leads the second to the same kind of wait
    task.spawn('irc 1', {net = 'test'}, function(t)
        t:wait_irc {'X'}
        t:emit('test.go', {})
    end)
    task.spawn('irc 2', {net = 'test'}, function(t)
        t:wait_event 'test.go'
        got.irc = t:wait_irc({'X'}).n
    end)
    task.deliver_irc('test', {command = 'X', n = 1})
    T.eq(got.irc, nil, 'not the message from before the wait')
    task.deliver_irc('test', {command = 'X', n = 2})
    T.eq(got.irc, 2, 'the next one')

    task.spawn('event 1', {net = 'test'}, function(t)
        t:wait_event 'test.outer'
        t:emit('test.inner', {})
    end)
    task.spawn('event 2', {net = 'test'}, function(t)
        t:wait_event 'test.inner'
        got.event = t:wait_event('test.outer').n
    end)
    local bus = T.require 'hub.runtime.bus'
    bus.emit('test.outer', {n = 1})
    T.eq(got.event, nil, 'not the event from before the wait')
    bus.emit('test.outer', {n = 2})
    T.eq(got.event, 2, 'the next one')
end)

T.run()
