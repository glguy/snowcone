-- Module loader and the reload procedure.
--
-- Every reload makes a new generation with its own module cache, so the new
-- code loads beside the old code and replaces it only once all of it has
-- loaded. Penlight and native libraries go through the real `require` and
-- are shared by all generations.

local M = {}

local prefix <const> = 'hub.'

local enoent <const> = 2 -- errno: no such file

-- The file of a module: hub.x is x.lua, or x/init.lua for a directory
---@param base string its path without the extension
---@return string|nil filename
---@return string error
local function find_module(base)
    local tried = {base .. '.lua', base .. '/init.lua'}
    for _, filename in ipairs(tried) do
        local f, err, code = io.open(filename)
        if f then
            f:close()
            return filename, ''
        end
        if code ~= enoent then return nil, tostring(err) end
    end
    return nil, 'no file ' .. table.concat(tried, ' or ')
end

--- Make a fresh module cache rooted at the hub directory.
---@param root string directory holding init.lua
---@param overrides table<string, string|function>|nil source or chunk by module name
---@return hub.Generation
function M.new_generation(root, overrides)
    ---@class hub.Generation
    ---@field root string
    ---@field loaded table<string, any> results of the modules required so far
    ---@field env table the environment every module runs in
    local gen = {root = root, loaded = {}}
    overrides = overrides or {}

    -- One environment serves every module of the generation. It reads
    -- through to _G and refuses new globals, so a stray assignment fails
    -- at runtime as well as in luacheck.
    local env = setmetatable({}, {
        __index = _G,
        __newindex = function(_, k)
            error('assignment to undeclared global: ' .. tostring(k), 2)
        end,
    })

    local loading <const> = {}

    -- Error handler for a module's chunk: the traceback is taken here,
    -- while the functions that failed are still on the stack. Until
    -- lib/traceback has loaded, the error is passed on as it is.
    local function traced(err)
        local traceback = gen.loaded['hub.lib.traceback']
        if traceback then return traceback(err) end
        return err
    end

    ---@param name string
    ---@return any ...
    function gen.require(name)
        if name:sub(1, #prefix) ~= prefix then
            return require(name)
        end

        local m = gen.loaded[name]
        if m ~= nil then return m end
        if loading[name] then
            error('circular require: ' .. name, 2)
        end

        local chunk
        local override = overrides[name]
        if type(override) == 'function' then
            chunk = override
        else
            local base = root .. '/' .. name:sub(#prefix + 1):gsub('%.', '/')
            local source = override
            local err
            if source then
                -- named as the file it stands for: '@' keeps a long
                -- name's end, .lua and all, in positions (lib/positioned)
                chunk, err = load(source, '@' .. base .. '.lua', 't', env)
            else
                local filename, why = find_module(base)
                if not filename then
                    -- at the require that asked for it
                    error(string.format('module %s not found: %s', name, why), 2)
                end
                chunk, err = loadfile(filename, 't', env)
            end
            if not chunk then error(err, 0) end
        end

        loading[name] = true
        local ok, result = xpcall(chunk, traced, name)
        loading[name] = nil
        if not ok then error(result, 0) end
        if result == nil then result = true end
        gen.loaded[name] = result
        return result
    end

    rawset(env, 'require', gen.require)
    gen.env = env
    return gen
end

--- Options of reload. The first load's ui, tick, strict, echo, args,
--- config and transport are kept in HUB.boot for later reloads; overrides,
--- modules and config apply to the one load.
---@class hub.ReloadOptions
---@field init string|nil path of init.lua (default: arg[0]), read by init.lua
---@field root string|nil the hub directory (default: the directory of init)
---@field ui boolean|nil false runs without a terminal (default: ncurses is present)
---@field tick boolean|nil false skips the 1 Hz timer (default: same as ui)
---@field strict boolean|nil true re-raises errors from routes and subscribers
--- after logging them, so headless tests fail (a failed reload still just
--- returns false)
---@field echo boolean|nil true prints log lines to stdout
---@field args string[]|nil command line arguments for configuration (default: arg)
---@field config table|nil raw configuration table to use instead of reading a file
---@field config_file string|nil configuration file to read from now on (/reload)
---@field transport {connect: fun(...): snowcone.Connection}|nil replaces snowcone.connect
---@field overrides table<string, string|function>|nil source or chunk by module
--- name, replacing files on disk
---@field modules string[]|nil extra module names loaded after the standard ones

---@class hub.Boot
---@field root string
---@field init string path of init.lua
---@field ui boolean
---@field tick boolean
---@field strict boolean
---@field echo boolean
---@field args string[]
---@field config table|nil
---@field transport {connect: fun(...): snowcone.Connection}|nil

--- The one global, which survives reloads. state, current and boot are
--- for every layer, by their own rules (docs/modules/ROOT/pages/internals/runtime.adoc); each other
--- field is its owner's, named here, and only its owner's layer uses it
--- (tests/hub/test-structure.lua).
---@class hub.Root
---@field state hub.State
---@field resources table native handles (runtime/resources.lua)
---@field tasks table<integer, hub.Task> live tasks by id (runtime/task.lua)
---@field current hub.Current|nil the active generation
---@field generation integer id of the active generation (runtime/loader.lua)
---@field boot hub.Boot
---@field task_next_id integer|nil (runtime/task.lua)
---@field tty_holder integer|nil the task whose child has the terminal (runtime/tty.lua)
---@field tty_queue integer[]|nil tasks waiting for the terminal, in the order they asked (runtime/tty.lua)
---@field tty_unfocused true|nil the terminal said it lost focus (runtime/tty.lua)
---@field tty_title string|nil the window title last written (runtime/tty.lua)
---@field tty_held string[]|nil escapes waiting for a child to give the terminal back (runtime/tty.lua)
---@field dirty boolean|nil the screen needs drawing (runtime/dispatch.lua)
---@field defer_draw boolean|nil (runtime/dispatch.lua)
---@field drawn_at number|nil clock when the screen was last drawn (runtime/dispatch.lua)
---@field draw_timer integer|nil resource id of the timer for a held draw (runtime/pace.lua)
---@field entry_installed boolean|nil (runtime/dispatch.lua)
---@field errors {total: integer, by_origin: table<string, integer>}|nil (runtime/log.lua)
---@field last_reload {at: integer, ok: boolean, error: string|nil}|nil how the
--- last load ended (runtime/loader.lua)
---@field config_file string|nil configuration file chosen by /reload (app.lua)
---@field plugins_started string[]|nil (features/plugins)
---@field quitting boolean|nil quitting began (app.lua)
---@field shut_down boolean|nil shutting down (runtime/dispatch.lua)
---@field nets_closing boolean|nil every network was told to close, for
--- quitting or shutdown, so none reconnects (net/manager.lua)

-- Record how the last load ended, for /client
local function record(ok, err)
    HUB.last_reload = {at = os.time(), ok = ok, error = err and tostring(err):match '^[^\n]*' or nil}
end

--- How the last load ended: when, whether it succeeded, and the first
--- line of its error if not. nil before the first ends.
---@return {at: integer, ok: boolean, error: string|nil}|nil
function M.last_reload()
    return HUB.last_reload
end

--- Record that a reload failed, and have the current generation report it.
--- If reporting fails too, stderr is what's left.
---@param err any
function M.failed(err)
    record(false, err)
    local ok, err2 = xpcall(HUB.current.routes['app.reload_failed'], debug.traceback, err)
    if not ok then
        io.stderr:write('reload failed: ', tostring(err), '\nreporting it failed: ', tostring(err2), '\n')
    end
end

-- For init.lua, when this file can't be loaded again
M.routes = {
    ['loader.failed'] = M.failed,
}

--- Load a new generation and make it current, or leave the old one running.
--- One that fails as it activates stays current, and reports its failure.
--- A first load that fails raises, with the client shut down.
---@param root string the hub directory
---@param init string path of init.lua
---@param app string name of the module that builds a generation
---@param opts hub.ReloadOptions
---@return boolean ok
---@return string|nil error
function M.reload(root, init, app, opts)
    ---@type hub.Root
    HUB = HUB or {
        state = nil,
        resources = {},
        tasks = {},
        current = nil,
        generation = 0,
    }

    if not HUB.boot then
        local ui = opts.ui
        if ui == nil then ui = ncurses ~= nil end
        local tick = opts.tick
        if tick == nil then tick = ui end
        HUB.boot = {
            root = root,
            init = init,
            ui = ui,
            tick = tick,
            strict = opts.strict or false,
            echo = opts.echo or false,
            args = opts.args or arg or {},
            -- raw configuration instead of a file, and a fake transport (tests)
            config = opts.config,
            transport = opts.transport,
        }
    end

    local first <const> = HUB.current == nil
    local gen <const> = M.new_generation(root, opts.overrides)
    -- the generation's own once it loads: errors raised at level 0, such
    -- as configuration errors, need no traceback
    local traceback = debug.traceback
    local function handler(err) return traceback(err) end

    local ok, new = xpcall(function()
        traceback = gen.require 'hub.lib.traceback'
        return gen.require(app).build(gen, opts)
    end, handler)

    if not ok then
        if not first then
            -- the old generation keeps running and reports the failure
            M.failed(new)
            return false, new
        end
        -- Nothing is running to show the error; let the client report it
        snowcone.shutdown()
        error(new, 0)
    end

    HUB.generation = HUB.generation + 1
    new.id = HUB.generation
    HUB.current = new
    local activated, err = xpcall(new.routes['app.activate'], handler, first)
    if not activated then
        if first then
            -- nothing is drawing or reading input yet to show it, and
            -- what activation started would keep the client running
            local stopped, err2 = xpcall(new.routes['app.shutdown'], handler)
            if not stopped then
                snowcone.shutdown()
                io.stderr:write('shutting down failed: ', tostring(err2), '\n')
            end
            error(err, 0)
        end
        M.failed(err)
        return false, err
    end
    record(true)
    return true
end

return M
