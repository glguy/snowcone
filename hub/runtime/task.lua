-- Tasks: coroutines that wait for IRC messages, events, timers, DNS,
-- child processes and prompts.
--
-- Tasks live in HUB.tasks, outside HUB.state; other layers ask about them
-- through alive, find and list. A task keeps running the code it started
-- with across a reload, but it is woken by the task module of whichever
-- generation is current. The two meet only here:
--
--   record fields  hub.Task, below
--   wait kinds     irc, reply, event, sleep, dns, execute, prompt, and
--                  tty (in execute, queued for the terminal)
--   resume values  wait_irc    the message, or nil on timeout
--                  request     (wait 'reply') the reply's messages, or nil
--                              on timeout
--                  wait_event  the event, or nil on timeout
--                  sleep       nothing
--                  dnslookup   err_or_nil, addr...
--                  execute     code, stdout, stderr  or  nil, err
--                  prompt      the answer, or nil when aborted
--
-- Keep that list stable. `seq` changes with every wait, so a wakeup meant
-- for an earlier wait (a late timer, say) is ignored.
--
-- A task body gets the task record as its first argument. It may hold
-- modules in upvalues, and runs its own generation's code until it
-- returns; module-level tables it reaches that way must be constants or
-- caches. What must be current (routes, the bus, configuration, the task
-- methods) it reaches through HUB: methods are found through
-- HUB.current, so t:send or t:emit after a reload reaches the new
-- generation's code. t:api is for a module a body can't require.
--
-- A canceled task stops at once when it is waiting. One canceled while it
-- runs (itself, or by a task it woke) finishes its step, and its next
-- wait ends it quietly. Canceling emits task.canceled.

local bus       <const> = require 'hub.runtime.bus'
local clock     <const> = require 'hub.runtime.clock'
local dispatch  <const> = require 'hub.runtime.dispatch'
local fail      <const> = require 'hub.lib.fail'
local log       <const> = require 'hub.runtime.log'
local timer     <const> = require 'hub.runtime.timer'
local tty       <const> = require 'hub.runtime.tty'
local traceback <const> = require 'hub.lib.traceback'

local M = {}

-- Shared by every generation's records. It must not capture this module.
local task_mt <const> = {
    __index = function(_, k)
        return HUB.current.task_methods[k]
    end,
    __tostring = function(t)
        return 'task ' .. t.id .. ' ' .. t.name
    end,
}

--- A task record. The methods are looked up in HUB.current.task_methods.
---@class hub.Task
---@field id integer
---@field name string
---@field owner string module or plugin, for cancel_owner
---@field net string|nil network id, for t:send and cancel_net
---@field co thread
---@field seq integer changes with every wait
---@field wait 'irc'|'reply'|'event'|'sleep'|'dns'|'execute'|'prompt'|'tty'|nil
---@field wait_since number|nil clock.now() when the wait began
---@field commands table<string|integer, true>|nil while waiting in wait_irc
---@field reply_label string|nil while waiting in request for a labeled reply
---@field topic string|nil while waiting in wait_event
---@field predicate (fun(ev: table): boolean)|nil while waiting in wait_event
---@field label string|nil while waiting in prompt
---@field timer integer|nil resource id of the wait's timeout, or of the
--- wakeup that gives a queued task the terminal
---@field lookup snowcone.Cancellable|nil
---@field process snowcone.Cancellable|nil
---@field tty boolean|nil true while the child has the terminal
---@field secrets table<hub.Secret, hub.PreparedSecret>|nil what the task
--- resolved ahead of time (runtime/secrets.lua)
local methods = {}
M.methods = methods

--- Live tasks, ordered by id.
local function sorted_tasks()
    local list = {}
    for _, t in pairs(HUB.tasks) do
        table.insert(list, t)
    end
    table.sort(list, function(a, b) return a.id < b.id end)
    return list
end

-- The tasks in a wait of a kind, ordered by id, and the seq of each one's
-- wait. For a delivery: a task it wakes may lead another to begin a new
-- wait, which what is being delivered came before.
local function waiting_tasks(kind)
    local list, seqs = {}, {}
    for _, t in ipairs(sorted_tasks()) do
        if t.wait == kind then
            table.insert(list, t)
            seqs[t] = t.seq
        end
    end
    return list, seqs
end

