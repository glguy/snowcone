-- Sending IRC commands.
--
-- An argument is a string, or {content = string, secret = true} to keep it
-- out of logs. Requests (t:request), PRIVMSG and NOTICE carry a label tag
-- (unless the caller gave one) when the network has labeled-response, so
-- the server's reply can be matched to them; tags don't count against the
-- line length. The message, its secrets masked, goes to the network's
-- console log and the `irc.sent` event; chat echo is the chat feature's
-- business. M.raw, a debugging escape
-- hatch for text that need not be valid IRC, records its line in the
-- console but doesn't emit `irc.sent`.
--
-- A network's `rate_limit` paces its lines (lib/ratelimit.lua). A line
-- that can't go yet waits in rec.sendq = {t, lines, timer}: t is the
-- bucket's time, lines the {raw, msg} entries in order, timer the resource
-- id of the pending drain. A queued line is recorded and reported at once,
-- with msg.delivery = {state = 'queued'}; the queue sets state to 'sent'
-- (and delay, in seconds) when it writes the line, or to 'dropped' when
-- the connection ends first. Copies of the message share that table. A
-- line written at once has no delivery field.

local bus        <const> = require 'hub.runtime.bus'
local clock      <const> = require 'hub.runtime.clock'
local dispatch   <const> = require 'hub.runtime.dispatch'
local intent     <const> = require 'hub.net.intent'
local irc_model  <const> = require 'hub.net.irc'
local log        <const> = require 'hub.runtime.log'
local plural     <const> = require 'hub.lib.plural'
local resources  <const> = require 'hub.runtime.resources'
local timer      <const> = require 'hub.runtime.timer'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local fail       <const> = require 'hub.lib.fail'
local irc_param  <const> = require 'hub.lib.irc_param'
local ratelimit  <const> = require 'hub.lib.ratelimit'

local M = {}

---@alias hub.SendArg string|number|{content: string, secret: boolean|nil}

---@class hub.SendQueue
---@field t number the bucket's time
---@field lines {raw: string, msg: hub.Message}[] in order
---@field timer integer|nil resource id of the pending drain

--- Record a message, sent or received, in its network's console.
function M.record(rec, msg)
    OrderedMap.insert(rec.console, true, msg)
end

--- Build the wire form of a command and its masked message record.
---@param cmd string|integer
---@param ... hub.SendArg
---@return string raw line with CRLF
---@return hub.Message msg as recorded
function M.build(cmd, ...)
    local msg = {
        tags = {},
        command = cmd,
        source = '>>>',
        timestamp = clock.now(),
        epoch = os.time(),
    }

    -- a command is letters or a three-digit numeric, as the parser has it
    local word = cmd
    if math.type(cmd) == 'integer' and 0 <= cmd and cmd <= 999 then
        word = string.format('%03d', cmd)
    elseif type(cmd) ~= 'string' or not (cmd:find '^%a+$' or cmd:find '^%d%d%d$') then
        error('bad command: ' .. tostring(cmd), 0)
    end

    local parts = {word}
    local n = select('#', ...)

    for i = 1, n do
        local v = select(i, ...)
        local part
        if v == nil then
            error('missing argument ' .. i .. ' to ' .. tostring(cmd), 3)
        elseif type(v) == 'table' then
            part = tostring(v.content)
            if v.secret then
                msg[i] = '\x0304*'
            else
                msg[i] = part
            end
        else
            part = tostring(v)
            msg[i] = part
        end

        -- Only the last argument can be empty, start with : or hold a space
        if irc_param.prohibited(part) then
            error('prohibited character in command argument', 0)
        elseif not irc_param.middle(part) then
            if i ~= n then
                -- often a word the user typed
                error(string.format(
                    "an argument before the last can't be empty, start with ':' or hold a space: %q", part), 0)
            end
            parts[i + 1] = ':' .. part
        else
            parts[i + 1] = part
        end
    end

    return table.concat(parts, ' ') .. '\r\n', msg
