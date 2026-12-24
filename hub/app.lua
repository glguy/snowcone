-- Application layer: which modules make up a generation, how they are
-- wired together, and what happens when one becomes current.
--
-- A module may export any of:
--   init_state(S)                   see runtime/state.lua
--   routes      [name] = function, targets for trampolines and late calls
--   subscribe(sub)                   sub.on(topic, fn) on the new bus
--   commands    sequence of {name, spec, usage, fn, help, scope, feature,
--               group}, and optionally manual, what more to say of it,
--               and complete, shape and exists for the input line (see
--               add_command below)
--   views       sequence of view records (ui/init.lua)
--   check_config(cfg)                check and complete its part of a loaded
--                                    configuration; raising fails the load
--   activate(first)                  runs once the generation is current

local bus        <const> = require 'hub.runtime.bus'
local clock      <const> = require 'hub.runtime.clock'
local config     <const> = require 'hub.runtime.config'
local dispatch   <const> = require 'hub.runtime.dispatch'
local log        <const> = require 'hub.runtime.log'
local resources  <const> = require 'hub.runtime.resources'
local state      <const> = require 'hub.runtime.state'
local timer      <const> = require 'hub.runtime.timer'
local traceback  <const> = require 'hub.lib.traceback'
local task       <const> = require 'hub.runtime.task'
local mkcommand  <const> = require 'hub.lib.mkcommand'
local usage      <const> = require 'hub.lib.usage'
local manager    <const> = require 'hub.net.manager'
local plugins    <const> = require 'hub.features.plugins'

local M = {}

local function module_names(opts)
    local names = {
        'hub.runtime.loader',
        'hub.runtime.dispatch',
        'hub.runtime.clock',
        'hub.runtime.log',
        'hub.runtime.timer',
        'hub.runtime.pace',
        'hub.runtime.task',
        'hub.runtime.spell',
        'hub.runtime.geoip',
        'hub.runtime.config_edit',
        'hub.net.send',
        'hub.net.manager',
        'hub.features.common',
        'hub.features.queries',
        'hub.features.snotice',
        'hub.features.topology',
        'hub.features.oper',
        'hub.features.oper.lines',
        'hub.features.admin',
        'hub.features.chat',
        'hub.features.chat.commands',
        'hub.features.chat.modes',
        'hub.features.notify',
        'hub.features.plugins',
    }
    if HUB.boot.ui then
        table.insert(names, 'hub.ui')
    end
    table.insert(names, 'hub.commands.quote')
    table.insert(names, 'hub.commands.core')
    table.insert(names, 'hub.commands.crypto')
    table.insert(names, 'hub.commands.config')
    for _, name in ipairs(opts.modules or {}) do
        table.insert(names, name)
    end
    return names
end

local function add_routes(current, name, routes)
    for route, f in pairs(routes) do
        if current.routes[route] then
            error(string.format('%s: route %s is already defined by %s',
                name, route, current.route_owner[route]), 0)
        end
        current.routes[route] = f
        current.route_owner[route] = name
    end
end

--- What a command's help line has no room for. It is plain text: the
--- detail pane shows it (ui/details/command.lua) and the handbook's
--- command reference has it (docs/gen/commands.lua). A plugin gives one to
--- api.command, which checks it (lib/command_manual). The tests run every
--- example.
---@class hub.CommandManual
---@field text string[]|nil paragraphs
---@field examples string[][]|nil each a line, with its slash, and what it does
---@field sections hub.CommandTerms[]|nil such as its options, each with a title
---@field see string[]|nil names of related commands

--- Terms and what each means: {{'>n', 'more than n users'}, title = ...}
---@class hub.CommandTerms: string[][]
---@field title string

