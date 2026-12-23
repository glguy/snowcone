-- Connection manager: one record per network (hub.Network,
-- state.nets[id]), any number connected at once.
--
-- A record's target is what we want of it (connected, idle, removed);
-- its phase is where the current attempt is:
--
--   idle               no connection
--   resolving_secrets  the layers' secrets (runtime/secrets.lua)
--   connecting         the transport and its layers (TLS, a proxy, a
--                      WebSocket), with each TLS layer's pinned key checked
--   registering        net/registration.lua
--   connected          registered
--   closing            QUIT sent, waiting for the server to close
--
-- A closed connection reconnects while the target is connected and the
-- reason allows, after a backoff with jitter that resets once a
-- connection has stayed up a while; a ban waits the longest. Liveness
-- pings a quiet connection, measures lag, closes one that stays silent
-- and times out connecting. A configuration change updates the records:
-- new networks, removed ones, and connection settings that wait for
-- /reconnect under a live connection.
--
-- Connection callbacks are trampolines bound to (id, attempt). Events from
-- any attempt but the current live one are dropped, so a connection that
-- closed and reconnected before its old events drained is safe. An
-- inbound line goes to the console, then the batch collector
-- (net/batch.lua), the protocol handlers (net/handlers.lua), the
-- server-notice check (net/snote), the tasks waiting on it, and last the
-- irc.message event; a replayed line stops at the batch.

local batch        <const> = require 'hub.net.batch'
local bus          <const> = require 'hub.runtime.bus'
local clock        <const> = require 'hub.runtime.clock'
local config       <const> = require 'hub.runtime.config'
local cschema      <const> = require 'hub.runtime.config_schema'
local dispatch     <const> = require 'hub.runtime.dispatch'
local fail         <const> = require 'hub.lib.fail'
local handlers     <const> = require 'hub.net.handlers'
local intent       <const> = require 'hub.net.intent'
local irc_model    <const> = require 'hub.net.irc'
local log          <const> = require 'hub.runtime.log'
local N            <const> = require 'hub.lib.numerics'
local OrderedMap   <const> = require 'hub.lib.OrderedMap'
local pin_lib      <const> = require 'hub.lib.pin'
local pace         <const> = require 'hub.runtime.pace'
local registration <const> = require 'hub.net.registration'
local resources    <const> = require 'hub.runtime.resources'
local secrets      <const> = require 'hub.runtime.secrets'
local send         <const> = require 'hub.net.send'
local snote        <const> = require 'hub.net.snote'
local task         <const> = require 'hub.runtime.task'
local timer        <const> = require 'hub.runtime.timer'
local traceback    <const> = require 'hub.lib.traceback'
local tablex       <const> = require 'pl.tablex'

local M = {}

--- A network's record, state.nets[id].
---@class hub.Network
---@field id string
---@field cfg table network configuration (from state.config, or as a
--- plugin supplied it)
---@field attempt_cfg table|nil the network configuration the current attempt
--- was started with, which its connection and registration go by while cfg
--- follows reloads; nil when idle
---@field owner string|nil the resource owner of the plugin that supplies
--- the network (M.supply); nil for one the configuration lists
---@field declared integer|nil of a supplied network, the generation whose
--- plugin last supplied it
---@field target 'connected'|'idle'|'removed'
---@field shelved boolean set aside: left out of the status bar until
--- connected, and its state discarded once idle (discard). Starts so
--- without autoconnect; /shelve sets it
---@field phase 'idle'|'resolving_secrets'|'connecting'|'registering'|'connected'|'closing'
---@field attempt integer increments per connect attempt
---@field conn integer|nil resource id of the connection, nil when idle
---@field since number clock when phase last changed
---@field liveness number|nil clock of the last inbound message
---@field backoff number seconds, next reconnect delay before jitter
---@field reconnect_timer integer|nil resource id while a reconnect is scheduled
---@field reconnect_at number|nil when the scheduled reconnect is due
---@field restart_pending boolean|nil the connection settings in cfg differ from
--- attempt_cfg's; /reconnect applies them. Worked out when cfg changes
---@field lag number|nil seconds, from the last PING we sent and its PONG
---@field lag_token string|nil the PING argument awaiting its PONG
---@field lag_sent number|nil when lag_token was sent
---@field irc hub.Irc|nil protocol model (net/irc.lua), nil when idle
---@field established table<integer, snowcone.LayerInfo> of the current attempt, by layer
---@field pins table<integer, string> the keys the current attempt's TLS
--- layers must present, by layer: pins in lower case, NAME:HEX (lib/pin.lua)
---@field transport string|nil description of the current connection's layers
---@field step string|nil what a connecting network is doing now
---@field registered_at number|nil clock when registration finished
---@field intent hub.Intent what any connection should become (net/intent.lua)
---@field close_timer integer|nil resource id while waiting for the server to
--- close after QUIT
---@field closed hub.CloseReason|nil why the last connection ended, until one
--- registers or the network is shelved
---@field console hub.OrderedMap recent raw messages, both directions
---@field sendq hub.SendQueue|nil lines held back by the rate limit (net/send.lua)

