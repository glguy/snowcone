-- The UI's state and what acts on it, shared by the key handlers, the
-- command line and the renderer: the views, their rotation and state,
-- and disabling one that fails; input modes and their editors; the
-- current network and those the status bar shows; the configuration's
-- UI settings; filters; the detail pane; and prompts a task waits on.

local dispatch <const> = require 'hub.runtime.dispatch'
local editor   <const> = require 'hub.ui.editor'
local input_modes <const> = require 'hub.ui.input_modes'
local scrub    <const> = require 'hub.lib.scrub'
local task     <const> = require 'hub.runtime.task'
local traceback <const> = require 'hub.lib.traceback'
local manager  <const> = require 'hub.net.manager'

local M = {}

-- Main view rotation for C-n/C-p per profile. Views that aren't
-- loaded, or need a feature the current network lacks, are skipped.
M.profiles = {
    dashboard = {
        'cliconn', 'connload', 'cliexit', 'exitload', 'bans', 'channels', 'netcount', 'watches',
        'console', 'networks', 'status',
    },
    chat = {'buffer', 'console', 'networks', 'status'},
    all = {
        'cliconn', 'connload', 'cliexit', 'exitload', 'bans', 'channels', 'netcount', 'watches',
        'console', 'buffer', 'networks', 'status',
    },
}

---@class hub.Prompt
---@field task integer the asking task's id
---@field label string
---@field net string|nil

---@class hub.InputState
---@field mode 'command'|'filter'|'talk'|'quiet'|'action'|'notice'|'password'|nil
---@field mode_before_prompt string|false|nil the mode to go back
--- to after the prompts (false for none); nil when no prompt is shown
---@field editor hub.Editor
---@field secret hub.Editor for prompts
---@field prompts hub.Prompt[] from tasks, oldest first
---@field prompt_shown any|false the task of the prompt shown, false for none
---@field filter_target string|nil what filter mode filters: a view id, or
--- 'detail' for the detail pane
---@field layer hub.LayerState|nil the key layer on, if any (M.start_layer)

--- What a key layer keeps while it is on, its name and fields of its own.
---@class hub.LayerState
---@field name string

--- A key layer: keys that come before those of the input mode for a
--- while. The rules are the same for every one (ui/init.lua): a key it
--- binds acts, text goes to its text or does nothing, and any other key
--- ends it and then acts as usual. A paste is text when it has text, and
--- else ends it and goes into the line. A click ends it, unless in the
--- pane it goes with. It ends with the input mode, and when the detail
--- pane shows something other than its detail. Ended by anything but a
--- key, it is canceled.
---@class hub.Layer
---@field name string
---@field heading string over its keys in the key listing
---@field label string|fun(): string beside the mode on the status bar
---@field keys hub.Binding[]
---@field available fun(): any whether the input mode has it
---@field once boolean|nil it ends with the next key, bound or not
---@field detail string|nil the detail kind it goes with
---@field text nil|fun(text: string)
---@field leave nil|fun(state: hub.LayerState, cancel: boolean|nil) called
--- once it has ended; with `cancel`, when what it was doing is given up

---@class hub.UiState
---@field profile string
---@field view string the shown view's id
---@field views table<string, hub.ViewState> by view id
---@field frame integer frames drawn, so a view can tell whether it was
--- drawn in the one before
---@field input hub.InputState
---@field current_net string|nil the network chosen for net-scoped views
---@field profile_configured string|nil ui.profile from configuration, last applied
---@field detail hub.Detail|nil shown in the detail pane
---@field detail_back hub.Detail[]|nil what the detail pane showed before what
--- it shows, newest last, for [BACK]

function M.init_state(S)
    local ui = S.ui or {}
    S.ui = ui
    ui.profile = ui.profile or 'all'
    ui.view = ui.view or 'status'
    ui.views = ui.views or {}
    ui.frame = ui.frame or 0
    ui.input = ui.input or {}
    ui.input.editor = ui.input.editor or editor.new()
    -- Secrets get their own editor: a half-typed command survives a prompt,
    -- and nothing typed here reaches the history
    ui.input.secret = ui.input.secret or editor.new()
    ui.input.prompts = ui.input.prompts or {}