local function add_command(current, name, cmd)
    current.command_count = (current.command_count or 0) + 1
    local existing = current.commands[cmd.name]
    if existing then
        error(string.format('%s: command %s is already defined by %s',
            name, cmd.name, existing.owner), 0)
    end
    local pattern, analyze = mkcommand(cmd.spec)
    -- the placeholders of the usage, or, when it doesn't fit the spec (a
    -- plugin's can't be checked ahead), of the spec, so the input line
    -- agrees with what the command takes
    local items = analyze('').items
    local function fitting(text)
        if text ~= nil and type(text) ~= 'string' then return nil, 'not a string' end
        local placeholders, err = usage.parse(text)
        if not placeholders then return nil, err end
        err = usage.check(items, placeholders, cmd.shape ~= nil)
        if err then return nil, err end
        return usage.align(items, placeholders)
    end
    local slots, unfit = fitting(cmd.usage)
    if not slots then
        log.add('commands', '%s: the usage of /%s does not fit its spec (%s); its placeholders come from the spec',
            name, cmd.name, unfit)
        slots = fitting(usage.of_spec(cmd.spec))
    end
    current.commands[cmd.name] = {
        name = cmd.name,
        spec = cmd.spec,
        -- the arguments as /help shows them, such as 'nick [count]'
        usage = cmd.usage,
        pattern = pattern,
        -- analyze(args): what each part of the arguments is, as typed
        analyze = analyze,
        -- each spec item's placeholders (lib/usage), or nil
        slots = slots,
        fn = cmd.fn,
        -- complete(ctx, before, seed): Tab's candidates for an argument,
        -- or nil for the default
        complete = cmd.complete,
        -- shape(ctx, rest, slot, before): for a spec ending in a rest of the line,
        -- how the input line shows that rest (ui/cmdline), in place of
        -- placeholders filled in order
        shape = cmd.shape,
        -- exists(ctx, i, word, earlier): whether the word for spec item i
        -- names something there is, such as a watch by number, earlier the
        -- words of the items before it; the input line shows it red when
        -- not, and asks on every draw
        exists = cmd.exists,
        help = cmd.help,
        manual = cmd.manual, ---@type hub.CommandManual|nil
        scope = cmd.scope or 'global',
        feature = cmd.feature,
        -- where /help lists it: its feature's group unless it names one
        group = cmd.group or cmd.feature,
        -- /help lists a group in the order its commands were added
        order = current.command_count,
        owner = name,
    }
end

--- Load every module and wire up a generation, without making it current.
---@param gen hub.Generation
---@param opts hub.ReloadOptions
---@return hub.Current # ready for HUB.current
function M.build(gen, opts)
    -- read and validate first, the modules' own checks once they load: a
    -- bad file leaves everything as it was.
    -- A file chosen by /reload replaces the configuration given at boot.
    local file <const> = opts.config_file or HUB.config_file
    local raw <const> = opts.config or (file == nil and HUB.boot.config or nil)
    local cfg = config.load(HUB.boot.args, raw, file)

    local modules = {}
    for _, name in ipairs(module_names(opts)) do
        table.insert(modules, {name = name, module = gen.require(name)})
    end
    table.insert(modules, {name = 'hub.app', module = M})

    for _, entry in ipairs(modules) do
        local m = entry.module
        if type(m) == 'table' and m.check_config then
            m.check_config(cfg)
        end
    end

    --- A generation as it runs: its modules and what they registered.
    ---@class hub.Current
    ---@field id integer set when it becomes current
    ---@field modules {name: string, module: any}[] in layer order
    ---@field routes table<string, function>
    ---@field route_owner table<string, string> module that added each route
    ---@field commands table<string, table> by name
    ---@field views table<string, table> by id
    ---@field config table normalized configuration (runtime/config.lua)
    ---@field config_file string|nil the file chosen by /reload that it read
    ---@field task_methods hub.Task the methods of every task
    local current = {
        gen = gen,
        modules = modules,
        routes = {},
        route_owner = {},
        bus = bus.new(),
        commands = {},
        views = {},
        config = cfg,
        config_file = raw == nil and file or nil,
        task_methods = task.methods,
    }

    for _, entry in ipairs(modules) do
        local name, m = entry.name, entry.module
        if type(m) == 'table' then
            if m.routes then
                add_routes(current, name, m.routes)
            end
            if m.subscribe then
                m.subscribe {
                    on = function(topic, fn)
                        bus.on(current.bus, topic, name, fn)
                    end,
                }
            end
            for _, cmd in ipairs(m.commands or {}) do
                add_command(current, name, cmd)
            end
            for _, view in ipairs(m.views or {}) do
                if current.views[view.id] then
                    error(string.format('%s: view %s is already defined', name, view.id), 0)
                end
                current.views[view.id] = view
            end
        end
    end

    -- last: wiring can still fail, and a generation that does must leave
    -- the running one's state alone
    state.prepare(modules)
    return current