end

local tag_escapes <const> = {
    [';'] = '\\:', [' '] = '\\s', ['\\'] = '\\\\', ['\r'] = '\\r', ['\n'] = '\\n',
}

-- The wire form of tags, whatever their keys: a server's may be ones we
-- wouldn't send
local function tag_text(tags)
    if tags == nil or next(tags) == nil then return '' end
    local keys = {}
    for k in pairs(tags) do table.insert(keys, k) end
    table.sort(keys)
    for i, k in ipairs(keys) do
        local v = tags[k]
        if v ~= '' and v ~= true then
            keys[i] = k .. '=' .. string.gsub(v, '[; \\\r\n]', tag_escapes)
        end
    end
    return '@' .. table.concat(keys, ';') .. ' '
end

--- The wire form of message tags to send, '@a=1;b=2 ', or '' without any.
--- A tag whose value is '' or true (as the parser gives one without) has
--- none.
---@param tags table<string, string|true>|nil
---@return string
function M.tag_prefix(tags)
    for k in pairs(tags or {}) do
        -- [+][vendor/]name: nothing that could end the tag or the line
        if not k:find '^%+?[%w%-%.]-/?[%w%-]+$' then
            error(string.format('bad tag key: %q', k), 0)
        end
    end
    return tag_text(tags)
end

--- The line of a message as recorded (M.record), without CRLF: its tags,
--- its source unless it is ours, its command, and its arguments, the last
--- after a colon. An argument of ours that was secret is as masked.
---@param msg hub.Message
---@return string
function M.wire(msg)
    local parts = {tag_text(msg.tags)}
    if msg.source and msg.source ~= '>>>' then
        table.insert(parts, ':' .. msg.source .. ' ')
    end
    local command = msg.command
    table.insert(parts, math.type(command) == 'integer' and string.format('%03d', command) or tostring(command))
    local n = #msg
    for i, p in ipairs(msg) do
        table.insert(parts, (i == n and ' :' or ' ') .. p)
    end
    return table.concat(parts)
end

-- The send queue ====================================================

-- The network's queue, created with a full burst when first needed
local function queue(rec)
    local q = rec.sendq
    if q == nil then
        q = {t = clock.now(), lines = {}}
        rec.sendq = q
    end
    return q
end

-- Seconds until the rate limit lets the next line go
local function wait(rec, q)
    local limit = rec.cfg.rate_limit
    if limit == nil then return 0 end
    return ratelimit.wait(q.t, clock.now(), limit.burst, limit.interval)
end

local function write(rec, q, conn, entry)
    local now = clock.now()
    local limit = rec.cfg.rate_limit
    if limit then
        q.t = ratelimit.take(q.t, now, limit.interval)
    end
    conn:send(entry.raw)
    local delivery = entry.msg.delivery
    if delivery then
        delivery.state = 'sent'
        delivery.delay = now - entry.msg.timestamp
    end
end

-- Write the lines the rate limit allows now, and start a timer for the
-- rest
local function drain(rec)
    local q = rec.sendq
    local conn = rec.conn and resources.get(rec.conn)
    if not (q and conn) then return end
    local lines = q.lines
    while lines[1] do
        local seconds = wait(rec, q)
        if seconds > 0 then
            if not q.timer then
                local ms = math.max(1, math.ceil(seconds * 1000))
                q.timer = timer.start('net', ms, 'net.send_drain', rec.id, rec.attempt)
            end
            return
        end
        write(rec, q, conn, table.remove(lines, 1))
        dispatch.dirty()
    end
end