end

-- Networks ===========================================================

--- Network ids in configuration order.
M.net_ids = manager.ids

--- The networks the status bar shows, in configuration order: those not
--- shelved, and the current one even when it is.
---@return string[]
function M.bar_net_ids()
    local current = HUB.state.ui.current_net
    local ids = {}
    for _, id in ipairs(manager.ids()) do
        if not HUB.state.nets[id].shelved or id == current then
            table.insert(ids, id)
        end
    end
    return ids
end

-- The first network not shelved, in configuration order, or nil
local function first_unshelved()
    for _, id in ipairs(manager.ids()) do
        if not HUB.state.nets[id].shelved then return id end
    end
end

--- The network that net-scoped views and commands act on: the chosen one
--- if it still exists, else the first not shelved, else none.
---@return string|nil
function M.current_net()
    local nets = HUB.state.nets or {}
    local id = HUB.state.ui.current_net
    if id and nets[id] then return id end
    local first = first_unshelved()
    HUB.state.ui.current_net = first
    return first
end

function M.set_current_net(id)
    if not HUB.state.nets[id] then
        error('no such network: ' .. tostring(id), 0)
    end
    if HUB.state.ui.current_net ~= id then
        -- a network's views show another network's entries now: their
        -- scroll and pin mean nothing there
        for view_id, view in pairs(HUB.current.views) do
            if view.scope == 'net' then
                local vs = HUB.state.ui.views[view_id]
                if vs then
                    vs.scroll = 0
                    vs.pin = nil
                end
            end
        end
    end
    HUB.state.ui.current_net = id
    M.ensure_usable_view()
    dispatch.dirty()
end

--- A network was shelved: when it is the current one, move to the first
--- network not shelved, or to none.
---@param id string
function M.net_shelved(id)
    if HUB.state.ui.current_net ~= id then return end
    local next_id = first_unshelved()
    if next_id then
        M.set_current_net(next_id)
    else
        HUB.state.ui.current_net = nil
        M.ensure_usable_view()
        dispatch.dirty()
    end
end

-- Configuration ======================================================

--- Follow ui.profile from configuration when it changes; /profile can
--- override it until the configured value changes again.
function M.apply_config(cfg)
    local ui = HUB.state.ui
    local profile = cfg.ui and cfg.ui.profile or 'all'
    if ui.profile_configured ~= profile then
        ui.profile_configured = profile
        ui.profile = profile
    end
end

--- Whether a view can show anything for a network: a view with a
--- `feature` needs the network to have it.
function M.usable(view, net)
    return view.feature == nil or net ~= nil and manager.enabled(net, view.feature)
end

--- The views of the current profile's rotation that exist and that the
--- current network has the features for, for C-n/C-p and the
--- function keys (which renumber with the network).
---@return string[]
function M.rotation()
    local views, net = HUB.current.views, M.current_net()
    local order = {}
    for _, id in ipairs(M.profiles[HUB.state.ui.profile] or M.profiles.all) do
        local view = views[id]
        if view and M.usable(view, net) then
            table.insert(order, id)
        end
    end
    return order
end

--- The view to open with: the first of the rotation for a feature the
--- current network has (cliconn with server notices, buffer with only
--- chat), else the first that needs no feature.
function M.first_view()
    local views = HUB.current.views
    local general
    for _, id in ipairs(M.rotation()) do
        if views[id].feature then return id end
        general = general or id
    end
    return general or 'status'
end

--- Move to the first view when the current one needs a feature the
--- current network lacks, as after switching networks or a reload that
--- changed a network's features.
function M.ensure_usable_view()
    local view = HUB.current.views[HUB.state.ui.view]
    if view and not M.usable(view, M.current_net()) then
        M.set_view(M.first_view())
    end
end

