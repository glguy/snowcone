-- Structural rules of hub's source: layering, the tiers within ui,
-- which features may use each other, who reads which part of HUB,
-- which layer may use which native API, and the event catalog.
--
-- Run with:  snowcone tests/hub/test-structure.lua

local dir  = require 'pl.dir'
local file = require 'pl.file'
local path = require 'pl.path'

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local root = path.normpath(path.abspath(T.root))

local layer_rank = {lib = 1, runtime = 2, net = 3, features = 4, commands = 5, ui = 6, app = 7}

-- Tiers within ui, lowest first; a ui module requires only its own tier
-- or lower. Modules not named are in tier 3 (views, details and the like).
local ui_tier = {
    ['ui/draw.lua'] = 1, ['ui/pads.lua'] = 1, ['ui/clicks.lua'] = 1,
    ['ui/colors.lua'] = 1, ['ui/fields.lua'] = 1, ['ui/irc_formatting.lua'] = 1,
    ['ui/editor.lua'] = 1, ['ui/theme.lua'] = 1,
    ['ui/table.lua'] = 1, ['ui/command_color.lua'] = 1,
    ['ui/input_modes.lua'] = 1,
    ['ui/control.lua'] = 2, ['ui/talk.lua'] = 2,
    ['ui/keymap.lua'] = 4, ['ui/key_listing.lua'] = 4,
    ['ui/init.lua'] = 5,
}
local function tier_of(rel)
    return ui_tier[rel] or 3
end

-- A feature may require another feature's modules only when it needs that
-- feature (config_schema.feature_requires), or as listed here
local feature_uses <const> = {
    -- notify follows chat's buffers; it isn't a per-network feature
    notify = {chat = true},
    -- api.notify posts through it
    plugins = {notify = true},
}

-- Always-loaded modules any feature may use, which use no feature's
local shared_features <const> = {queries = true}