end

local function shutdown()
    if dispatch.is_shut_down() then return end
    dispatch.shut_down()
    -- the terminal first, so errors from the rest can be seen on stderr
    snowcone.shutdown()
    -- networks first, so a closing connection can't schedule a reconnect
    manager.abandon_all()
    -- a task's lookup or child process would keep the event loop running
    task.cancel_all()
    resources.close_all()
end

local function tick()
    timer.start('app', 1000, 'app.tick')
    bus.emit('clock.tick', {now = clock.now()})
    dispatch.dirty()
    collectgarbage 'step'
end

-- On a reload an error in one step doesn't keep the rest from running,
-- since there is no going back to the old generation and the UI, whose
-- step is among the last, has to show what went wrong. The first error is
-- raised at the end, and any others are logged. On the first load an error
-- ends the client, so it is raised at once.
local function activate(first)
    local failed, first_err = false, nil
    local function step(f, ...)
        if first then return f(...) end
        local ok, err = xpcall(f, traceback, ...)
        if ok then return end
        if failed then
            log.error('reload', err)
        else
            failed, first_err = true, err
        end
    end

    local current = HUB.current
    ---@cast current -nil the loader makes the generation current first
    HUB.state.config = current.config
    if current.config_file then
        -- remembered only once a load of it succeeds
        HUB.config_file = current.config_file
    end
    -- networks first, so modules activate with every record in place
    if not HUB.quitting then
        step(manager.apply_config, HUB.state.config)
    end

    -- plugins before modules activate, so every command and view is in
    -- place; their failures are only logged
    step(function()
        plugins.start {
            subscribe = function(owner, topic, fn)
                bus.on(current.bus, topic, owner, fn)
            end,
            add_command = function(owner, cmd)
                add_command(current, owner, cmd)
            end,
            add_view = function(owner, view)
                if current.views[view.id] then
                    error('view ' .. view.id .. ' is already defined', 0)
                end
                view.owner = owner
                current.views[view.id] = view
            end,
        }
        -- the networks of a plugin gone, failed, or no longer supplying
        -- them; not reached when the plugins couldn't be started at all
        if not HUB.quitting then
            manager.sweep_supplied(current.id)
        end
    end)

    for _, entry in ipairs(current.modules) do
        local m = entry.module
        if type(m) == 'table' and m.activate and m ~= M then
            step(m.activate, first)
        end
    end

    if HUB.boot.ui then
        dispatch.install_entry()
    end

    if failed then
        dispatch.dirty()
        error(first_err, 0)
    end

    if first then
        if HUB.boot.tick then
            timer.start('app', 1000, 'app.tick')
        end
        log.add('app', 'started')
    else
        log.add('app', 'reloaded generation %d', current.id)
    end

    dispatch.dirty()
end

--- Reload, reading `file` for configuration from now on when given.
---@param file string|nil
local function reload(file)
    local init = HUB.boot.init
    local chunk = assert(loadfile(init))
    chunk {init = init, config_file = file}
end

local function reload_failed(err)
    log.error('reload', err)
    dispatch.show_view 'status'
end

-- Quitting sends QUIT on every network and exits once the servers close
-- the connections, or after a grace period. A second quit exits now.
local function quit()
    if HUB.quitting then
        return shutdown()
    end
    HUB.quitting = true
    bus.emit('app.quit', {})
    manager.quit_all()
    if manager.live_count() == 0 then
        shutdown()
    else
        timer.start('app', manager.quit_grace_ms + 1000, 'app.shutdown')
    end
end

function M.subscribe(sub)
    sub.on('net.closed', function()
        if HUB.quitting and manager.live_count() == 0 then
            shutdown()
        end
    end)
end

M.routes = {
    ['app.activate'] = activate,
    ['app.reload'] = reload,
    ['app.reload_failed'] = reload_failed,
    ['app.tick'] = tick,
    ['app.quit'] = quit,
    ['app.shutdown'] = shutdown,
}

return M