--- The current view record, falling back to status when it is missing
--- (for example after a reload that dropped the view).
function M.current_view()
    local views = HUB.current.views
    return views[HUB.state.ui.view] or views.status
end

--- Call f(...) and return what it returns; when it raises, call
--- failed(record, err) and return nothing.
---@param failed fun(record: table, err: any)
---@param record table the view or detail kind f belongs to
---@param f function
function M.attempt(failed, record, f, ...)
    local results = table.pack(xpcall(f, traceback, ...))
    if results[1] then
        return table.unpack(results, 2, results.n)
    end
    failed(record, results[2])
end

--- What a view or detail kind that failed draws in its place.
---@param name string
---@return fun(ctx: table, win: ncurses.Window)
function M.failed_render(name)
    return function(_, win)
        win:waddstr(scrub(name), ' failed; see /status. /reload tries again.\n')
    end
end

--- Disable a view that failed to draw, which would otherwise fail every
--- frame: a stand-in takes its place in this generation, so nothing else
--- needs to know, and a reload brings the view back. Reported once, last,
--- since strict mode raises.
---@param view table
---@param err any
function M.disable_view(view, err)
    local views = HUB.current.views
    if views[view.id] ~= view then return end -- disabled already this frame
    views[view.id] = {
        id = view.id,
        title = view.title,
        scope = view.scope,
        feature = view.feature,
        command = view.command,
        render = M.failed_render(view.title or view.id),
    }
    dispatch.dirty()
    dispatch.report(view.origin or ('view ' .. view.id), err)
end

--- Report a key handler's failure. A key doesn't fail again by itself, and
--- may fail for a reason that passes, so its view or kind stays.
---@param record table a view or detail kind
---@param err any
function M.key_failed(record, err)
    dispatch.report(record.origin or ('key in ' .. (record.id or record.kind)), err, true)
end

--- Report a click's failure, which leaves its view or kind as a key's does.
---@param record table a view or detail kind
---@param err any
function M.click_failed(record, err)
    dispatch.report(record.origin or ('click in ' .. (record.id or record.kind)), err, true)
end

--- A view's persistent state. Views keep their own fields here too.
---@class hub.ViewState
---@field scroll integer
---@field hscroll integer
---@field page integer|nil rows a page key moves, set by the renderer
---@field max_scroll integer|nil set by the renderer
---@field cut boolean|nil whether the last frame of a view of a rolling log cut a row at the right edge (ui/draw.lua)
---@field pin integer|nil entry number that holds a rotating log still (ui/draw.lua)
---@field rolling table<hub.OrderedMap, hub.Rotation>|nil what the last frame drew of each map, weak-keyed (ui/draw.lua)
---@field realign boolean|nil asks the next frame to lay a rolling log out from the top (ui/draw.lua)
---@field filter string|nil the saved filter
---@field expanded table<string, boolean>|nil open lists (ui/fields.lua)
---@field sorts hub.TableSorts|nil the order chosen for each table (ui/table.lua)
---@field [string] any

--- Persistent state of a view, created on first use.
---@param id string
---@return hub.ViewState
function M.view_state(id)
    local views = HUB.state.ui.views
    local vs = views[id]
    if vs == nil then
        vs = {scroll = 0, hscroll = 0}
        views[id] = vs
    end
    return vs
end

function M.set_view(id)
    local ui = HUB.state.ui
    if ui.view ~= id then
        ui.view = id
        local vs = M.view_state(id)
        vs.scroll = 0
        vs.pin = nil
        vs.hscroll = 0
    end
    dispatch.dirty()
end

