-- Plugins.
--
-- `[plugins] modules` names files in `[plugins] directory` (default:
-- plugins/ in the configuration directory). A plugin file returns a
-- function, called with the api below.
--
-- Plugins start once their generation is current, after the previous
-- generation's plugins are stopped, so a plugin never acts while its
-- generation might still fail to load. Subscriptions, commands and views
-- belong to the generation; the resources and tasks a plugin started are
-- closed when the next generation starts its plugins. A plugin error goes
-- to the status view with its name and never breaks the client.
--
-- api:
--   api.name, api.state (persistent: state.features.plugins[name])
--   api.on(topic, fn)                subscribe to an event
--   api.command{name, spec, fn, help, usage, net, complete, exists, manual}
--             a command: fn(ctx, ...) as for built-in commands, spec ''
--             unless given; usage such as 'nick [count]'; net = true makes
--             it act on a network (ctx.net, /x@net); complete(ctx, before,
--             seed, words) gives Tab's candidates for an argument, as a
--             built-in's complete, words the words before it, those not
--             starting with seed left out; exists(ctx, i, word, earlier)
--             whether word i names something there is, the input line
--             showing it red when not; manual is what /help NAME says
--             past the help line (hub.CommandManual, app.lua)
--   api.view(id, {title, render, keys, keypress, status, modes,
--                 terminal_title, scope, document, filter})
--   api.show_view(id)                show a view, the plugin's or another
--   api.detail(kind, {title, render, keys, keypress, modes, wide, filter})
--   api.open_detail(kind, net, data) show something in the detail pane
--   api.filter(ctx) -> match, or nil without a filter: match(text) tells
--             whether the filter of the view or kind being drawn, one with
--             `filter` set, shows a row of that text
--   command fns return their reply: nil, a string, or a list of strings,
--   logged under the plugin's name
--   api.matcher(spec) -> match: match(text) gives the list of arguments
--                                    text makes for spec, as api.command
--                                    parses a command's, or nil when it
--                                    doesn't fit
--   api.fail(message)                raise a failure: what the user asked
--                                    can't be done; a command or a task
--                                    shows it as one line, not as an error
--                                    (lib/fail)
--   api.try(fn, ...) -> true, ... or false, message: fn's results, or a
--                                    failure's message; errors pass through
--   api.send(net, cmd, ...)  api.log(fmt, ...)
--   api.notify(key, text) -> whether a notification stands for key: a
--             desktop or terminal one, as for a mention, while the
--             terminal is unfocused; one for each key until dismissed,
--             kept across reloads
--   api.dismiss(key)                 withdraw it; without a key, all the
--                                    plugin's
--   api.task(name, fn, ...)          a task, fn(t, ...)
--   api.net_task(net, name, fn, ...) a task on a network: t:send, t:request
--                                    and t:wait_irc use it, and it ends
--                                    with the connection
--   api.timer(ms, fn) -> id, api.cancel_timer(id)
--   api.httpd(host, service, handler) -> resource id; handler(method,
--             target, body, headers) returns status, body, headers (no
--             status is a 500); on a failure it is called (nil, what,
--             message)
--   api.connect(socket, layers, handler) -> conn: a connection as
--             snowcone.connect makes one, handler(event, ...) getting its
--             events; conn:send(cmd, ...) as api.send, conn:close(). A
--             reload closes it without calling the handler.
--   api.networks() -> ids
--   api.net(net) -> a snapshot of a network, or nil for an unknown one:
--             {id, plugin, ircd, phase, registered, nick, oper,
--             casemapping, isupport, features}, copies throughout
--   api.servers(net) -> a copy of a network's servers file, or nil for
--             an unknown network
--   api.add_network(entry)           supply a network, its entry as
--                                    [[networks]] holds one; again to change
--                                    it, and again on each start to keep it
--   api.remove_network(id)           remove a network the plugin supplied
--   api.network_entry(net) -> a copy of a network's entry, as
--             api.add_network takes one: to supply one made from it
--   api.fold(net, name) -> name folded with the network's casemapping
--   api.is_channel(net, name) -> whether a name is a channel's, by
--             CHANTYPES
--   api.split_target(net, target) -> prefix, name: a message target's
--             STATUSMSG prefix (nil without one) and the channel or nick
--   api.settings(fields) -> the plugin's settings, checked against a
--             schema of its fields (lib/schema's vocabulary; {secret =
--             true} is a secret), defaults filled in; a setting that
--             doesn't fit is a failure, which stops the plugin
--   api.secret(t, value) -> a secret from api.settings resolved in task
--             t, nil for nil; one that doesn't resolve is a failure naming
--             its setting
--   api.scrub(text) -> text from the network made safe to draw
--   api.path(ext) -> <directory>/<name>.<ext>, for the plugin's own files
--   api.load() -> the value last saved, or nil; api.save(value) writes it
--             to <name>.dat (as Lua, see lib/luadata), so it survives
--             restarts