-- Features whose state a shared helper (features/*.lua) reads, by file
local shared_state_reads <const> = {
    -- server_names offers the servers topology has seen, while it runs
    ['features/common.lua'] = {topology = true},
}

-- Parts of HUB that only one layer reads or writes: HUB.state.ui, and
-- every field of HUB but state, current and boot (hub.Root in
-- runtime/loader.lua), which other layers reach through their owner's
-- functions
local hub_owner <const> = {
    ['HUB%.state%.ui'] = 'ui',
    -- task.alive, task.find and task.list for the rest
    ['HUB%.tasks'] = 'runtime',
    ['HUB%.task_next_id'] = 'runtime',
    -- resources.each and resources.get for the rest
    ['HUB%.resources'] = 'runtime',
    -- log.errors for the rest
    ['HUB%.errors'] = 'runtime',
    -- dispatch.shut_down and dispatch.is_shut_down for the rest
    ['HUB%.shut_down'] = 'runtime',
    -- loader.last_reload for the rest
    ['HUB%.last_reload'] = 'runtime',
    ['HUB%.generation'] = 'runtime',
    ['HUB%.tty_holder'] = 'runtime',
    ['HUB%.tty_queue'] = 'runtime',
    ['HUB%.tty_unfocused'] = 'runtime',
    ['HUB%.tty_title'] = 'runtime',
    ['HUB%.tty_held'] = 'runtime',
    ['HUB%.dirty'] = 'runtime',
    ['HUB%.defer_draw'] = 'runtime',
    ['HUB%.drawn_at'] = 'runtime',
    ['HUB%.draw_timer'] = 'runtime',
    ['HUB%.entry_installed'] = 'runtime',
    ['HUB%.nets_closing'] = 'net',
    ['HUB%.plugins_started'] = 'features',
    ['HUB%.quitting'] = 'app',
    ['HUB%.config_file'] = 'app',
}

-- Layer of a path relative to the hub root, like 'ui/views/status.lua'
local function layer_of_path(rel)
    local top = rel:match '^([^/]+)/'
    if top == nil then
        return 'app' -- init.lua, app.lua
    end
    return top
end

-- Layer of a module name, like 'hub.ui.views.status'
local function layer_of_module(name)
    local top = name:match '^hub%.([^.]+)'
    if top == 'app' then return 'app' end
    return top
end

-- Native functions and the only layer allowed to call them
local native_owner = {
    ['snowcone.connect'] = 'net',
    ['snowcone.newtimer'] = 'runtime',
    ['snowcone.dnslookup'] = 'runtime',
    ['snowcone.execute'] = 'runtime',
    ['snowcone.setmodule'] = 'runtime',
    ['snowcone.stop_input'] = 'runtime',
    ['snowcone.start_input'] = 'runtime',
    ['snowcone.set_title'] = 'runtime',
    ['snowcone.catch_signals'] = 'runtime',
    ['snowcone.write_private'] = 'runtime',
    ['snowcone.replace_file'] = 'runtime',
    ['myhunspell.open'] = 'runtime',
    ['mygeoip.open_db'] = 'runtime',
    ['snowcone.start_httpd'] = 'runtime',
}

local function strip_comments(src)
    -- block comments, then line comments; good enough for our own sources
    src = src:gsub('%-%-%[(=*)%[.-%]%1%]', '')
    src = src:gsub('%-%-[^\n]*', '')
    return src
end

local function sources()
    local list = {}
    for _, filename in ipairs(dir.getallfiles(root, '*.lua')) do
        local rel = path.relpath(filename, root)
        -- type declarations for the language server, never loaded
        if rel ~= 'types.lua' then
            table.insert(list, {rel = rel, src = strip_comments(assert(file.read(filename)))})
        end
    end
    table.sort(list, function(a, b) return a.rel < b.rel end)
    return list
end

-- The hub modules a source loads, in order: by require, or through a
-- task's t:api, which requires in the current generation
local function required(src)
    local names = {}
    for _, pattern in ipairs {
        'require%s*%(?%s*[\'"](hub%.[%w_.]+)[\'"]',
        ':api%s*%(?%s*[\'"](hub%.[%w_.]+)[\'"]',
    } do
        for name in src:gmatch(pattern) do table.insert(names, name) end
    end
    return names
end

local function module_exists(name)
    local rel = name:gsub('^hub%.', ''):gsub('%.', '/')
    return path.isfile(path.join(root, rel .. '.lua'))
        or path.isfile(path.join(root, rel, 'init.lua'))
end

T.case('modules only require their own layer or below', function()
    local problems = {}
    for _, f in ipairs(sources()) do
        local mine = layer_of_path(f.rel)
        T.ok(layer_rank[mine], 'known layer for ' .. f.rel)
        for _, name in ipairs(required(f.src)) do
            local theirs = layer_of_module(name)
            if not layer_rank[theirs] then
                table.insert(problems, f.rel .. ': unknown layer in ' .. name)
            elseif layer_rank[theirs] > layer_rank[mine] then
                table.insert(problems, string.format('%s (%s) requires %s (%s)', f.rel, mine, name, theirs))
            elseif mine == 'lib' and theirs ~= 'lib' then
                table.insert(problems, f.rel .. ': lib requires ' .. name)
            end
            if not module_exists(name) then
                table.insert(problems, f.rel .. ': no such module ' .. name)
            end
        end
    end
    T.eq(problems, {}, 'layering problems')
end)

-- The path of a module inside hub, like 'ui/views/status.lua'
local function module_path(name)
    local rel = name:gsub('^hub%.', ''):gsub('%.', '/')
    if path.isfile(path.join(root, rel .. '.lua')) then
        return rel .. '.lua'
    end
    return rel .. '/init.lua'
end

T.case('ui modules only require their own tier or below', function()
    local problems = {}
    for _, f in ipairs(sources()) do
        if layer_of_path(f.rel) == 'ui' then
            for _, name in ipairs(required(f.src)) do
                local theirs = (name == 'hub.ui' or name:find '^hub%.ui%.') and module_path(name)
                if theirs and tier_of(theirs) > tier_of(f.rel) then
                    table.insert(problems, string.format('%s (tier %d) requires %s (tier %d)',
                        f.rel, tier_of(f.rel), name, tier_of(theirs)))
                end
            end
        end
    end
    T.eq(problems, {}, 'ui tier problems')
end)

-- Whether feature mine may use feature theirs: a shared module, one it
-- requires, or one listed in feature_uses
local function feature_allowed(mine, theirs)
    if shared_features[theirs] then return true end
    if feature_uses[mine] and feature_uses[mine][theirs] then return true end
    local requires = dofile(path.join(root, 'runtime/config_schema.lua')).feature_requires
    for _, needed in ipairs(requires[mine] or {}) do
        if needed == theirs then return true end
    end
    return false
end

T.case('features use each other only as they require', function()
    local problems = {}
    for _, f in ipairs(sources()) do
        -- a feature's own directory, or nil for a shared helper (features/*.lua)
        local mine = f.rel:match '^features/([^/]+)/'
        if layer_of_path(f.rel) == 'features' then
            for _, name in ipairs(required(f.src)) do
                local theirs = name:match '^hub%.features%.([^.]+)'
                -- a shared helper is anyone's; a feature's directory is its own
                if theirs and path.isdir(path.join(root, 'features', theirs)) and theirs ~= mine then
                    if mine == nil then
                        table.insert(problems, f.rel .. ': a shared helper requires feature ' .. theirs)
                    elseif not feature_allowed(mine, theirs) then
                        table.insert(problems, string.format('%s: %s uses %s, which it does not require',
                            f.rel, mine, theirs))
                    end
                end
            end
        end
    end
    T.eq(problems, {}, 'feature dependency problems')
end)

T.case("features read only the state of features they may use", function()
    local patterns <const> = {
        '_state%s*%(%s*[\'"]([%w_]+)[\'"]',               -- common.get_state('x', ...)
        'HUB%.state%.features%.([%w_]+)',                  -- HUB.state.features.x
        'HUB%.state%.features%[%s*[\'"]([%w_]+)[\'"]%s*%]', -- HUB.state.features['x']
    }
    local problems = {}
    for _, f in ipairs(sources()) do
        if layer_of_path(f.rel) == 'features' then
            -- a feature's own directory, or nil for a shared helper
            local mine = f.rel:match '^features/([^/]+)/'
            for _, pattern in ipairs(patterns) do
                for key in f.src:gmatch(pattern) do
                    -- a feature's own keys, such as topology_meta, are its
                    local theirs = mine and (key == mine or key:sub(1, #mine + 1) == mine .. '_') and mine or key
                    if mine == nil then
                        if not (shared_state_reads[f.rel] and shared_state_reads[f.rel][theirs]) then
                            table.insert(problems, f.rel .. ": a shared helper reads " .. theirs .. "'s state")
                        end
                    elseif theirs ~= mine and not feature_allowed(mine, theirs) then
                        table.insert(problems, string.format("%s: %s reads %s's state, which it does not require",
                            f.rel, mine, theirs))
                    end
                end
            end
        end
    end
    table.sort(problems)
    T.eq(problems, {}, 'feature state problems')
end)

T.case('modules load others by name, where the checks above see it', function()
    -- the generation's require, by a name built at run time, is the
    -- loader's and app's, and t:api's (counted as a require above)
    local allowed <const> = {['runtime/loader.lua'] = true, ['runtime/task.lua'] = true, ['app.lua'] = true}
    local problems = {}
    for _, f in ipairs(sources()) do
        if not allowed[f.rel] and f.src:find 'gen%.require' then
            table.insert(problems, f.rel .. ': requires through the generation')
        end
    end
    T.eq(problems, {}, 'indirect requires')
end)

T.case('notify loads a backend for each the schema allows', function()
    local backends = dofile(path.join(root, 'runtime/config_schema.lua')).notification_backends
    local notify = assert(file.read(path.join(root, 'features/notify/init.lua')))
    local problems = {}
    for _, name in ipairs(backends) do
        local module = 'hub.features.notify.' .. name
        if not (module_exists(module) and notify:find("require '" .. module .. "'", 1, true)) then
            table.insert(problems, name)
        end
    end
    T.eq(problems, {}, 'backends notify does not load')
end)

-- Routes named in a layer below the one defining them: how a lower layer
-- reaches up (Layers, in docs/modules/ROOT/pages/internals/index.adoc). A new one is a choice, so it is
-- listed here, as 'file: route'.
local upward_routes <const> = {
    -- generations: the loader activates the one it built, reports a failed
    -- reload, shuts down after a failed first load, and /reload and a saved configuration ask for one
    'runtime/loader.lua: app.activate',
    'runtime/loader.lua: app.reload_failed',
    'runtime/loader.lua: app.shutdown',
    'runtime/config.lua: app.reload',
    'commands/core.lua: app.reload',
    -- quitting
    'commands/core.lua: app.quit',
    'ui/init.lua: app.quit',
    'ui/keymap.lua: app.quit',
    -- native input, drawing, and what code below the UI may open
    'runtime/dispatch.lua: ui.entry',
    'runtime/dispatch.lua: ui.draw',
    'runtime/pace.lua: ui.draw',
    'runtime/dispatch.lua: ui.show_view',
    'runtime/dispatch.lua: ui.open_detail',
    'runtime/dispatch.lua: ui.filter',
    'runtime/dispatch.lua: ui.add_detail_kind',
    -- a task's t:send and t:request
    'runtime/task.lua: net.send',
    'runtime/task.lua: net.send_request',
}

T.case('a layer names a higher layer\'s routes only where listed', function()
    -- every route's layer, from the routes tables that define them
    local defined = {}
    for _, f in ipairs(sources()) do
        local block = f.src:match '\nM%.routes%s*=%s*(%b{})'
        for name in (block or ''):gmatch '%[%s*[\'"]([%w_.]+)[\'"]%s*%]%s*=' do
            defined[name] = layer_of_path(f.rel)
        end
    end
    T.ok(defined['app.quit'] and defined['net.send'], 'routes found')

    local found = {}
    for _, f in ipairs(sources()) do
        local mine = layer_of_path(f.rel)
        local seen = {}
        -- any literal naming a route: dispatch.route, a timer's, a trampoline's
        for name in f.src:gmatch '[\'"]([%w_]+%.[%w_.]+)[\'"]' do
            local theirs = defined[name]
            if theirs and layer_rank[theirs] > layer_rank[mine] and not seen[name] then
                seen[name] = true
                table.insert(found, f.rel .. ': ' .. name)
            end
        end
    end
    table.sort(found)
    local expected = {table.unpack(upward_routes)}
    table.sort(expected)
    T.eq(found, expected, 'upward routes')
end)

T.case('each part of HUB is used only by its layer', function()
    local problems = {}
    for _, f in ipairs(sources()) do
        local mine = layer_of_path(f.rel)
        if mine == 'lib' and f.src:find 'HUB[^%w_]' then
            table.insert(problems, f.rel .. ': lib uses HUB')
        end
        for pattern, owner in pairs(hub_owner) do
            if mine ~= owner and f.src:find(pattern .. '[^%w_]') then
                table.insert(problems, string.format('%s: uses %s outside %s',
                    f.rel, pattern:gsub('%%', ''), owner))
            end
        end
    end
    table.sort(problems)
    T.eq(problems, {}, 'HUB ownership problems')
end)

T.case('every field of HUB but state, current and boot has a layer', function()
    local loader = assert(file.read(path.join(root, 'runtime/loader.lua')))
    local block = assert(loader:match '%-%-%-@class hub%.Root\n(.-)\n[^%-]', 'hub.Root found')
    local missing, n = {}, 0
    for name in block:gmatch '%-%-%-@field ([%w_]+)' do
        n = n + 1
        local shared = name == 'state' or name == 'current' or name == 'boot'
        if not shared and not hub_owner['HUB%.' .. name] then table.insert(missing, name) end
    end
    T.ok(n > 10, 'fields read')
    T.eq(missing, {}, 'fields of HUB without a layer')
end)

T.case('native APIs are used only from their layer', function()
    local problems = {}
    for _, f in ipairs(sources()) do
        local mine = layer_of_path(f.rel)
        if mine ~= 'ui' and f.src:find 'ncurses%.' then
            table.insert(problems, f.rel .. ': uses ncurses outside ui')
        end
        for name, owner in pairs(native_owner) do
            local pattern = name:gsub('%.', '%%.') .. '[^%w_]'
            if mine ~= owner and f.src:find(pattern) then
                table.insert(problems, string.format('%s: calls %s outside %s', f.rel, name, owner))
            end
        end
    end
    table.sort(problems)
    T.eq(problems, {}, 'native API problems')
end)

T.case("every emitted topic is listed in the handbook's events page", function()
    local events = path.join(root, '..', 'docs', 'modules', 'ROOT', 'pages', 'plugins', 'events.adoc')
    local listed = {}
    -- a table row starts with the topic in monospace, `topic` or `+topic+`
    for topic in assert(file.read(events)):gmatch '\n|`%+?([^`+]+)%+?` |' do
        listed[topic] = true
    end
    T.ok(listed['log'] and listed['snote.<name>'], 'events page parsed')

    local missing = {}
    for _, f in ipairs(sources()) do
        -- whole literals only: 'snote.' .. name is a family of topics
        for _, pattern in ipairs {'bus%.emit%(%s*[\'"]([^\'"]+)[\'"]%s*,', ':emit%(%s*[\'"]([^\'"]+)[\'"]%s*,'} do
            for topic in f.src:gmatch(pattern) do
                if not listed[topic] then
                    table.insert(missing, f.rel .. ': ' .. topic)
                end
            end
        end
    end
    T.eq(missing, {}, 'topics missing from the events page')
end)

T.run()