local function step_view(delta)
    local order = M.rotation()
    if #order == 0 then return end
    local current
    for i, id in ipairs(order) do
        if id == HUB.state.ui.view then current = i end
    end
    if current then
        M.set_view(order[(current - 1 + delta) % #order + 1])
    else
        M.set_view(order[1])
    end
end

function M.next_view() step_view(1) end
function M.prev_view() step_view(-1) end

--- What the current input mode is, or nil outside one.
---@return hub.InputMode|nil
function M.input_mode()
    return input_modes[HUB.state.ui.input.mode]
end

---@return string|nil # the name of the current input mode's history, if
--- it has one
function M.input_history()
    local mode = M.input_mode()
    return mode and mode.history
end

---@return hub.Editor # the editor record for the current input mode,
--- using that mode's history when it has one
function M.editor()
    local input = HUB.state.ui.input
    if input.mode == 'password' then
        return input.secret
    end
    local history = M.input_history()
    if history then editor.use_history(input.editor, history) end
    return input.editor
end

---@param mode string|nil
function M.set_input_mode(mode)
    local input = HUB.state.ui.input
    M.end_layer(true)
    input.mode = mode
    if mode ~= 'filter' then input.filter_target = nil end
    dispatch.dirty()
end

-- Key layers =========================================================

--- The key layers by name, which ui/keymap.lua adds.
---@type table<string, hub.Layer>
M.layers = {}

--- The key layer that is on, or nil, and what it keeps.
---@return hub.Layer|nil
---@return hub.LayerState|nil
function M.layer()
    local state = HUB.state.ui.input.layer
    if state then return M.layers[state.name], state end
end

--- Turn a key layer on, ending any other.
---@param name string
---@param state table|nil what it keeps
function M.start_layer(name, state)
    M.end_layer()
    state = state or {}
    state.name = name
    HUB.state.ui.input.layer = state
    dispatch.dirty()
end

--- End the key layer that is on, if any.
---@param cancel boolean|nil give up what it was doing, as when something
--- other than a key ends it
function M.end_layer(cancel)
    local layer, state = M.layer()
    if not layer then return end
    ---@cast state -nil a layer has one
    HUB.state.ui.input.layer = nil
    if layer.leave then layer.leave(state, cancel) end
    dispatch.dirty()
end

-- After the detail pane changes: a layer that goes with what it showed
-- ends
local function detail_changed()
    local layer = M.layer()
    local detail = HUB.state.ui.detail
    if layer and layer.detail and not (detail and detail.kind == layer.detail) then M.end_layer(true) end
    dispatch.dirty()
end

-- Filters ============================================================

--- The filter for a view, or for the detail pane with id 'detail': what
--- is being typed in filter mode for it, else its saved filter.
---@param id string view id, or 'detail'
---@return string|nil
function M.filter(id)
    local input = HUB.state.ui.input
    if input.mode == 'filter' and (input.filter_target or HUB.state.ui.view) == id then
        local text = editor.content(input.editor)
        if text ~= '' then return text end
        return nil
    end
    if id == 'detail' then
        local detail = M.detail()
        return detail and detail.filter
    end
    return M.view_state(id).filter
end

---@param id string view id, or 'detail'
---@param pattern string|nil
function M.set_filter(id, pattern)
    if pattern == '' then pattern = nil end
    if id == 'detail' then
        local detail = M.detail()
        if detail then detail.filter = pattern end
    else
        M.view_state(id).filter = pattern
    end
    dispatch.dirty()
end

--- Start filter mode for a view, or for the detail pane ('detail').
---@param id string
function M.start_filter(id)
    HUB.state.ui.input.filter_target = id
    M.set_input_mode 'filter'
end

-- Detail pane ========================================================

--- What the detail pane shows, above the view: one record for the client,
--- drawn by the renderer for its kind (ui/details/). It doubles as the
--- pane's view state, so it keeps the scroll and whatever the renderer
--- keeps.
---@class hub.Detail: hub.ViewState
---@field kind string names the renderer
---@field net string|nil the network it is about
---@field data any what the renderer shows

-- How many details [BACK] can return through: a pane left open while
-- replies come would otherwise keep them all
local back_limit <const> = 20

-- Whether a detail shows this already: the same data, or a table of the
-- same fields, such as the {name} of a nick or a command
local function shows(detail, kind, net, data)
    if detail.kind ~= kind or detail.net ~= net then return false end
    local shown = detail.data
    if rawequal(shown, data) then return true end
    if type(shown) ~= 'table' or type(data) ~= 'table' then return false end
    for k, v in next, shown do
        if not rawequal(v, rawget(data, k)) then return false end
    end
    for k in next, data do
        if rawget(shown, k) == nil then return false end
    end
    return true
end

--- Show something in the detail pane in place of what it shows, which
--- [BACK] doesn't return to: for stepping through a list.
---@param kind string
---@param net string|nil
---@param data any
function M.replace_detail(kind, net, data)
    HUB.state.ui.detail = {kind = kind, net = net, data = data, scroll = 0, hscroll = 0}
    detail_changed()
end

--- Show something in the detail pane. [BACK] returns to what the pane
--- showed, as it was left, whatever opened this: a click, a command or a
--- reply. Opening what it shows already starts that afresh, and adds
--- nothing to go back to.
---@param kind string
---@param net string|nil
---@param data any
function M.open_detail(kind, net, data)
    local ui = HUB.state.ui
    local detail = ui.detail
    if detail and not shows(detail, kind, net, data) then
        local back = ui.detail_back or {}
        ui.detail_back = back
        table.insert(back, detail)
        if #back > back_limit then table.remove(back, 1) end
    end
    M.replace_detail(kind, net, data)
end

--- Whether the detail pane has something to go back to.
---@return boolean
function M.can_go_back()
    return HUB.state.ui.detail_back ~= nil
end

--- Show again what the detail pane showed before.
function M.back_detail()
    local ui = HUB.state.ui
    local back = ui.detail_back
    if not back then return end
    ui.detail = table.remove(back)
    if not back[1] then ui.detail_back = nil end
    detail_changed()
end

function M.close_detail()
    HUB.state.ui.detail = nil
    HUB.state.ui.detail_back = nil
    detail_changed()
end

--- Leave what the detail pane shows, done with it: back to what it
--- showed before, or closed when that is nothing.
function M.leave_detail()
    if M.can_go_back() then M.back_detail() else M.close_detail() end
end

---@return hub.Detail|nil
function M.detail()
    return HUB.state.ui.detail
end

-- Prompts ============================================================

-- Drop prompts whose task is gone, then show the oldest. What was typed
-- for one prompt, kills included, never reaches another.
local function next_prompt()
    local input = HUB.state.ui.input
    local prompts = input.prompts
    while prompts[1] and not task.alive(prompts[1].task) do
        table.remove(prompts, 1)
    end
    local prompt = prompts[1]
    if prompt and input.mode ~= 'password' then
        M.end_layer(true)
        input.mode_before_prompt = input.mode or false
        input.mode = 'password'
    elseif not prompt and input.mode == 'password' then
        input.mode = input.mode_before_prompt or nil
        input.mode_before_prompt = nil
    end
    local shown = prompt and prompt.task or false
    if input.prompt_shown ~= shown then
        input.prompt_shown = shown
        editor.forget(input.secret)
    end
    dispatch.dirty()
end

---@return hub.Prompt|nil # the prompt being answered
function M.current_prompt()
    local input = HUB.state.ui.input
    if input.mode == 'password' then
        return input.prompts[1]
    end
end

--- Queue a prompt from the task.prompt event.
function M.add_prompt(ev)
    table.insert(HUB.state.ui.input.prompts, {task = ev.task, label = ev.label, net = ev.net})
    next_prompt()
end

--- Answer the current prompt; nil aborts it.
function M.answer_prompt(text)
    local input = HUB.state.ui.input
    local prompt = table.remove(input.prompts, 1)
    editor.forget(input.secret)
    input.mode = input.mode_before_prompt or nil
    input.mode_before_prompt = nil
    if prompt then
        task.answer(prompt.task, text)
    end
    next_prompt()
end

--- Show the next prompt if one is waiting.
M.check_prompts = next_prompt

M.routes = {
    ['ui.set_current_net'] = M.set_current_net,
}

return M