local bindings  <const> = require 'hub.lib.bindings'
local clock     <const> = require 'hub.runtime.clock'
local file      <const> = require 'pl.file'
local files     <const> = require 'hub.runtime.files'
local httpd     <const> = require 'hub.runtime.httpd'
local path      <const> = require 'pl.path'
local config    <const> = require 'hub.runtime.config'
local casemap   <const> = require 'hub.lib.casemap'
local cschema   <const> = require 'hub.runtime.config_schema'
local irc_model <const> = require 'hub.net.irc'
local schema    <const> = require 'hub.lib.schema'
local scrub     <const> = require 'hub.lib.scrub'
local secrets   <const> = require 'hub.runtime.secrets'
local tablex    <const> = require 'pl.tablex'
local dispatch  <const> = require 'hub.runtime.dispatch'
local fail      <const> = require 'hub.lib.fail'
local log       <const> = require 'hub.runtime.log'
local luadata   <const> = require 'hub.lib.luadata'
local matching  <const> = require 'hub.lib.matching'
local manager   <const> = require 'hub.net.manager'
local manual_problem <const> = require 'hub.lib.command_manual'
local notify    <const> = require 'hub.features.notify'
local mkcommand <const> = require 'hub.lib.mkcommand'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local resources <const> = require 'hub.runtime.resources'
local send      <const> = require 'hub.net.send'
local task      <const> = require 'hub.runtime.task'
local timer     <const> = require 'hub.runtime.timer'
local traceback <const> = require 'hub.lib.traceback'
-- lib/usage, named apart from api.command's usage
local usage_of  <const> = require 'hub.lib.usage'

local M = {}

M.name = 'plugins'

function M.init_state(S)
    S.features.plugins = S.features.plugins or {}
end

--- A plugin of this generation, as /plugins shows it.
---@class hub.PluginEntry
---@field name string
---@field file string the file it loads from
---@field error string|nil why it failed to load or start
---@field failure true|nil the error is a failure (lib/fail), the user's
--- to fix, such as a setting api.settings refused: not counted as one
---@field views string[] the ids of the views it added
---@field details string[] the detail kinds it added
---@field listeners {id: integer, host: string, service: string}[] its
--- HTTP listeners, by resource id, whether or not still open
---@field started number clock.now() when this generation loaded it
---@field errors_before integer its errors counted before then

-- Loaded plugins of this generation, in load order
---@type hub.PluginEntry[]
local loaded = {}
M.loaded = loaded

-- Callbacks of this generation's plugins, by id, for timers, listeners
-- and connections. Ids start again with each generation, so a native
-- callback also carries the id of the generation it was made in, which is
-- current while its plugins run: a connection closed by a reload may
-- still call back.
local callbacks = {}
local next_callback = 0

-- The callback of each timer that hasn't fired, by the timer's id
local timer_callbacks = {}

---@param name string
---@return string
local function owner(name)
    return 'plugin:' .. name
end

local function report(name, what, err)
    log.error('plugin ' .. name .. ' ' .. what, err)
end

local function guard(name, what, f, ...)
    local ok, err = xpcall(f, traceback, ...)
    if not ok then report(name, what, err) end
    return ok, err
end

-- add(...) for a view or detail kind record whose keys, if any, are a
-- key map (lib/bindings.lua)
local function add_with_keys(record, add, ...)
    if record.keys ~= nil then bindings.index(record.keys) end
    return add(...)