--- An inbound message, as handlers and events see it.
---@class hub.Message: snowcone.Message
---@field time string HH:MM:SS, from the server-time tag when present
---@field timestamp number clock.now() on arrival
---@field nick string|nil from a nick!user@host source
---@field user string|nil
---@field host string|nil
---@field channels string[]|nil channels a QUIT or NICK affected (net/handlers.lua)
---@field delivery {state: 'queued'|'sent'|'dropped', delay: number|nil}|nil
--- of a sent message held by the rate limit (net/send.lua)
---@field receipt 'awaiting'|'received'|'rejected'|'unknown'|nil of our labeled chat
--- line in a buffer, by the server's reply (features/chat)
---@field rejection string|nil the error text when rejected
---@field topic_before {topic: string|nil, who: string|nil, time: number|nil}|nil
--- of a TOPIC, the channel's topic before it and who set it when, as far
--- as we knew: nil fields when we never learned them (net/handlers.lua)
---@field snote string|false|nil the text of a server notice without its
--- header, or false for another message; nil until recorded on arrival
--- (net/snote)
---@field statusmsg string|nil of a PRIVMSG or NOTICE, the STATUSMSG prefix
--- its target had, the members it went to (features/chat)
---@field context '>'|'<'|nil of a private PRIVMSG or NOTICE shown in the
--- channel its channel-context tag names: '>' to us, '<' from us
--- (features/chat)
---@field peer string|nil of a private message in the chat inbox, its
--- sender by their current nick: the buffer it moves to when one opens
--- (features/chat)
---@field mention true|nil of a line in a chat buffer whose text matched
--- the mention settings when it arrived; not every private message to us,
--- though each is a mention of its buffer (features/chat)
---@field history true|nil of a line in a chat buffer that came from chat
--- history rather than live, so what it says of its sender then isn't known
--- (features/chat)
---@field member_modes table<string, true>|nil of a message a user sent to a
--- channel (PRIVMSG, NOTICE, TOPIC, KICK, MODE, PART), the sender's prefix
--- modes there just before it took effect (net/handlers.lua); of our own
--- chat line, ours when sent (features/chat). Nil from a non-member, and
--- on history, which the model doesn't see

M.console_size = 1000
M.ping_after = 30          -- seconds of silence before PING
M.timeout_after = 60       -- seconds of silence before closing
M.connect_timeout = 60     -- seconds to wait for CON
M.stable_after = 60        -- registered this long resets the backoff
M.lag_every = 60           -- seconds between lag measurements
M.quit_grace_ms = 5000     -- wait for the server to close after QUIT

function M.init_state(S)
    S.nets = S.nets or {}
end


local function nets()
    return HUB.state.nets
end

-- Forget a network's sessions, so that the next connection is like the
-- first: its console, the session a connection would restore, how the
-- last one went, and (through net.discarded) every feature's state. For
-- an idle network that is shelved or removed. The attempt count stays,
-- as stale timers are told apart by it.
---@param removed boolean|nil the record goes next
local function discard(rec, removed)
    OrderedMap.reset(rec.console)
    rec.intent = intent.new()
    rec.backoff = rec.cfg.reconnect.min_delay
    rec.closed = nil
    rec.lag = nil
    rec.liveness = nil
    rec.reconnect_at = nil
    bus.emit('net.discarded', {net = rec.id, removed = removed or nil})
end

-- Drop a network's record once it is removed and idle
local function remove_record(id)
    discard(nets()[id], true)
    nets()[id] = nil
    bus.emit('net.removed', {net = id})
end

---@return hub.Network
local function get(id)
    local rec = nets()[id]
    if rec == nil then
        error('no such network: ' .. tostring(id), 3)
    end
    return rec
end