-- Give up the terminal, or a place in its queue. The task it passes to
-- wakes from a timer, not here: this runs inside another task's wakeup or
-- cancel, and at shutdown the task is canceled before its child starts.
local function release_tty(t)
    local next_id = tty.release(t.id)
    if next_id then
        local n = HUB.tasks[next_id]
        n.timer = timer.start('task', 0, 'task.wake', n.id, n.seq)
    end
end

-- Clear what the current wait set up. Canceling a lookup or a child that
-- has finished does nothing; one still running never calls back.
local function end_wait(t)
    if t.timer then
        timer.cancel(t.timer)
        t.timer = nil
    end
    if t.lookup then
        t.lookup:cancel()
        t.lookup = nil
    end
    if t.process then
        t.process:cancel()
        t.process = nil
    end
    if t.tty then
        t.tty = nil
        release_tty(t)
    end
    t.wait = nil
    t.commands = nil
    t.reply_label = nil
    t.topic = nil
    t.predicate = nil
    t.label = nil
end

-- Raised by a canceled task's next wait; ends it without a report. A
-- field, not identity, since the generation that raises it may not be
-- the one that resumed the task.

--- Whether err is what ends a canceled task, which code catching errors
--- in a task must let through.
---@param err any
---@return boolean
function M.is_canceled(err)
    return type(err) == 'table' and err.task_canceled == true
end
local is_canceled <const> = M.is_canceled

--- pcall, for code in a task that handles errors itself: what ends a
--- canceled task passes through.
---@param f function
---@return boolean ok
---@return any ... what f returned, or the error
function M.pcall(f, ...)
    local results = table.pack(pcall(f, ...))
    if not results[1] and is_canceled(results[2]) then error(results[2], 0) end
    return table.unpack(results, 1, results.n)
end

--- End the running task as a canceled one ends, without a report: for a
--- task whose work was canceled underneath it.
function M.stop()
    error({task_canceled = true}, 0)
end

--- Resume a task if it is still waiting on the wait numbered seq.
function M.resume(id, seq, ...)
    local t = HUB.tasks[id]
    if t == nil or t.seq ~= seq then
        return
    end
    end_wait(t)

    local ok, err = coroutine.resume(t.co, ...)
    if coroutine.status(t.co) == 'dead' and HUB.tasks[id] == t then
        HUB.tasks[id] = nil
    end
    if ok then return end

    local message = fail.message(err)
    -- before the close, which unwinds the stack
    local trace = not message and traceback(err, t.co)
    -- An error leaves the body's <close> variables open. The result isn't
    -- checked: it is the same error again, or one from closing them, which
    -- cancel ignores too.
    if coroutine.status(t.co) == 'dead' then
        coroutine.close(t.co)
    end
    if is_canceled(err) then return end
    if message then
        -- a failure, as a command's is, named for the task
        dispatch.report('task ' .. t.name, fail.new(t.name .. ': ' .. message), true)
    else
        dispatch.report('task ' .. t.name, trace)
    end
end

--- Start a task. It runs until its first wait before spawn returns.
---@param name string
---@param opts {net: string|nil, owner: string|nil, secrets: table<hub.Secret, hub.PreparedSecret>|nil}
---@param fn fun(t: hub.Task, ...)
---@param ... any passed to fn after the task
---@return hub.Task
function M.spawn(name, opts, fn, ...)
    local id = (HUB.task_next_id or 0) + 1
    HUB.task_next_id = id
    local t = setmetatable({
        id = id,
        name = name,
        owner = opts.owner or name,
        net = opts.net,
        co = coroutine.create(fn),
        seq = 0,
        secrets = opts.secrets,
    }, task_mt)
    HUB.tasks[id] = t
    M.resume(id, 0, t, ...)
    return t
end

--- Whether a task is live: spawned, and not yet done or canceled.
---@param id integer|nil
---@return boolean
function M.alive(id)
    return id ~= nil and HUB.tasks[id] ~= nil
end

--- A live task of a name on a network, or nil.
---@param name string
---@param net string|nil
---@return hub.Task|nil
function M.find(name, net)
    for _, t in pairs(HUB.tasks) do
        if t.name == name and t.net == net then return t end
    end
end

--- The live tasks, in no order, in a list of the caller's own.
---@return hub.Task[]
function M.list()
    local list = {}
    for _, t in pairs(HUB.tasks) do table.insert(list, t) end
    return list
end