-- Write a line, or queue it behind the others (in front of them when
-- first is true)
local function submit(rec, conn, raw, msg, first)
    local q = queue(rec)
    local entry = {raw = raw, msg = msg}
    if not q.lines[1] and wait(rec, q) == 0 then
        write(rec, q, conn, entry)
        return
    end
    msg.delivery = {state = 'queued'}
    table.insert(q.lines, first and 1 or #q.lines + 1, entry)
    drain(rec)
end

--- Drop the network's queued lines, marking them dropped, and its drain
--- timer.
---@param rec hub.Network
---@return integer # how many lines were dropped
function M.drop(rec)
    local q = rec.sendq
    if q == nil then return 0 end
    rec.sendq = nil
    if q.timer then
        timer.cancel(q.timer)
    end
    for _, entry in ipairs(q.lines) do
        entry.msg.delivery.state = 'dropped'
    end
    local n = #q.lines
    if n > 0 then
        log.add_net(rec.id, 'irc', 'dropped %s', plural(n, 'queued line'))
        dispatch.dirty()
    end
    return n
end

--- A line sent now would be written at once, not queued.
function M.ready(net)
    local rec = HUB.state.nets[net]
    if not (rec and rec.conn) or rec.phase == 'connecting' then return false end
    local q = queue(rec)
    return not q.lines[1] and wait(rec, q) == 0
end

-- Sending ============================================================

-- A network's record and connection, or nothing while it has none to
-- send on
local function connected(net)
    local rec = HUB.state.nets[net]
    local conn = rec and rec.conn and resources.get(rec.conn)
    -- while connecting, the server's key may not have been checked yet
    if not conn or rec.phase == 'connecting' then return nil end
    return rec, conn
end

-- A network's record and connection. One without a connection now is a
-- failure (lib/fail): the moment's, not a fault of the caller, which can't
-- know when a connection drops. A network that doesn't exist is a fault.
local function connection(net)
    local rec, conn = connected(net)
    if not rec then
        if not HUB.state.nets[net] then
            -- at its own position: a fault, whoever called, and however
            -- (pcall's caller has none to give it)
            error('no such network: ' .. tostring(net))
        end
        fail.raise(net .. ' is not connected')
    end
    ---@cast rec -nil fail.raise raised otherwise
    ---@cast conn -nil connected gives one with rec
    return rec, conn
end

--- The model of a network's connection, for a command that needs one: one
--- not connected is a failure, as sending would find, but before anything
--- else is asked or checked.
---@param net string network id
---@return hub.Irc
function M.need_irc(net)
    return (connection(net)).irc --[[@as hub.Irc]]
end

-- A label unique on the connection, or nil when replies can't carry one
local function new_label(irc)
    if not (irc and irc_model.has_labels(irc)) then return end
    local n = (irc.label_next or 0) + 1
    irc.label_next = n
    -- sc for snowcone, apart from labels typed by hand
    return 'sc' .. n
end

-- Chat lines are labeled so their echo or error can be matched to them
local labeled_commands <const> = {PRIVMSG = true, NOTICE = true}

-- Commands that say what we want of the session (net/intent.lua)
local wants <const> = {JOIN = true, AWAY = true}

-- Clients may send at most this many bytes of tags, not counting the
-- leading @ and trailing space
local max_tag_bytes <const> = 4094

-- The line to write and its record, and why it is too long, if it is:
-- the command past the server's length, or the tags past ours, which don't
-- count against it
local function measured(rec, tags, cmd, ...)
    local raw, msg = M.build(cmd, ...)
    local linelen = rec.irc and rec.irc.linelen or 512
    if #raw > linelen then
        return raw, msg, 'message too long: ' .. #raw
    end
    if tags then
        local prefix = M.tag_prefix(tags)
        if #prefix - 2 > max_tag_bytes then
            return raw, msg, 'tags too long: ' .. #prefix - 2
        end
        raw = prefix .. raw
        for k, v in pairs(tags) do msg.tags[k] = v end
    end
    return raw, msg
end

-- The line to write and its record, checked as the connection takes it
local function line(rec, tags, cmd, ...)
    local raw, msg, too_long = measured(rec, tags, cmd, ...)
    if too_long then error(too_long, 0) end
    return raw, msg
end

-- tags with label added in front, or tags as they are without one
local function with_label(tags, label)
    if not label then return tags end
    local t = {label = label}
    for k, v in pairs(tags or {}) do t[k] = v end
    return t
end

-- tags as sending would make them, to measure: with a label as long as
-- the next would be when it would get one, and nil for none
local function as_labeled(rec, tags, labeled)
    if labeled and not tags.label and rec.irc and irc_model.has_labels(rec.irc) then
        tags = with_label(tags, 'sc' .. (rec.irc.label_next or 0) + 1)
    end
    return next(tags) and tags or nil
end

-- how: nil to wait in turn, 'first' to go ahead of the queue, 'last' to
-- drop the queue and write at once. A chat line gets a label unless tags
-- has one. Returns the line's record.
local function send(how, net, tags, cmd, ...)
    local rec, conn = connection(net)
    if type(cmd) == 'string' then cmd = cmd:upper() end -- /quote takes either case
    if labeled_commands[cmd] and not (tags and tags.label) then
        tags = with_label(tags, new_label(rec.irc))
    end

    local raw, msg = line(rec, tags, cmd, ...)

    if how == 'last' then
        M.drop(rec)
        conn:send(raw)
    else
        submit(rec, conn, raw, msg, how == 'first')
    end
    local first = ...
    if cmd == 'NICK' and rec.irc and type(first) == 'string' then
        irc_model.note_nick_sent(rec.irc, first)
    end
    if wants[cmd] then
        local args = {}
        for i = 1, select('#', ...) do
            local v = select(i, ...)
            args[i] = tostring(type(v) == 'table' and v.content or v)
        end
        intent.sent(rec, cmd, args)
    end
    irc_model.note_statusmsg(rec.irc, msg)
    M.record(rec, msg)
    bus.emit('irc.sent', {net = net, msg = msg})
    dispatch.dirty()
    return msg
end

--- Send a command on a network's connection. It waits its turn when the
--- network's rate limit holds it back.
---@param net string network id
---@param cmd string|integer
---@param ... hub.SendArg
function M.send(net, cmd, ...)
    send(nil, net, nil, cmd, ...)
end

-- Client-only tags (+name) need the message-tags capability
local function client_tags_allowed(rec, tags)
    local caps = rec.irc and rec.irc.caps_enabled or {}
    if not caps['message-tags'] then
        for k in pairs(tags) do
            if k:sub(1, 1) == '+' then
                error('client-only tag without message-tags: ' .. k, 0)
            end
        end
    end
end

--- Send a command with message tags. Client-only tags (+name) need the
--- message-tags capability; the server judges the others.
---@param net string network id
---@param tags table<string, string> values unescaped; '' for no value
---@param cmd string|integer
---@param ... hub.SendArg
function M.send_tagged(net, tags, cmd, ...)
    client_tags_allowed(connection(net), tags)
    send(nil, net, next(tags) and tags or nil, cmd, ...)
end

--- Check a command as send_tagged or send_labeled would send it, without
--- sending it, raising at level 0 what they would refuse: a network not
--- connected, a bad command or argument, tags they can't carry, or a line
--- too long, with the label it would get. For a line the user gave, as
--- /quote checks through fail.call: what this refuses is about what was
--- given.
---@param net string network id
---@param tags table<string, string> values unescaped; '' for no value
---@param cmd string|integer
---@param ... hub.SendArg
function M.check(net, tags, cmd, ...)
    local rec = connection(net)
    client_tags_allowed(rec, tags)
    line(rec, as_labeled(rec, tags, true), cmd, ...)
end

--- Why a command is too long to send, with the label it would get, or
--- nil when it fits, or there is no connection to measure it against.
--- What typed text can cause; a bad command or argument raises, as
--- sending it would: that is the caller's to fix.
---@param net string network id
---@param tags table<string, string>|nil
---@param cmd string|integer
---@param ... hub.SendArg
---@return string|nil
function M.too_long(net, tags, cmd, ...)
    local rec = connected(net)
    if not rec then return nil end
    return (select(3, measured(rec, as_labeled(rec, tags or {}, labeled_commands[cmd]), cmd, ...)))
end

--- Send a command carrying text the user typed, as send_tagged does, or
--- send without tags: a line the text makes too long is a failure
--- (lib/fail), the user's to fix, as is a network not connected; anything
--- else it refuses is an error.
---@param net string network id
---@param tags table<string, string>|nil
---@param cmd string|integer
---@param ... hub.SendArg
function M.send_typed(net, tags, cmd, ...)
    local why = M.too_long(net, tags, cmd, ...)
    if why then fail.raise(why) end
    if tags and next(tags) then
        M.send_tagged(net, tags, cmd, ...)
    else
        M.send(net, cmd, ...)
    end
end

--- Send a command ahead of any queued lines, for replies that can't wait,
--- like PONG. It still counts against the rate limit.
function M.send_first(net, cmd, ...)
    send('first', net, nil, cmd, ...)
end

--- Drop the queued lines and send a command at once, outside the rate
--- limit: a last line, like QUIT.
function M.send_last(net, cmd, ...)
    send('last', net, nil, cmd, ...)
end

--- Send a command whose replies a task waits for (t:request). With
--- labeled-response it carries a label, unique on the connection, that
--- the reply will carry too.
---@param net string network id
---@param cmd string|integer
---@param ... hub.SendArg
---@return string|nil label nil when the network can't label replies
function M.send_request(net, cmd, ...)
    return (M.send_labeled(net, nil, cmd, ...))
end

--- Send a command with message tags (as send_tagged) and, with
--- labeled-response, a new label that its reply will carry.
---@param net string network id
---@param tags table<string, string>|nil without a label
---@param cmd string|integer
---@param ... hub.SendArg
---@return string|nil label nil when the network can't label replies
---@return hub.Message msg the line's record
function M.send_labeled(net, tags, cmd, ...)
    local rec = connection(net)
    local label = new_label(rec.irc)
    tags = with_label(tags, label) or {}
    client_tags_allowed(rec, tags)
    return label, send(nil, net, next(tags) and tags or nil, cmd, ...)
end

-- A raw line's body, checked: no CR, LF or NUL, and no longer than the
-- server would read, not counting tags
local function raw_body(rec, text)
    if text:find '[\x00\r\n]' then
        error('prohibited character in raw line', 0)
    end
    local body = text:gsub('^@[^ ]* *', '')
    local linelen = rec.irc and rec.irc.linelen or 512
    if #body + 2 > linelen then
        error('line too long: ' .. #body + 2, 0)
    end
    return body
end

--- Check text as raw would send it, without sending it, raising at level
--- 0 what raw would refuse. For a line the user gave, as /raw checks
--- through fail.call.
---@param net string network id
---@param text string
function M.check_raw(net, text)
    raw_body((connection(net)), text)
end

--- Send text as a line exactly as given, without checking it as a
--- command. It still may not contain CR, LF or NUL.
function M.raw(net, text)
    local rec, conn = connection(net)
    local body = raw_body(rec, text)
    local msg = {
        tags = {},
        command = 'RAW',
        source = '>>>',
        timestamp = clock.now(),
        epoch = os.time(),
        text,
    }
    submit(rec, conn, text .. '\r\n', msg)
    intent.sent_raw(rec, text)
    local cmd, nick = body:match '^([^ ]+) +:?([^ ]+)'
    if cmd and cmd:upper() == 'NICK' and rec.irc then
        irc_model.note_nick_sent(rec.irc, nick)
    end
    M.record(rec, msg)
    dispatch.dirty()
end

M.routes = {
    ['net.send'] = M.send,
    ['net.send_request'] = M.send_request,
    ['net.send_drain'] = function(id, attempt)
        local rec = HUB.state.nets[id]
        if not (rec and rec.attempt == attempt and rec.sendq) then return end
        rec.sendq.timer = nil
        drain(rec)
    end,
}

return M