--- Ids of all networks: in configuration order, then the rest by id: those
--- plugins supply, and records the configuration no longer lists (still
--- closing).
function M.ids()
    local ids, seen = {}, {}
    local cfg = HUB.state.config
    for _, net in ipairs(cfg and cfg.networks or {}) do
        if nets()[net.id] then
            table.insert(ids, net.id)
            seen[net.id] = true
        end
    end
    local rest = {}
    for id in pairs(nets()) do
        if not seen[id] then table.insert(rest, id) end
    end
    table.sort(rest)
    table.move(rest, 1, #rest, #ids + 1, ids)
    return ids
end

--- A network has the feature enabled in its configuration.
---@param net string network id
---@param feature string
---@return boolean
function M.enabled(net, feature)
    local rec = nets()[net]
    return rec ~= nil and rec.cfg.features[feature] == true
end

--- The protocol model of a network's connection once it is registered,
--- and so can send what a user asks for; nil before, and while it is down.
---@param net string network id
---@return hub.Irc|nil
function M.connected(net)
    local rec = nets()[net]
    return rec and rec.phase == 'connected' and rec.irc or nil
end

--- The network's servers file (runtime/config.lua), or its defaults.
---@param net string network id
---@return table|nil # nil for an unknown network
function M.servers(net)
    local rec = nets()[net]
    return rec and rec.cfg.servers
end

---@param id string
---@param phase string
---@param closed hub.CloseReason|nil why, when the phase is idle after a connection
function M.set_phase(id, phase, closed)
    local rec = get(id)
    local prev = rec.phase
    rec.phase = phase
    rec.since = clock.now()
    if phase == 'connected' then
        rec.closed = nil
    end
    bus.emit('net.state', {
        net = id, phase = phase, prev = prev,
        reason = closed and closed.text, kind = closed and closed.kind,
    })
    dispatch.dirty()
end

local function cancel_timer(rec, field)
    if rec[field] then
        timer.cancel(rec[field])
        rec[field] = nil
    end
end

-- The transport is snowcone.connect unless a test injected another
local function transport_connect(...)
    local transport = HUB.boot.transport
    if transport then
        return transport.connect(...)
    end
    return snowcone.connect(...)
end
M.transport_connect = transport_connect

-- Layers =============================================================

-- Resolve the secrets in the configured layers and build the list that
-- snowcone.connect takes, ending with the WebSocket if there is one.
-- Raises on failure.
local function build_layers(t, configured, websocket)
    local layers = {}
    for _, layer in ipairs(configured) do
        if layer.type == 'tls' then
            local password = secrets.resolve(t, layer.client_password)
            -- PEM text, replaced by what it parses to
            ---@type string|myopenssl.X509|nil
            local cert = secrets.resolve(t, layer.client_cert)
            local store = secrets.key_store(layer.client_key)
            ---@type string|myopenssl.Pkey|nil
            local key = store or secrets.resolve(t, layer.client_key) or cert --[[@as string|nil]]

            if cert then
                local ok, x509 = pcall(myopenssl.read_x509, cert)
                if not ok then error('Parse client cert failed: ' .. tostring(x509), 0) end
                cert = x509
            end

            if key then
                local ok, pkey
                if store then
                    ok, pkey = pcall(myopenssl.pkey_from_store, key, true, password)
                else
                    ok, pkey = pcall(myopenssl.read_pem, key, true, password)
                end
                if not ok then error('Load client key failed: ' .. tostring(pkey), 0) end
                key = pkey
            end

            table.insert(layers, {
                type = 'tls',
                client_key = key,
                client_cert = cert,
                verify = layer.verify_host,
                sni = layer.sni_host,
                alpn = layer.alpn,
            })
        elseif layer.type == 'socks4' then
            table.insert(layers, {
                type = 'socks4',
                host = layer.host,
                port = layer.port,
                resolve = layer.resolve,
            })
        elseif layer.type == 'socks5' or layer.type == 'http' then
            local password = secrets.resolve(t, layer.password)
            -- RFC 1929 has no empty password; config_schema checks literal ones
            if layer.type == 'socks5' and password == '' then
                error('socks5 password must not be empty', 0)
            end
            table.insert(layers, {
                type = layer.type,
                host = layer.host,
                port = layer.port,
                username = layer.username,
                password = password,
                resolve = layer.resolve,
            })
        else
            error('bad layer type: ' .. tostring(layer.type), 0)
        end
    end
    if websocket then
        table.insert(layers, {
            type = 'websocket',
            host = websocket.host,
            path = websocket.path,
            origin = websocket.origin,
            subprotocols = websocket.subprotocols,
        })
    end
    return layers
end

-- Closing ============================================================

local function schedule_reconnect(rec)
    -- every network was told to close, for quitting or shutdown
    if HUB.nets_closing then return end
    local r = rec.cfg.reconnect
    local delay = rec.backoff * (1 + 0.25 * math.random())
    rec.reconnect_timer = timer.start('net', math.floor(delay * 1000), 'net.reconnect', rec.id, rec.attempt)
    rec.reconnect_at = clock.now() + delay
    rec.backoff = math.min(rec.backoff * 2, r.max_delay)
    log.add_net(rec.id, 'irc', 'reconnecting in %.1f s', delay)
end

--- Why a connection ended, which decides what happens next:
---
---   local    we ended it (/disconnect, /reconnect, QUIT, shutdown): no
---            reconnect of its own
---   config   a problem in the configuration (give_up): no reconnect, and
---            the network stays down, unless a reload has changed its
---            connection settings since the attempt started
---   banned   the server refused us with 465: reconnect after the longest
---            delay, as a ban won't lift soon
---   timeout, stream, server
---            reconnect with backoff
---@class hub.CloseReason
---@field kind 'local'|'config'|'banned'|'timeout'|'stream'|'server'
---@field text string as logged
---@field at number clock when it ended

-- Kinds that never reconnect by themselves
local final_kinds <const> = {['local'] = true, config = true}

--- End the current attempt: close the connection, cancel the network's
--- tasks, and reconnect if that is still the target and the kind allows.
---@param id string
---@param kind string a hub.CloseReason kind
---@param text string
function M.finish(id, kind, text)
    local rec = get(id)
    if rec.phase == 'idle' then return end
    -- the configuration at fault may have been replaced since the attempt
    -- started; then the new one gets its try
    local replaced = kind == 'config' and rec.restart_pending
    if kind == 'config' and rec.target == 'connected' and not replaced then
        rec.target = 'idle'
    end

    if rec.conn then
        resources.close(rec.conn)
        rec.conn = nil
    end
    send.drop(rec)
    cancel_timer(rec, 'close_timer')
    task.cancel_net(id)

    local registered_for = rec.registered_at and clock.now() - rec.registered_at
    rec.irc = nil
    rec.attempt_cfg = nil
    rec.restart_pending = false
    rec.step = nil
    rec.registered_at = nil
    rec.lag_token = nil

    local closed = {kind = kind, text = text, at = clock.now()}
    rec.closed = closed
    M.set_phase(id, 'idle', closed)
    log.add_net(id, 'irc', 'disconnected: %s', text)
    bus.emit('net.closed', {net = id, reason = text, kind = kind})

    if registered_for and registered_for >= M.stable_after then
        rec.backoff = rec.cfg.reconnect.min_delay
    end
    if kind == 'banned' then
        rec.backoff = rec.cfg.reconnect.max_delay
    end

    if rec.target == 'removed' then
        remove_record(id)
    elseif rec.shelved then
        discard(rec)
    elseif rec.target == 'connected' and (replaced or not final_kinds[kind]) then
        schedule_reconnect(rec)
    end
end

--- End the current attempt for a problem in the configuration, and stay
--- disconnected: it won't fix itself. If a reload has changed the
--- connection settings since the attempt started, those are tried next.
---@param id string
---@param text string
function M.give_up(id, text)
    M.finish(id, 'config', text)
end

-- A connect attempt failed before there was a connection
local function failed(id, attempt, kind, text)
    local rec = nets()[id]
    if rec == nil or rec.attempt ~= attempt then return end
    M.finish(id, kind, text)
end

-- Connecting =========================================================

local function connect_body(t, attempt)
    local id = t.net
    local rec = nets()[id]
    local cfg = rec.attempt_cfg
    ---@cast cfg -nil M.connect set it

    local pins = {}
    for i, layer in ipairs(cfg.layers) do
        if layer.type == 'tls' and layer.pin then
            local name, value = pin_lib.parse(layer.pin)
            pins[i] = name .. ':' .. value
        end
    end
    rec.pins = pins

    local ok, layers = task.pcall(build_layers, t, cfg.layers, cfg.websocket)
    if not ok then
        return failed(id, attempt, 'config', layers)
    end

    -- registration's secrets too, so no prompt or command holds an open,
    -- unregistered connection while the server's timeout runs
    local needed = {cfg.registration.password or false}
    if cfg.sasl and cfg.sasl.automatic then
        for _, credential in ipairs(config.automatic_credentials(cfg.sasl)) do
            table.insert(needed, credential.password or false)
            if not secrets.key_store(credential.key) then
                table.insert(needed, credential.key or false)
            end
        end
    end
    secrets.prepare(t, needed)

    -- a plain copy: the native connect reads the table raw
    local configured = cfg.socket
    local socket = {type = configured.type, host = configured.host, port = configured.port,
                    path = configured.path}

    local cb = dispatch.trampoline('net.on_event', id, attempt)
    local called, conn = pcall(transport_connect, socket, layers, cb)
    if not called then
        -- bad arguments raise; treat that like any other configuration error.
        -- Other failures come later, as an END event.
        return failed(id, attempt, 'config', 'failed to connect: ' .. tostring(conn))
    end

    rec.conn = resources.add('connection', 'net:' .. id, conn, 'close')
    rec.irc = irc_model.new()
    rec.liveness = clock.now()
    M.set_phase(id, 'connecting')
    log.add_net(id, 'irc', 'connecting to %s', socket.path or socket.host .. ':' .. socket.port)

    -- this task registers, with the secrets it holds; it ends with the attempt
    t:wait_event('net.connected', function(ev) return ev.net == id end)
    registration(t)
end

--- Connect a network and keep it connected: an idle one starts now, and
--- one on its way down comes back.
function M.connect(id)
    local rec = get(id)
    rec.shelved = false
    if rec.phase ~= 'idle' then
        rec.target = 'connected'
        return
    end
    cancel_timer(rec, 'reconnect_timer')
    rec.target = 'connected'
    rec.attempt = rec.attempt + 1
    rec.attempt_cfg = rec.cfg
    rec.established = {}
    rec.transport = nil
    rec.restart_pending = false
    M.set_phase(id, 'resolving_secrets')
    task.spawn('connect', {net = id, owner = 'net'}, connect_body, rec.attempt)
end

--- Disconnect and stay disconnected. A registered connection gets a QUIT,
--- ahead of anything the rate limit held back (which is dropped), and a
--- few seconds for the server to close it.
function M.disconnect(id, quit_msg)
    local rec = get(id)
    if rec.target ~= 'removed' then
        rec.target = 'idle'
    end
    cancel_timer(rec, 'reconnect_timer')

    if rec.phase == 'connected' then
        local ok, err = pcall(send.send_last, id, 'QUIT', quit_msg or rec.cfg.quit_message
            or cschema.network.fields.quit_message.default)
        if ok then
            M.set_phase(id, 'closing')
            rec.close_timer = timer.start('net', M.quit_grace_ms, 'net.force_close', id, rec.attempt)
            return
        end
        log.add_net(id, 'irc', 'QUIT not sent: %s', err)
    end

    if rec.phase ~= 'idle' and rec.phase ~= 'closing' then
        M.finish(id, 'local', 'disconnected')
    elseif rec.phase == 'idle' and rec.target == 'removed' then
        remove_record(id)
    end
end

--- Disconnect, as M.disconnect, and set the network aside until it is
--- connected again. Once the connection is gone its state is discarded:
--- buffers, console, and the channels and nick a connection would
--- restore. /disconnect keeps them.
function M.shelve(id, quit_msg)
    local rec = get(id)
    rec.shelved = true
    if rec.phase == 'idle' and rec.target ~= 'removed' then
        M.disconnect(id)
        discard(rec)
    else
        -- M.finish discards, now or when the server closes
        M.disconnect(id, quit_msg)
    end
    bus.emit('net.shelved', {net = id})
end

--- Drop the current connection, if any, and connect again now.
function M.reconnect(id)
    local rec = get(id)
    rec.target = 'connected'
    if rec.phase ~= 'idle' then
        M.finish(id, 'local', 'reconnecting')
    end
    M.connect(id)
end

--- End every network now, without QUIT and without reconnecting, for
--- shutdown. Afterwards no network holds a connection or a timer.
function M.abandon_all()
    HUB.nets_closing = true
    for _, id in ipairs(M.ids()) do
        local rec = nets()[id]
        if rec.target ~= 'removed' then
            rec.target = 'idle'
        end
        cancel_timer(rec, 'reconnect_timer')
        M.finish(id, 'local', 'shutdown')
    end
end

--- Number of networks with a connection or a connection attempt.
function M.live_count()
    local n = 0
    for _, rec in pairs(nets()) do
        if rec.phase ~= 'idle' then n = n + 1 end
    end
    return n
end

--- Disconnect every network, for quitting. None reconnects after.
function M.quit_all(quit_msg)
    HUB.nets_closing = true
    for _, id in ipairs(M.ids()) do
        local rec = nets()[id]
        if rec then
            M.disconnect(id, quit_msg)
        end
    end
end

-- Connection events ==================================================

local events = {}

-- Give up if layer i has a pin that the key it got doesn't match; no
-- certificate counts as a mismatch. Returns true when it gave up.
local function check_pin(rec, i)
    local pin = rec.pins[i]
    if not pin then return false end
    local info = rec.established[i]
    local key = info and info.server_cert and pin_lib.like(pin_lib.spki(info.server_cert), pin)
    if key == pin then return false end
    -- like any configuration problem, retrying won't fix it
    M.give_up(rec.id, string.format('layers[%d]: TLS key %s does not match pin',
        i, key or '(unknown)'))
    return true
end

local transport_text <const> = {
    tcp = function(info) return 'tcp=' .. info.endpoint end,
    sctp = function(info) return 'sctp=' .. info.endpoint end,
    ['local'] = function() return 'local' end,
    tls = function() return 'tls' end,
    socks4 = function(info) return 'socks4=' .. info.endpoint end,
    socks5 = function(info) return 'socks5=' .. info.endpoint end,
    http = function() return 'http' end,
    websocket = function(info) return 'ws=' .. (info.subprotocol or 'none') end,
}

-- The established layers on one line, for /session
local function describe_transport(established)
    local words = {}
    for i = 0, #established do
        local info = established[i]
        if info then
            local describe = transport_text[info.type]
            table.insert(words, describe and describe(info) or info.type)
            -- a proxy layer's host, when it was resolved here
            if info.target then table.insert(words, 'target=' .. info.target) end
        end
    end
    return table.concat(words, ' ')
end

-- Pins are checked as each layer is established: closing here keeps the
-- next layer from sending anything, such as a proxy's password.
function events.PROGRESS(rec, step, text, info)
    if step == 'start' then
        rec.step = text
        dispatch.dirty()
        return
    end
    rec.established[info.layer] = info
    if check_pin(rec, info.layer) then return end
    log.add_net(rec.id, 'irc', '%s', text)
end

function events.CON(rec)
    rec.step = nil
    -- Again, so a lost PROGRESS can't skip a pin
    for i in pairs(rec.pins) do
        if check_pin(rec, i) then return end
    end
    rec.transport = describe_transport(rec.established)

    M.set_phase(rec.id, 'registering')
    bus.emit('net.connected', {net = rec.id, transport = rec.transport})
end

-- Commands whose source is always a user
local user_commands <const> = {
    JOIN = true, PART = true, NICK = true, QUIT = true, AWAY = true,
    ACCOUNT = true, CHGHOST = true, SETNAME = true,
}

function events.MSG(rec, msg, flush)
    if flush then
        pace.hold()
    else
        dispatch.defer_draw()
    end

    -- an ISUPPORT token the model reads with a malformed value ends the
    -- session, as a malformed line does
    if msg.command == N.RPL_ISUPPORT then
        for _, token in ipairs(irc_model.isupport_tokens(msg)) do
            local err = irc_model.isupport_error(token[1], token[2])
            if err then
                M.finish(rec.id, 'stream', err)
                return
            end
        end
    end
    -- and so does a batch that doesn't nest or close as it opened
    local wrong = rec.irc and batch.check(rec.irc, msg)
    if wrong then
        M.finish(rec.id, 'stream', wrong)
        return
    end

    msg.time = os.date('!%H:%M:%S', irc_model.message_time(msg)) --[[@as string]]
    msg.timestamp = clock.now()

    local source = msg.source
    if source then
        msg.nick, msg.user, msg.host = source:match '^([^!]*)!([^@]*)@(.*)$'
        -- only a user sends these, so a bare source is a nick
        if not msg.nick and user_commands[msg.command] and irc_model.bare_source(source) then
            msg.nick = source
        end
    end

    local id = rec.id
    local irc = rec.irc
    send.record(rec, msg)
    rec.liveness = msg.timestamp
    dispatch.dirty()

    -- BATCH lines are always handled, so nested batches open and close;
    -- replayed messages stop here and reach only irc.batch (net/batch.lua)
    local open = batch.collect(irc, msg)
    local closed
    if msg.command == 'BATCH' then
        closed = batch.BATCH(id, irc, msg)
    elseif open and open.replay then
        return
    else
        -- not from a replay above: history shows the masks of back then
        irc_model.note_userhost(irc, msg)
        local h = handlers.for_ircd(id)[msg.command]
        if h then
            local ok, err = xpcall(h, traceback, rec, irc, msg)
            if not ok then
                dispatch.report('irc handler ' .. tostring(msg.command), err)
            end
        end
    end

    -- the handler may have ended the connection
    if nets()[id] ~= rec or rec.irc ~= irc then return end
    if open and open.replay then return end

    -- before tasks and features see it, which may ask
    local ok, err = xpcall(snote.record, traceback, id, msg)
    if not ok then
        ---@cast err string the traceback, not snote.record's result
        dispatch.report('server notice', err)
    end

    task.deliver_irc(id, msg)
    -- a labeled reply is one message (ACK when empty) or a batch; a label
    -- inside a labeled batch belongs to the batch's reply
    if closed then
        if closed.label then
            task.deliver_reply(id, closed.label, closed.messages)
        end
    elseif msg.tags.label and msg.command ~= 'BATCH' and not (open and open.label) then
        task.deliver_reply(id, msg.tags.label, {msg})
    end
    bus.emit('irc.message', {net = id, msg = msg})
end

-- After a QUIT the reason is ours; otherwise a ban (465), then the
-- server's ERROR, when it gave one, say why better than the stream does
function events.END(rec, err)
    local irc = rec.irc
    if rec.phase == 'closing' then
        M.finish(rec.id, 'local', 'quit')
    elseif irc and irc.banned then
        M.finish(rec.id, 'banned', 'banned: ' .. irc.banned)
    elseif irc and irc.error then
        M.finish(rec.id, 'server', 'server: ' .. irc.error)
    else
        M.finish(rec.id, 'stream', err or 'end of stream')
    end
end

local function on_event(id, attempt, ev, ...)
    if dispatch.is_shut_down() then return end
    local rec = nets()[id]
    if rec == nil or rec.attempt ~= attempt or rec.conn == nil then
        return -- stale: from an attempt that already ended
    end
    if ev ~= 'PROGRESS' and ev ~= 'CON' then
        return events[ev](rec, ...)
    end
    -- these check pins, so a failure ends the connection
    local ok, err = xpcall(events[ev], traceback, rec, ...)
    if not ok then
        if nets()[id] == rec and rec.attempt == attempt then
            M.finish(id, 'stream', 'internal error while connecting')
        end
        dispatch.report('connection event ' .. ev, err)
    end
end

-- Liveness ===========================================================

-- Send a PING whose PONG measures lag; one at a time, and only when
-- it would go at once, so time in the send queue isn't counted as lag
local function lag_ping(id, rec, now)
    if not send.ready(id) then return end
    local token = string.format('%d', math.floor(now * 1000))
    if pcall(send.send, id, 'PING', token) then
        rec.lag_token = token
        rec.lag_sent = now
    end
end

--- Check every connection: PING a registered connection that has been
--- quiet for a while or not measured lately, close one that stays silent,
--- and time out connecting.
function M.check_liveness(now)
    for _, id in ipairs(M.ids()) do
        local rec = nets()[id]
        if rec and rec.conn then
            local phase = rec.phase
            if phase == 'connecting' then
                if now - rec.since >= M.connect_timeout then
                    M.finish(id, 'timeout',
                        rec.step and 'connect timeout: ' .. rec.step or 'connect timeout')
                end
            elseif phase == 'registering' or phase == 'connected' then
                local silent = now - rec.liveness
                if silent >= M.timeout_after then
                    M.finish(id, 'timeout', 'ping timeout')
                elseif phase == 'connected' then
                    -- a PING that got no answer stops counting after a while
                    if rec.lag_token and now - rec.lag_sent >= M.lag_every then
                        rec.lag_token = nil
                    end
                    if not rec.lag_token
                    and (silent >= M.ping_after or not rec.lag_sent
                        or now - rec.lag_sent >= M.lag_every) then
                        lag_ping(id, rec, now)
                    end
                end
            end
        end
    end
end

-- Configuration ======================================================

local function new_record(net)
    return {
        id = net.id,
        cfg = net,
        target = net.autoconnect and 'connected' or 'idle',
        shelved = not net.autoconnect,
        phase = 'idle',
        attempt = 0,
        established = {},
        pins = {},
        since = clock.now(),
        backoff = net.reconnect.min_delay,
        restart_pending = false,
        console = OrderedMap.new(M.console_size),
        intent = intent.new(),
    }
end

-- Settings that only take effect on a new connection
local restart_keys <const> = {'socket', 'layers', 'websocket', 'identity', 'registration', 'sasl'}

-- Whether two configurations of a network differ in those settings
local function needs_restart(a, b)
    for _, key in ipairs(restart_keys) do
        if not tablex.deepcompare(a[key], b[key]) then return true end
    end
    return false
end

-- Apply a network's new configuration. Features, mention, reconnect and
-- oper settings are read from rec.cfg when used, so they apply at once
-- (but see oper_up in net/registration.lua);
-- connection settings are read from rec.attempt_cfg, so they wait for the
-- next connection.
local function update_record(rec, net)
    local old = rec.cfg
    if rec.phase ~= 'idle' then
        -- none on a connection from before a reload of older code
        rec.attempt_cfg = rec.attempt_cfg or old
        rec.restart_pending = needs_restart(rec.attempt_cfg, net)
    end
    if old.identity.nick ~= net.identity.nick then
        intent.of(rec).nick = nil -- the configured nick replaces a /nick
    end
    rec.cfg = net
    rec.backoff = math.max(net.reconnect.min_delay, math.min(rec.backoff, net.reconnect.max_delay))
    if rec.target == 'removed' then
        rec.target = net.autoconnect and 'connected' or 'idle'
    end
end

--- Bring network records in line with the active configuration, and
--- connect networks that should be and aren't. Networks plugins supply
--- are theirs to keep (M.supply), unless the configuration now lists one
--- of the same id, which takes it.
function M.apply_config(cfg)
    local wanted = {}
    for _, net in ipairs(cfg.networks) do
        wanted[net.id] = true
        local rec = nets()[net.id]
        if rec == nil then
            nets()[net.id] = new_record(net)
        else
            rec.owner, rec.declared = nil, nil
            update_record(rec, net)
        end
    end

    for _, id in ipairs(M.ids()) do
        if not wanted[id] and nets()[id].owner == nil then
            local rec = nets()[id]
            rec.target = 'removed'
            M.disconnect(id)
        end
    end

    for _, id in ipairs(M.ids()) do
        local rec = nets()[id]
        if rec.target == 'connected' and rec.phase == 'idle' and not rec.reconnect_timer then
            M.connect(id)
        end
    end
end

-- Networks plugins supply ===========================================
--
-- A plugin supplies a network (features/plugins, api.add_network) with an
-- entry checked as the configuration's are. The record is the plugin's:
-- the configuration leaves it alone, and a reload keeps it, connection and
-- all, while the plugin supplies it again as it starts; once plugins have
-- started, those not supplied again go (M.sweep_supplied).

-- Disconnect a supplied network for good; its record goes once idle
local function withdraw(id)
    nets()[id].target = 'removed'
    M.disconnect(id)
end

--- Add or update a network a plugin supplies, for the generation gen, and
--- connect it if it should be. An id the configuration or another plugin
--- has is refused, as a failure.
---@param owner string the plugin's resource owner
---@param net table checked and normalized (config.check_network)
---@param gen integer
function M.supply(owner, net, gen)
    local id = net.id
    local rec = nets()[id]
    if rec == nil then
        rec = new_record(net)
        nets()[id] = rec
    elseif rec.owner ~= owner then
        fail.raise(string.format('network %s is %s', id,
            rec.owner and 'supplied by ' .. rec.owner or 'in the configuration'))
    else
        update_record(rec, net)
    end
    rec.owner, rec.declared = owner, gen
    if rec.target == 'connected' and rec.phase == 'idle' and not rec.reconnect_timer then
        M.connect(id)
    end
    bus.emit('net.configured', {net = id})
end

--- Remove a network a plugin supplied: it disconnects, and goes once idle.
---@param id string
function M.withdraw(id)
    withdraw(id)
end

--- Remove the supplied networks that no plugin of the generation gen has
--- supplied: their plugin is gone, failed, or no longer supplies them.
---@param gen integer
function M.sweep_supplied(gen)
    for _, id in ipairs(M.ids()) do
        local rec = nets()[id]
        if rec.owner and rec.declared ~= gen and rec.target ~= 'removed' then
            withdraw(id)
        end
    end
end

-- Module interface ===================================================

function M.subscribe(sub)
    sub.on('clock.tick', function(ev)
        M.check_liveness(ev.now)
    end)
end

M.routes = {
    ['net.on_event'] = on_event,
    ['net.reconnect'] = function(id, attempt)
        local rec = nets()[id]
        if rec == nil then return end
        rec.reconnect_timer = nil
        if rec.attempt == attempt and rec.phase == 'idle' and rec.target == 'connected' then
            M.connect(id)
        end
    end,
    ['net.force_close'] = function(id, attempt)
        local rec = nets()[id]
        if rec and rec.attempt == attempt and rec.phase == 'closing' then
            rec.close_timer = nil
            M.finish(id, 'local', 'quit timeout')
        end
    end,
    ['net.check_liveness'] = M.check_liveness,
    ['net.connect'] = M.connect,
    ['net.disconnect'] = M.disconnect,
}

return M