--- Stop a task wherever it is waiting.
function M.cancel(id)
    local t = HUB.tasks[id]
    if t == nil then return end
    HUB.tasks[id] = nil
    -- queued for the terminal, or given it and not yet woken
    if t.wait == 'tty' then
        release_tty(t)
    end
    end_wait(t)
    -- a running task (itself, or one whose step led here) finishes its
    -- step, and its next wait ends it
    if coroutine.status(t.co) == 'suspended' then
        coroutine.close(t.co)
    end
    bus.emit('task.canceled', {task = id, name = t.name, net = t.net})
end

--- Cancel every task, at shutdown.
function M.cancel_all()
    for _, t in ipairs(sorted_tasks()) do
        M.cancel(t.id)
    end
end

--- Cancel every task scoped to a network.
function M.cancel_net(net)
    for _, t in ipairs(sorted_tasks()) do
        if t.net == net then
            M.cancel(t.id)
        end
    end
end

--- Cancel every task an owner started.
function M.cancel_owner(owner)
    for _, t in ipairs(sorted_tasks()) do
        if t.owner == owner then
            M.cancel(t.id)
        end
    end
end

--- Wake tasks of a network waiting for this message's command.
function M.deliver_irc(net, msg)
    local list, seqs = waiting_tasks 'irc'
    for _, t in ipairs(list) do
        if t.wait == 'irc' and t.seq == seqs[t] and t.net == net and t.commands[msg.command] then
            M.resume(t.id, t.seq, msg)
        end
    end
end

--- Wake the task of a network waiting for the reply labeled label.
---@param messages hub.Message[]
function M.deliver_reply(net, label, messages)
    for _, t in pairs(HUB.tasks) do
        if t.wait == 'reply' and t.net == net and t.reply_label == label then
            return M.resume(t.id, t.seq, messages)
        end
    end
end

--- Wake tasks waiting for this event. Called by bus.emit.
function M.deliver_event(topic, ev)
    local list, seqs = waiting_tasks 'event'
    for _, t in ipairs(list) do
        if t.wait == 'event' and t.seq == seqs[t] and t.topic == topic then
            local ok, wanted = true, true
            if t.predicate then
                ok, wanted = xpcall(t.predicate, traceback, ev)
            end
            if not ok then
                -- its own failure, not the emitter's
                M.cancel(t.id)
                dispatch.report('task ' .. t.name, wanted)
            elseif wanted then
                M.resume(t.id, t.seq, ev)
            end
        end
    end
end

--- Answer a task waiting in prompt; nil aborts it.
function M.answer(id, text)
    local t = HUB.tasks[id]
    if t and t.wait == 'prompt' then
        M.resume(id, t.seq, text)
    end
end

-- Methods ============================================================

-- Begin a wait: everything a wakeup needs is recorded before yielding
local function begin_wait(t, kind, timeout_ms)
    if coroutine.running() ~= t.co then
        error('a task can only wait from its own coroutine', 3)
    end
    -- canceled, or started by a handler that runs after shutdown, when a
    -- lookup or child would delay the exit
    if HUB.tasks[t.id] ~= t or dispatch.is_shut_down() then
        M.stop()
    end
    t.seq = t.seq + 1
    t.wait = kind
    t.wait_since = clock.now()
    if timeout_ms then
        t.timer = timer.start('task', timeout_ms, 'task.wake', t.id, t.seq)
    end
end

-- A list's first element is a command; a set's [1], numeric 001, is true
local function as_set(commands)
    if commands[1] == nil or commands[1] == true then return commands end
    local set = {}
    for _, c in ipairs(commands) do set[c] = true end
    return set
end

--- Wait for a message on the task's network whose command is in commands
--- (a list or a set). Returns nil on timeout.
function methods.wait_irc(t, commands, timeout_ms)
    begin_wait(t, 'irc', timeout_ms)
    t.commands = as_set(commands)
    return coroutine.yield()
end

