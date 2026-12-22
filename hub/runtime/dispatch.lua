-- Routes and trampolines.
--
-- Native code keeps every callback it is given, across reloads. Each one is
-- a trampoline that looks up its route in HUB.current when it runs, so it
-- always calls the current generation's code. It also catches errors: the
-- client reports an uncaught error by leaving curses mode, so they are
-- logged here instead.

local clock     <const> = require 'hub.runtime.clock'
local fail      <const> = require 'hub.lib.fail'
local scrub     <const> = require 'hub.lib.scrub'
local traceback <const> = require 'hub.lib.traceback'

local M = {}

-- Routes that run what the user does: a key, a click or a paste
local user_routes <const> = {['ui.entry'] = true}

--- Report an error raised by a route. A failure (lib/fail) is logged as
--- one line, not counted as an error, and not raised in strict mode:
--- named for where, or, from what the user did (`own`), such as a key
--- whose action can't be done, its message alone, as the command runner
--- logs one.
---@param where string route or other description
---@param err any message, with a traceback for an error from code
---@param own boolean|nil a failure is of the user's own action
function M.report(where, err, own)
    local current = HUB.current
    local message = fail.message(err)
    if message then
        if not own then message = where .. ': ' .. message end
        local add = current and current.routes['log.add']
        if add then
            add('error', '%s', message)
        else
            io.stderr:write(scrub(message), '\n')
        end
        return
    end
    local report = current and current.routes['log.error']
    if report then
        report(where, err)
    else
        -- line by line, so the traceback keeps its shape
        io.stderr:write(scrub(where), ': ', (string.gsub(tostring(err), '[^\n]+', scrub)), '\n')
    end
    if HUB.boot and HUB.boot.strict then
        error(err, 0)
    end
end

--- Look up a route in the current generation.
---@param route string
---@return function
function M.route(route)
    local f = HUB.current.routes[route]
    if f == nil then
        error('no such route: ' .. route, 2)
    end
    return f
end

-- Call one of the UI's routes, which are there only with a UI, and return
-- what it returns
local function ui_route(route, ...)
    local f = HUB.current.routes[route]
    if f then return f(...) end
end

--- Show a view, for code below the UI. Without a UI nothing happens. An
--- unknown view raises an error.
---@param id string
function M.show_view(id)
    ui_route('ui.show_view', id)
end

--- Show something in the detail pane, for code below the UI. Without a UI
--- nothing happens. An unknown kind raises an error. No event or log line
--- comes of this, so the pane alone holds `data`: a detail can hold a
--- secret.
---@param kind string
---@param net string|nil
---@param data any
function M.open_detail(kind, net, data)
    ui_route('ui.open_detail', kind, net, data)
end

--- The filter of a view, or of the detail pane with id 'detail', as it is
--- being typed or else as saved, for code below the UI; nil without one.
---@param id string
---@return string|nil
function M.filter(id)
    return ui_route('ui.filter', id)
end

--- Add a detail kind to this generation, for a plugin. Without a UI nothing
--- happens. A name already taken raises an error.
---@param kind table a renderer (ui/details/init.lua)
function M.add_detail_kind(kind)
    ui_route('ui.add_detail_kind', kind)
end

--- Record that the client is shutting down: the terminal is restored,
--- so nothing draws again, and native callbacks still arriving are for
--- code that is closing.
function M.shut_down()
    HUB.shut_down = true
end

---@return boolean # true once the client is shutting down
function M.is_shut_down()
    return HUB.shut_down == true
end

--- Draw when something changed and nothing holds drawing back.
function M.flush()
    if HUB.defer_draw then
        HUB.defer_draw = false
        return
    end
    local current = HUB.current
    -- shutdown restored the terminal; drawing would take it back
    if HUB.shut_down then return end
    if HUB.dirty and current then
        local draw = current.routes['ui.draw']
        if draw then
            HUB.dirty = false
            local ok, err = xpcall(draw, traceback)
            HUB.drawn_at = clock.now()
            if not ok then M.report('ui.draw', err) end
        else
            HUB.dirty = false
        end
    end
end

--- Mark the screen as needing a redraw at the end of this native callback.
function M.dirty()
    HUB.dirty = true
end

--- Skip the draw at the end of the current native callback. The screen
--- stays dirty, so the next callback that doesn't defer draws it. The
--- connection callback defers for every MSG whose flush flag is false, so a
--- burst of lines from one read draws once, and runtime/pace.lua limits how
--- often reads draw.
function M.defer_draw()
    HUB.defer_draw = true
end

--- Call a route as an entry point from native code.
function M.enter(route, ...)
    local results = table.pack(xpcall(M.route, traceback, route))
    if results[1] then
        results = table.pack(xpcall(results[2], traceback, ...))
    end
    if not results[1] then M.report(route, results[2], user_routes[route]) end
    M.flush()
    -- what the route returned, for native callers that read it (the httpd
    -- takes its response from them); nothing after an error
    if results[1] then
        return table.unpack(results, 2, results.n)
    end
end

--- Make a callback for native code.
---
--- Bound arguments are passed before the callback's own and MUST be plain
--- data (ids, numbers, strings): they outlive the generation that bound them.
---@param route string
---@param ... string|number|boolean|nil bound arguments
---@return fun(...): any
function M.trampoline(route, ...)
    -- The closure must not capture anything from this module: it outlives
    -- the generation, and the current entry point is found through HUB.
    local bound = table.pack(...)
    if bound.n == 0 then
        return function(...)
            return HUB.current.routes['dispatch.enter'](route, ...)
        end
    end
    return function(...)
        local args = table.pack(...)
        local all = table.move(bound, 1, bound.n, 1, {})
        table.move(args, 1, args.n, bound.n + 1, all)
        return HUB.current.routes['dispatch.enter'](route, table.unpack(all, 1, bound.n + args.n))
    end
end

M.routes = {
    ['dispatch.enter'] = M.enter,
}

--- Install the single native entry point; it never needs replacing.
function M.install_entry()
    if not HUB.entry_installed then
        HUB.entry_installed = true
        snowcone.setmodule(M.trampoline 'ui.entry')
        -- SIGINT, SIGTERM and SIGHUP arrive as on_signal until shutdown
        snowcone.catch_signals(true)
    end
end

return M