end

-- fn, reporting its errors as the plugin's. A canceled task's quiet end
-- passes through. A failure (lib/fail) from a command passes through
-- ('pass') for the command runner to show; one from a task is reported
-- here ('report'), as one line named for the plugin and task, as the task
-- runner reports its own; anywhere else a failure is an error.
---@param failures 'pass'|'report'|nil
local function guarded(name, what, fn, failures)
    return function(...)
        local result = table.pack(xpcall(fn, traceback, ...))
        if result[1] then
            return table.unpack(result, 2, result.n)
        end
        local err = result[2]
        if task.is_canceled(err) or failures == 'pass' and fail.message(err) then
            error(err, 0)
        end
        if failures == 'report' and fail.message(err) then
            dispatch.report('plugin ' .. name .. ' ' .. what, err)
            return
        end
        report(name, what, err)
    end
end

-- A network's record; an unknown network is the plugin's fault, as it is
-- for api.send, so the error is raised at the plugin's call
local function net_record(net, level)
    local rec = HUB.state.nets[net]
    if rec == nil then error('no such network: ' .. tostring(net), level + 1) end
    return rec
end

-- What a schema given to api.settings may say: lib/schema's vocabulary
-- and the descriptive keys runtime/config_schema.lua uses
local schema_keys <const> = {
    type = true, required = true, default = true, doc = true, secret = true, label = true,
    pattern = true, expected = true, values = true, integer = true, minimum = true, maximum = true,
    fields = true, elements = true, assocs = true, oneOf = true,
}
local schema_types <const> = {string = true, number = true, boolean = true, table = true}

-- A checked copy of a schema a plugin gave api.settings: a mistake in it
-- is the plugin's error, not a failure blamed on the user's settings. A
-- field that is only `secret = true` becomes the configuration's secret.
local function plugin_schema(s, where)
    if type(s) ~= 'table' then error(where .. ': a schema is a table, not a ' .. type(s), 0) end
    for k in pairs(s) do
        if not schema_keys[k] then error(where .. ': not a schema key: ' .. tostring(k), 0) end
    end
    if s.secret and s.type == nil and s.oneOf == nil then
        local secret = tablex.copy(cschema.secret)
        secret.doc, secret.required = s.doc or secret.doc, s.required
        return secret
    end
    if s.oneOf == nil and not schema_types[s.type] then
        error(where .. ': type is string, number, boolean or table, not ' .. tostring(s.type), 0)
    end
    local copy = tablex.copy(s)
    if s.fields then
        copy.fields = {}
        for k, field in pairs(s.fields) do copy.fields[k] = plugin_schema(field, where .. '.' .. tostring(k)) end
    end
    if s.elements then copy.elements = plugin_schema(s.elements, where .. '.1') end
    if s.assocs then copy.assocs = plugin_schema(s.assocs, where .. '.*') end
    if s.oneOf then
        copy.oneOf = {}
        for i, alternative in ipairs(s.oneOf) do
            copy.oneOf[i] = plugin_schema(alternative, where .. ' (alternative ' .. i .. ')')
        end
    end
    return copy
end

-- The STATUSMSG prefixes before ISUPPORT says, as net/irc.lua has them
local default_statusmsg <const> = '@+'