--- Send a command and iterate over its replies whose command is in
--- commands (a list or a set):
---
---   for msg in t:request(commands, timeout_ms, cmd, ...) do ... end
---
--- With labeled-response the iteration covers the server's whole reply,
--- received before the first step, and ends with it; timeout_ms limits
--- the wait for the reply. Without it, each step is a wait_irc, and only a
--- timeout ends the iteration, so the body must break once it has its
--- answer and check that each message is about its request.
---@param commands (string|integer)[]|table<string|integer, true>
---@param timeout_ms integer|nil
---@param cmd string|integer
---@param ... hub.SendArg
---@return fun(): hub.Message|nil
function methods.request(t, commands, timeout_ms, cmd, ...)
    -- checked before the command goes out, not only when the wait begins
    if coroutine.running() ~= t.co then
        error('a task can only wait from its own coroutine', 2)
    end
    commands = as_set(commands)
    local label = dispatch.route 'net.send_request' (t.net, cmd, ...)
    if label == nil then
        return function() return t:wait_irc(commands, timeout_ms) end
    end

    local messages = t:wait_reply(label, timeout_ms) or {}
    local i = 0
    return function()
        repeat
            i = i + 1
            local msg = messages[i]
        until msg == nil or commands[msg.command]
        return messages[i]
    end
end

--- Wait for the labeled reply to a line sent with label (net/send.lua):
--- its messages, one ACK when the server had nothing to say, or nil on
--- timeout.
---@param label string
---@param timeout_ms integer|nil
---@return hub.Message[]|nil
function methods.wait_reply(t, label, timeout_ms)
    begin_wait(t, 'reply', timeout_ms)
    t.reply_label = label
    return coroutine.yield()
end

--- Wait for an event on the bus. Returns nil on timeout.
function methods.wait_event(t, topic, predicate, timeout_ms)
    begin_wait(t, 'event', timeout_ms)
    t.topic = topic
    t.predicate = predicate
    return coroutine.yield()
end

function methods.sleep(t, ms)
    begin_wait(t, 'sleep', ms)
    coroutine.yield()
end

--- Resolve a hostname: nil and its addresses, or an error.
---@param name string
---@return string|nil error
---@return string ... addresses
function methods.dnslookup(t, name)
    begin_wait(t, 'dns')
    t.lookup = snowcone.dnslookup(name, dispatch.trampoline('task.wake', t.id, t.seq))
    return coroutine.yield()
end

--- Run a program. Without input the child gets the terminal, and the UI
--- is suspended until it exits; while another task's child has it, this
--- one waits its turn first. Canceling the task kills the child.
---@param command string
---@param args (string|number)[]|nil
---@param input string|nil written to the child's stdin
---@param opts {group: boolean|nil, max_output: integer|nil}|nil group kills
--- the child's descendants too on cancel, while the child itself runs
--- (needs input); max_output limits the bytes of stdout and of stderr
---@return integer|nil code exit status, nil on failure
---@return string output stdout, or the error
---@return string|nil stderr
function methods.execute(t, command, args, input, opts)
    if input == nil then
        -- first, so a canceled task raises before it takes the terminal
        begin_wait(t, 'tty')
        if not tty.acquire(t.id) then
            coroutine.yield() -- woken holding it
        end
        t.tty = true
    end
    begin_wait(t, 'execute')
    local options = {input = input}
    for k, v in pairs(opts or {}) do options[k] = v end
    local ok, result = pcall(snowcone.execute, command, args or {},
        dispatch.trampoline('task.wake', t.id, t.seq), options)
    if not ok then
        t.seq = t.seq + 1
        end_wait(t)
        error(result, 2)
    end
    t.process = result
    return coroutine.yield()
end

--- Ask the user for a secret. Returns nil when aborted.
function methods.prompt(t, label)
    begin_wait(t, 'prompt')
    t.label = label
    bus.emit('task.prompt', {task = t.id, label = label, net = t.net})
    return coroutine.yield()
end

--- Start a task on this one's network, with its owner and the secrets
--- it prepared. It runs until its first wait before spawn returns.
---@param name string
---@param fn fun(t: hub.Task, ...)
---@param ... any passed to fn after the task
---@return hub.Task
function methods.spawn(t, name, fn, ...)
    return M.spawn(name, {net = t.net, owner = t.owner, secrets = t.secrets}, fn, ...)
end

--- Send an IRC command on the task's network.
function methods.send(t, command, ...)
    return dispatch.route 'net.send' (t.net, command, ...)
end

--- Log a line, tagged with the task's network.
function methods.log(t, category, fmt, ...)
    log.add_net(t.net, category, fmt, ...)
end

function methods.emit(_, topic, ev)
    bus.emit(topic, ev)
end

function methods.cancel(t)
    M.cancel(t.id)
end

--- A module of the current generation, for bodies that need more.
function methods.api(_, name)
    return HUB.current.gen.require(name)
end

M.routes = {
    ['task.wake'] = M.resume,
    ['task.event'] = M.deliver_event,
}

return M