-- Of a plugin's Tab candidates, those starting with seed: names as the
-- network folds them, and other text in any ASCII case. nil, for the
-- default, passes through.
---@return string[]|nil
---@return boolean|nil names
local function starting(net, seed, candidates, names)
    if candidates == nil then return nil end
    if type(candidates) ~= 'table' then error('complete: candidates are a list of strings, or nil', 0) end
    local rec = net and HUB.state.nets[net]
    local mapping = names and rec and rec.irc and rec.irc.casemapping
    local function norm(text)
        if names then return casemap.fold(mapping, text) end
        return text:lower()
    end
    local want = norm(seed)
    local t = {}
    for _, candidate in ipairs(candidates) do
        if type(candidate) ~= 'string' then error('complete: candidates are a list of strings, or nil', 0) end
        if norm(candidate:sub(1, #seed)) == want then table.insert(t, candidate) end
    end
    return t, names
end

-- A plugin command's exists, for the input line, which asks on every
-- draw: an error is reported once, and the hook is left off until the
-- next reload, every word taken to exist
local function exists_hook(name, what, exists)
    local broken = false
    local run = guarded(name, what .. ' exists', function(...)
        local result = exists(...)
        if type(result) ~= 'boolean' then error('exists: the result is true or false', 0) end
        return result
    end)
    return function(ctx, i, word, earlier)
        if broken then return true end
        local result = run(ctx, i, word, tablex.copy(earlier or {}))
        if result == nil then
            broken = true
            return true
        end
        return result
    end
end

-- A target's STATUSMSG prefix, nil without one, and the name after it.
-- A prefix is only before a channel's name, and the target is tried as a
-- name before each character comes off: '+' can be both a STATUSMSG
-- prefix and a channel type.
local function split_target(irc, target)
    local statusmsg = irc and irc.statusmsg or default_statusmsg
    local at = 1
    while not irc_model.is_channel_name(irc, target:sub(at)) do
        local c = target:sub(at, at)
        if c == '' or not statusmsg:find(c, 1, true) then return nil, target end
        at = at + 1
    end
    if at == 1 then return nil, target end
    return target:sub(1, at - 1), target:sub(at)
end

-- Of a value api.settings checked, where each secret given as a table
-- came from, by the table: what api.secret names in a failure. A secret
-- given as text resolves to itself and can't fail.
local function note_secrets(s, value, where, origins)
    if value == nil then return end
    if s.secret then
        if type(value) == 'table' then origins[value] = where end
        return
    end
    if s.oneOf then
        for _, alternative in ipairs(s.oneOf) do
            if pcall(schema.check, alternative, value) then
                return note_secrets(alternative, value, where, origins)
            end
        end
        return
    end
    if type(value) ~= 'table' then return end
    if s.fields then
        for k, field in pairs(s.fields) do
            note_secrets(field, value[k], where .. '.' .. tostring(k), origins)
        end
    elseif s.elements then
        for i, element in ipairs(value) do
            note_secrets(s.elements, element, where .. '.' .. i, origins)
        end
    elseif s.assocs then
        for k, v in pairs(value) do
            note_secrets(s.assocs, v, where .. '.' .. tostring(k), origins)
        end
    end
end

-- api.command's options, and the type of each
local command_keys <const> = {
    name = 'string', spec = 'string', fn = 'function', help = 'string', usage = 'string',
    net = 'boolean', complete = 'function', exists = 'function', manual = 'table',
}

-- A command's reply as lines: nothing, a string, or a list of strings
local function reply_lines(reply)
    if reply == nil then return nil end
    if type(reply) == 'string' then return {reply} end
    if type(reply) == 'table' then
        for _, line in ipairs(reply) do
            if type(line) ~= 'string' then
                error('a command replies with a string or a list of strings, not a list holding a ' .. type(line), 0)
            end
        end
        return reply
    end
    error('a command replies with a string or a list of strings, not a ' .. type(reply), 0)
end

--- The directory plugins load from.
---@return string
local function directory()
    local cfg = HUB.state.config.plugins
    local dir = cfg and cfg.directory
    return dir and config.resolve_path(dir) or path.join(config.config_dir(), 'plugins')
end
M.directory = directory

-- The owner of what a plugin starts: its tasks and resources
M.owner = owner

local function register_callback(f)
    next_callback = next_callback + 1
    callbacks[next_callback] = f
    return next_callback
end

-- api ================================================================

local function make_api(name, entry, current)
    local api = {name = name}
    local S = HUB.state.features.plugins
    S[name] = S[name] or {}
    api.state = S[name]

    -- the plugin's [plugins.custom.<name>] as written: api.settings reads it
    local cfg = HUB.state.config.plugins
    local custom = cfg and cfg.custom and cfg.custom[name] or {}

    function api.on(topic, fn)
        current.subscribe(owner(name), topic, function(ev)
            guard(name, topic, fn, ev)
        end)
    end

    function api.command(c)
        if type(c) ~= 'table' then error('api.command takes a table: api.command{name = ..., fn = ...}', 2) end
        for k, v in pairs(c) do
            local want = command_keys[k]
            if not want then error('api.command: not an option: ' .. tostring(k), 2) end
            if type(v) ~= want then error(string.format('api.command: %s is a %s, not a %s', k, want, type(v)), 2) end
        end
        if c.name == nil or c.fn == nil then error('api.command: name and fn are required', 2) end
        local bad_manual = c.manual and manual_problem(c.manual)
        if bad_manual then error('api.command: manual: ' .. bad_manual, 2) end
        local command, spec, fn, complete, exists = c.name, c.spec or '', c.fn, c.complete, c.exists
        local what = 'command ' .. command
        local run = guarded(name, what, function(...) return reply_lines((fn(...))) end, 'pass')
        guard(name, what, current.add_command, owner(name), {
            name = command, spec = spec,
            fn = function(...)
                for _, line in ipairs(run(...) or {}) do
                    log.add(name, '%s', line)
                end
            end,
            help = c.help or ('from plugin ' .. name),
            usage = c.usage or usage_of.of_spec(spec),
            group = 'plugin ' .. name,
            scope = c.net and 'net' or nil,
            complete = complete and guarded(name, what .. ' complete', function(ctx, before, seed)
                local words = {}
                for word in before:gmatch '[^ ]+' do table.insert(words, word) end
                return starting(ctx.net, seed, complete(ctx, before, seed, words))
            end),
            exists = exists and exists_hook(name, what, exists),
            -- a copy, as checked, whatever the plugin does with its own
            manual = c.manual and tablex.deepcopy(c.manual),
        })
    end

    function api.view(id, view)
        view.id = id
        view.title = view.title or id
        view.scope = view.scope or 'global'
        view.origin = 'plugin ' .. name .. ' view ' .. id
        if guard(name, 'view ' .. id, add_with_keys, view, current.add_view, owner(name), view) then
            table.insert(entry.views, id)
        end
    end
    function api.show_view(id) dispatch.show_view(id) end
    function api.detail(kind, record)
        record.kind = kind
        record.origin = 'plugin ' .. name .. ' detail ' .. kind
        if guard(name, 'detail ' .. kind, add_with_keys, record, dispatch.add_detail_kind, record) then
            table.insert(entry.details, kind)
        end
    end
    function api.open_detail(kind, net, data) dispatch.open_detail(kind, net, data) end
    function api.filter(ctx)
        if type(ctx) ~= 'table' or type(ctx.id) ~= 'string' then
            error("api.filter takes a view's or detail kind's ctx", 2)
        end
        local pattern = dispatch.filter(ctx.id)
        return pattern and function(text) return matching.safematch(text, pattern) end
    end

    function api.send(net, cmd, ...) return send.send(net, cmd, ...) end
    function api.log(fmt, ...) log.add(name, fmt, ...) end
    function api.notify(key, text)
        if type(key) ~= 'string' or key == '' then error('api.notify: a key is text', 2) end
        if type(text) ~= 'string' then error('api.notify: the text is a string', 2) end
        return notify.post(owner(name), key, name, text)
    end
    function api.dismiss(key)
        if key ~= nil and type(key) ~= 'string' then error('api.dismiss: a key is text', 2) end
        notify.withdraw(owner(name), key)
    end
    api.fail = fail.raise
    -- A spec that doesn't parse is the plugin's error, raised at its call
    -- rather than at mkcommand's: the message without that position
    function api.matcher(spec)
        if type(spec) ~= 'string' then error('api.matcher takes a spec string', 2) end
        local ok, matcher = pcall(mkcommand, spec)
        if not ok then error((tostring(matcher):gsub('^[^\n]-:%d+: ', '', 1)), 2) end
        return function(text)
            local params = {}
            if matcher(text, params) then return params end
            return nil
        end
    end
    function api.try(fn, ...)
        local result = table.pack(xpcall(fn, traceback, ...))
        if result[1] then
            return true, table.unpack(result, 2, result.n)
        end
        local message = fail.message(result[2])
        if message then return false, message end
        error(result[2], 0) -- not a failure: on to whoever reports it
    end
    function api.task(task_name, fn, ...)
        return task.spawn(task_name, {owner = owner(name)}, guarded(name, 'task ' .. task_name, fn, 'report'), ...)
    end
    function api.net_task(net, task_name, fn, ...)
        return task.spawn(task_name, {owner = owner(name), net = net},
            guarded(name, 'task ' .. task_name, fn, 'report'), ...)
    end
    function api.networks() return manager.ids() end
    -- copies, so a plugin can't change what snowcone reads. nick and oper
    -- are there once registered; casemapping and ISUPPORT as the
    -- connection has them, the defaults without one
    function api.net(net)
        local rec = HUB.state.nets[net]
        if rec == nil then return nil end
        local irc = rec.irc
        local registered = rec.phase == 'connected'
        return {
            id = rec.id,
            plugin = rec.owner and rec.owner:match '^plugin:(.*)$',
            ircd = rec.cfg.ircd,
            phase = rec.phase,
            registered = registered,
            ---@diagnostic disable-next-line: need-check-nil a connected network has its model
            nick = registered and irc.nick or nil,
            ---@diagnostic disable-next-line: need-check-nil a connected network has its model
            oper = registered and irc.oper == true,
            casemapping = irc and irc.casemapping or 'rfc1459',
            isupport = irc and tablex.copy(irc.isupport) or {},
            features = tablex.copy(rec.cfg.features),
        }
    end
    -- apart from api.net, which is asked often, as it is a large copy
    function api.servers(net)
        local rec = HUB.state.nets[net]
        return rec and tablex.deepcopy(rec.cfg.servers)
    end
    -- with the connection's casemapping, or rfc1459 without one, as
    -- net/intent.lua folds: keep names as given and fold to compare
    function api.fold(net, text)
        local irc = net_record(net, 2).irc
        return casemap.fold(irc and irc.casemapping, text)
    end
    function api.is_channel(net, channel)
        return irc_model.is_channel_name(net_record(net, 2).irc, channel)
    end
    function api.split_target(net, target)
        return split_target(net_record(net, 2).irc, target)
    end

    -- what add_network takes: the normalized entry less the servers file
    -- read into it, which servers_file names, and with its features as
    -- toggles again, as normalizing takes a feature left out as on
    function api.network_entry(net)
        local rec = HUB.state.nets[net]
        if rec == nil then return nil end
        local copy = tablex.deepcopy(rec.cfg)
        copy.servers = nil
        copy.features = {}
        for _, feature in ipairs(cschema.features) do
            copy.features[feature] = rec.cfg.features[feature] == true
        end
        return copy
    end

    -- An entry is checked as the configuration's are, features' checks
    -- included: what doesn't fit is a failure, as the entry is most often
    -- made from the user's settings
    function api.add_network(network)
        if type(network) ~= 'table' then error('api.add_network takes a network entry, a table', 2) end
        local net = fail.call(function()
            local checked = config.check_network(network, HUB.state.config.dir)
            local alone = {networks = {checked}}
            for _, m in ipairs(HUB.current.modules) do
                if type(m.module) == 'table' and m.module.check_config then m.module.check_config(alone) end
            end
            return checked
        end)
        manager.supply(owner(name), net, HUB.current.id)
    end
    function api.remove_network(id)
        local rec = HUB.state.nets[id]
        if not (rec and rec.owner == owner(name)) then
            error('api.remove_network: ' .. tostring(id) .. ' is no network this plugin supplies', 2)
        end
        manager.withdraw(id)
    end
    -- custom isn't checked when the configuration loads: the plugin's
    -- start checks it. What doesn't fit is the user's to fix, a failure;
    -- a default that doesn't fit is the plugin's own error.
    local settings_taken = false
    local secret_origins = setmetatable({}, {__mode = 'k'})
    function api.settings(fields)
        if settings_taken then error('api.settings: called already', 2) end
        if type(fields) ~= 'table' then error('api.settings takes a table of fields', 2) end
        settings_taken = true
        local s = plugin_schema({type = 'table', fields = fields}, 'api.settings')
        local where = {'plugins', 'custom', name}
        local value = tablex.deepcopy(custom)
        fail.call(schema.check, s, value, where)
        schema.fill_defaults(s, value)
        local fits, why = pcall(schema.check, s, value, where)
        if not fits then error('api.settings: a default does not fit: ' .. tostring(why), 0) end
        note_secrets(s, value, table.concat(where, '.'), secret_origins)
        return value
    end

    -- A secret api.settings checked, so one that isn't a secret is the
    -- plugin's error. Resolving it can fail for what the user set up, a
    -- command or a prompt: a failure, naming the setting it came from.
    function api.secret(t, value)
        local fits, why = pcall(schema.check, cschema.secret, value, {'value'})
        if not fits then error('api.secret: not a secret: ' .. tostring(why), 2) end
        local ok, result = pcall(fail.call, secrets.resolve, t, value)
        if ok then return result end
        local message = fail.message(result)
        if message then
            local where = secret_origins[value]
            fail.raise(where and where .. ': ' .. message or message)
        end
        error(result, 0)
    end
    api.scrub = scrub

    function api.path(ext) return path.join(directory(), name .. '.' .. ext) end
    function api.load()
        local text, rerr = file.read(api.path 'dat')
        if text == nil then
            -- one that is there isn't nothing saved: api.save would lose it
            if path.exists(api.path 'dat') then error(rerr, 0) end
            return nil
        end
        local value, err = luadata.read(text, api.path 'dat')
        if err then error(err, 0) end
        if type(value) ~= 'table' then error(api.path 'dat' .. ': not a table', 0) end
        return value
    end
    -- a table of strings, booleans, finite numbers and such tables, written
    -- whole: to a new file renamed over the old, so a crash leaves one or
    -- the other. Only we can read it (0600): plugins keep secrets there,
    -- such as webhook keys.
    function api.save(value)
        if type(value) ~= 'table' then error('api.save takes a table', 2) end
        local problem = luadata.problem(value)
        if problem then error('api.save: ' .. problem, 2) end
        local ok, err = files.replace(api.path 'dat', luadata.write(value), true)
        if not ok then error(tostring(err), 0) end
    end

    -- A timer fires once, so its callback goes when it fires or is canceled
    function api.timer(ms, fn)
        local run = guarded(name, 'timer', fn)
        local id, timer_id
        id = register_callback(function()
            callbacks[id] = nil
            timer_callbacks[timer_id] = nil
            return run()
        end)
        local ok, result = pcall(timer.start, owner(name), ms, 'plugins.callback', HUB.current.id, id)
        if not ok then
            callbacks[id] = nil
            error(result, 2)
        end
        timer_id = result
        timer_callbacks[timer_id] = id
        return timer_id
    end
    function api.cancel_timer(timer_id)
        local id = timer_callbacks[timer_id]
        if id then
            callbacks[id] = nil
            timer_callbacks[timer_id] = nil
            timer.cancel(timer_id)
        end
    end

    function api.httpd(host, service, handler)
        local id = register_callback(guarded(name, 'httpd', handler))
        local ok, rid = pcall(httpd.start, owner(name), host, service, 'plugins.callback', HUB.current.id, id)
        if not ok then
            callbacks[id] = nil
            error(rid, 2)
        end
        table.insert(entry.listeners, {id = rid, host = host, service = tostring(service)})
        return rid
    end

    -- A connection's handler is reached through its callback id, so one
    -- from an earlier generation never calls newer code; the reload that
    -- ends the generation closes the connection without calling it.
    function api.connect(socket, layers, handler)
        local run = guarded(name, 'connection', handler)
        local closed = false
        local id, rid
        id = register_callback(function(event, ...)
            if event == 'END' then
                closed = true
                callbacks[id] = nil
                if rid then resources.remove(rid) end
            end
            return run(event, ...)
        end)
        local ok, handle = pcall(manager.transport_connect, socket, layers,
            dispatch.trampoline('plugins.callback', HUB.current.id, id))
        if not ok then
            callbacks[id] = nil
            error(handle, 2)
        end
        if not closed then
            rid = resources.add('connection', owner(name), handle, 'close')
        end

        -- methods, called as conn:send(...), with no use for conn itself
        local conn = {}
        --- Send a command, its arguments as api.send takes them
        function conn.send(_, cmd, ...)
            if closed then error('the connection is closed', 2) end
            handle:send((send.build(cmd, ...)))
        end
        --- Close the connection; the handler gets END with no error
        function conn.close()
            if closed then return end
            closed = true
            if rid then resources.close(rid) end
        end
        return conn
    end

    return api
end

-- Loading ============================================================

-- A plugin's errors are those whose origin starts 'plugin <name> ', as
-- report and the plugin's views and kinds name them; log.errors counts
-- them for the client's lifetime
local function error_prefix(name)
    return 'plugin ' .. name .. ' '
end

local function count_errors(name)
    local prefix, n = error_prefix(name), 0
    for origin, count in pairs(log.errors().by_origin) do
        if origin:sub(1, #prefix) == prefix then n = n + count end
    end
    return n
end

--- The errors a plugin has had since this generation loaded it, its load
--- or start among them: how many, and the newest and the oldest one's
--- lines in the log, while the log still holds them (the oldest is a
--- failed plugin's failure). Earlier generations' are left out: a reload
--- may have fixed them.
---@param entry hub.PluginEntry
---@return integer count
---@return table|nil newest
---@return table|nil oldest
function M.errors(entry)
    local n = count_errors(entry.name) - entry.errors_before
    if n <= 0 then return 0, nil, nil end
    local prefix = error_prefix(entry.name)
    local newest, oldest
    for line in OrderedMap.each(HUB.state.log) do
        if line.timestamp < entry.started then break end
        if line.category == 'error' and line.text:sub(1, #prefix) == prefix then
            newest = newest or line
            oldest = line
        end
    end
    return n, newest, oldest
end

---@return hub.PluginEntry
local function load_one(name, current)
    local filename = path.join(directory(), name .. '.lua')
    ---@type hub.PluginEntry
    local entry = {name = name, file = filename, views = {}, details = {}, listeners = {},
        started = clock.now(), errors_before = count_errors(name)}
    local chunk, err = loadfile(filename, 't')
    if not chunk then
        report(name, 'load', err)
        entry.error = err
        return entry
    end

    local ok, result = xpcall(chunk, traceback)
    if not ok then
        report(name, 'start', result)
        entry.error = result
        return entry
    end

    if type(result) ~= 'function' then
        local e = 'returned ' .. type(result) .. ', not a function'
        report(name, 'start', e)
        entry.error = e
        return entry
    end

    -- a failure, as from api.settings, is the user's to fix: one line, as
    -- a command's, not counted as an error of the plugin
    local api = make_api(name, entry, current)
    local started, serr = xpcall(result, traceback, api)
    if not started then
        local message = fail.message(serr)
        if message then
            dispatch.report('plugin ' .. name .. ' start', serr)
            entry.error, entry.failure = message, true
        else
            report(name, 'start', serr)
            entry.error = serr
        end
    end
    return entry
end

--- Stop the previous generation's plugins and start the configured ones.
--- `current` gives subscribe(owner, topic, fn), add_command(owner, spec)
--- and add_view(owner, view) for the current generation.
function M.start(current)
    -- in HUB: the previous generation's module is gone
    for _, name in ipairs(HUB.plugins_started or {}) do
        resources.close_owner(owner(name))
        task.cancel_owner(owner(name))
    end
    local cfg = HUB.state.config.plugins
    local names = cfg and cfg.modules or {}
    -- the notifications of a plugin no longer loaded go; those of one
    -- loaded again stay, for it to dismiss
    local kept = {}
    for _, name in ipairs(names) do kept[name] = true end
    for _, name in ipairs(HUB.plugins_started or {}) do
        if not kept[name] then notify.withdraw(owner(name)) end
    end
    HUB.plugins_started = names
    for _, name in ipairs(names) do
        table.insert(loaded, load_one(name, current))
    end
end

M.routes = {
    ['plugins.callback'] = function(gen, id, ...)
        if gen ~= HUB.current.id then return end
        local f = callbacks[id]
        if f then return f(...) end
    end,
}

return M
