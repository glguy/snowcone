-- Terminal UI: layout, the draw function and the native entry points.
-- Only this layer touches ncurses.
--
-- Windows are handles, not data, so each generation makes its own when it
-- becomes current and on every resize.

local bindings  <const> = require 'hub.lib.bindings'
local chat      <const> = require 'hub.features.chat'
local clicks    <const> = require 'hub.ui.clicks'
local completion <const> = require 'hub.lib.complete'
local control   <const> = require 'hub.ui.control'
local details   <const> = require 'hub.ui.details'
local draw      <const> = require 'hub.ui.draw'
local editor    <const> = require 'hub.ui.editor'
local fail      <const> = require 'hub.lib.fail'
local keymap    <const> = require 'hub.ui.keymap'
local pads      <const> = require 'hub.ui.pads'
local scrub     <const> = require 'hub.lib.scrub'
local statusbar <const> = require 'hub.ui.statusbar'
local talk      <const> = require 'hub.ui.talk'
local termtitle <const> = require 'hub.ui.termtitle'
local dispatch  <const> = require 'hub.runtime.dispatch'
local loader    <const> = require 'hub.runtime.loader'
local log       <const> = require 'hub.runtime.log'
local traceback <const> = require 'hub.lib.traceback'
local tty       <const> = require 'hub.runtime.tty'

local M = {}

local pad_width <const> = pads.width

local layout = {textbox_offset = 0, textbox_width = 0, detail_rows = 0}

-- The key listing is a detail kind above keymap, which needs the others
details.kinds.bindings = require 'hub.ui.key_listing'

-- Replace a window with a new one, made before the old one goes, so a
-- failure leaves the old one usable
local function replace(key, make, ...)
    local new = make(...)
    local old = layout[key] --[[@as ncurses.Window|nil]]
    if old then old:delwin() end
    layout[key] = new
end

-- Cells of the input line's pad, at first
local textbox_min <const> = 1024

-- Windows are at least a row and a column, however small the terminal
local function make_layout()
    local rows = math.max(1, tty_height - 1)
    local cols = math.max(1, tty_width)
    replace('main_pad', ncurses.newpad, rows, pad_width)

    -- the detail pane and document views wrap at the terminal's width,
    -- unless wide, and grow downward
    replace('detail_pad', ncurses.newpad, rows, cols)
    replace('document_pad', ncurses.newpad, rows, cols)

    replace('input_win', ncurses.newwin, 1, cols, math.max(0, tty_height - 1), 0)

    replace('textbox_pad', ncurses.newpad, 1, textbox_min)
    layout.textbox_width = textbox_min
end

-- The input line's pad is as wide as the line drawn needs, by a bound
-- with room to spare: no byte draws as more than two cells
local function fit_textbox()
    local ed = control.editor()
    local needed = #editor.content(ed) * 4 + 16
    if needed > layout.textbox_width then
        local width = math.max(needed, layout.textbox_width * 2)
        replace('textbox_pad', ncurses.newpad, 1, width)
        layout.textbox_width = width
    end
end

--- Context handed to a view's render, keypress and status functions.
--- What a view's render and key handlers get.
---@class hub.ViewContext
---@field id string the view's id
---@field vs hub.ViewState
---@field net string|nil the current network
---@field rows integer
---@field cols integer
---@field add_click fun(y: integer, lo: integer, hi: integer, action: fun())
---@field add_button fun(win: ncurses.Window, text: string, action: fun(), plain: boolean|nil)
---@field add_disclosure fun(win: ncurses.Window, open: boolean|nil, text: string, action: fun()) ▸ or ▾
--- and text, to fold or open rows under it
---@field add_chip fun(win: ncurses.Window, label: string, action: fun(), role: hub.ChipRole|nil)
---@field add_segments fun(win: ncurses.Window, segments: {label: string, action: fun(), on: boolean|nil}[])
---@field chip_gap fun(win: ncurses.Window) the gap between two chips side by side
---@field keep_heading fun(win: ncurses.Window, row: integer|nil) the row at the
--- cursor, or `row`, is a heading (a table's, or a section's from
--- fields.heading), kept on the top row while the rows under it scroll;
--- only a document view's are kept
---@field fragment fun(win: ncurses.Window, bg: integer|nil)|nil starts a fragment of the
--- status bar, while a view draws its status (ui/statusbar.lua)

-- The view gets the rows below the detail pane
---@return hub.ViewContext
local function view_context(view)
    return {
        id = view.id,
        vs = control.view_state(view.id),
        net = control.current_net(),
        rows = tty_height - 1 - layout.detail_rows,
        cols = tty_width,
        add_click = clicks.add,
        add_button = clicks.button,
        add_disclosure = clicks.disclosure,
        add_chip = clicks.chip,
        add_segments = clicks.segments,
        chip_gap = clicks.chip_gap,
        keep_heading = function() end,
    }
end

-- Render a document view into its pad, shown from row vs.scroll on the
-- screen rows from `at`. Once a heading the view keeps (ctx.keep_heading)
-- has scrolled off, the last of them above the rows shown takes the top
-- row, over the rest, as a detail kind's pinned row does. A wide view's
-- rows don't wrap: it is drawn across the pad's width and shown from
-- column vs.hscroll, its kept heading too. Returns the refresh to do.
local function render_document(view, ctx, at)
    local pad, vs, rows = layout.document_pad, ctx.vs, ctx.rows
    local width = view.wide and pad_width or tty_width
    local hscroll = view.wide and math.max(0, math.min(vs.hscroll or 0, pad_width - tty_width)) or 0
    vs.hscroll = hscroll
    local headings = {}
    ctx.keep_heading = function(win, row) table.insert(headings, row or (ncurses.getyx(win))) end
    local used = pads.draw_grown(pad, width, function(win)
        headings = {}
        view.render(ctx, win)
    end)

    -- a kept heading leaves one fewer row to page, so the last row still
    -- shows under it
    local can_pin = headings[1] ~= nil and rows >= 2 and used > rows
    pads.set_paging(vs, used, can_pin and rows - 1 or rows)
    local top = vs.scroll
    local pin
    if can_pin then
        for _, y in ipairs(headings) do
            if y > top then break end
            pin = y
        end
        -- one on the first row shown is in sight already
        if pin == top then pin = nil end
    end
    local first = pin and at + 1 or at
    -- the kept heading's clicks too, a table's sort buttons
    if pin then clicks.place(pin, 1, at, hscroll, true) end
    clicks.place(top, pin and rows - 1 or rows, first, hscroll)

    return function()
        if pin then pad:pnoutrefresh(pin, hscroll, at, 0, at, tty_width - 1) end
        pad:pnoutrefresh(top, hscroll, first, 0, tty_height - 2, tty_width - 1)
    end
end

-- Draw a view into its pad. Returns the refresh to do.
local function draw_view(view, ctx, at)
    if view.document then
        return render_document(view, ctx, at)
    end
    local main_pad = layout.main_pad
    draw.normal(main_pad)
    view.render(ctx, main_pad)
    local hscroll = math.max(0, math.min(ctx.vs.hscroll or 0, pad_width - tty_width))
    clicks.place(0, ctx.rows, at, hscroll)
    return function()
        main_pad:pnoutrefresh(0, hscroll, at, 0, tty_height - 2, tty_width - 1)
    end
end

local function render()
    if tty.suspended() then return end

    HUB.state.ui.frame = HUB.state.ui.frame + 1
    clicks.reset()
    fit_textbox()
    local main_pad, input_win, textbox_pad = layout.main_pad, layout.input_win, layout.textbox_pad
    ncurses.erase()
    main_pad:werase()
    input_win:werase()
    textbox_pad:werase()

    -- the detail pane first: the view gets the rows it leaves
    local detail = control.detail()
    local kind = detail and details.kinds[detail.kind]
    if detail and not kind then
        control.close_detail() -- a reload removed its renderer
    end
    local refresh_detail
    layout.detail_rows = 0
    if kind then
        ---@cast detail -nil a kind comes from the detail
        clicks.own(kind)
        local rows, refresh = control.attempt(details.disable_kind, kind,
            details.render, detail, kind, layout.detail_pad)
        if not rows then
            -- disabled: its stand-in, in this frame
            clicks.restart()
            rows, refresh = details.render(detail, details.kinds[detail.kind], layout.detail_pad)
        end
        layout.detail_rows, refresh_detail = rows, refresh
    end
    local at = layout.detail_rows

    local view = control.current_view()
    local ctx = view_context(view)

    clicks.own(view)
    local refresh = control.attempt(control.disable_view, view, draw_view, view, ctx, at)
    if not refresh then
        -- disabled: its stand-in, in this frame
        clicks.restart()
        main_pad:werase()
        view = control.current_view()
        ctx = view_context(view)
        refresh = draw_view(view, ctx, at)
    end

    clicks.own(nil)
    statusbar.draw(input_win, textbox_pad, layout, view, ctx)
    clicks.place(0, 1, tty_height - 1)

    ncurses.noutrefresh()
    if refresh_detail then refresh_detail() end
    refresh()
    ncurses.noutrefresh(input_win)

    if HUB.state.ui.input.mode then
        local _, ix = ncurses.getyx(input_win)
        textbox_pad:pnoutrefresh(0, layout.textbox_offset, tty_height - 1, ix, tty_height - 1, tty_width - 1)
    end
    ncurses.doupdate()
    termtitle.update(view, ctx)
end

-- Draw a frame. When that fails the log can't be shown either, so the
-- bare screen says why in plain text, using no window and none of the
-- drawing code. The next frame tries again.
local function render_or_explain()
    local ok, err = xpcall(render, traceback)
    if ok then return end

    clicks.reset()
    ncurses.erase()
    ncurses.mvaddstr(0, 0, 'The screen could not be drawn: ', scrub(tostring(err):match '^[^\n]*'), '\n')
    local last = loader.last_reload()
    if last and not last.ok then
        ncurses.addstr('\nThe last reload failed: ', scrub(last.error or '?'), '\n')
    end
    ncurses.addstr '\nOnce it is fixed, type /reload or send SIGUSR1.'
    ncurses.noutrefresh()
    ncurses.doupdate()
    error(err, 0)
end

-- Native entry points ================================================

-- Input modes whose line tells its buffer we are typing
local typing_modes <const> = {talk = true, action = true}

-- Tell chat what we are writing and where (chat/typing.lua), after each
-- input event and each second: whatever ended the mode, or moved it to
-- another buffer, ends our typing where it was. A line recalled from
-- history and left as it was is no typing, and neither is a line behind
-- a STATUSMSG prefix or whispered: the channel would see typing it never
-- gets.
local function compose()
    local input = HUB.state.ui.input
    local ed = control.editor()
    local net = typing_modes[input.mode] and control.current_net() or nil
    if net and (talk.statusmsg(net) or talk.settings(net).whisper) then net = nil end
    local target = net and talk.target(net)
    chat.compose(net, target, target and editor.typed(ed) and editor.content(ed) or '')
end

local entry = {}

local function keyboard(key)
    dispatch.dirty()
    local mode = HUB.state.ui.input.mode

    -- searching history, text goes into the search, and a key the search
    -- doesn't take ends it, with the line found, before acting
    local ed = mode and control.editor()
    if ed and ed.search then
        if utf8.len(key) == 1 then
            editor.search_add(ed, key)
            return
        end
        if bindings.press(keymap.search, nil, key) then return end
        editor.search_accept(ed)
    end

    -- text goes to the input box: a key of one character (keys of more
    -- are named, as in keymap)
    if mode and utf8.len(key) == 1 then
        editor.add(control.editor(), utf8.codepoint(key))
        return
    end

    if mode and bindings.press(keymap.input, nil, key) then return end

    -- then the detail pane, and the view, before the global keys
    local detail = control.detail()
    local kind = detail and details.kinds[detail.kind]
    if kind and (kind.keys or kind.keypress) then
        ---@cast detail -nil a kind comes from the detail
        local ctx = details.context(detail, layout.detail_rows)
        if control.attempt(control.key_failed, kind, bindings.offer, kind, ctx, key) then return end
    end

    local view = control.current_view()
    if (view.keys or view.keypress)
        and control.attempt(control.key_failed, view, bindings.offer, view, view_context(view), key)
    then
        return
    end

    bindings.press(keymap.global, nil, key)
end

function entry.on_key(key)
    keyboard(key)
    compose()
end

-- The terminal gained or lost focus
function entry.on_focus(focused)
    tty.set_focus(focused)
    dispatch.dirty()
end

-- A paste over the native limit arrives as nil and its size. Where the
-- text takes several lines its lines go in, blank ones (spaces at most)
-- dropped, the cursor at the end of the first; elsewhere only the first
-- line does.
function entry.on_paste(paste, size)
    if paste == nil then
        log.error('paste', string.format('a paste of %s bytes was discarded (limit 64 KiB)', size))
        dispatch.dirty()
        return
    end
    local mode = HUB.state.ui.input.mode
    local ed = mode and control.editor()
    if ed and ed.search then
        -- searched for as typed, up to its first line break
        local first = paste:match '^[^%z\r\n]*'
        if first ~= '' then editor.search_add(ed, first) end
        dispatch.dirty()
    elseif keymap.takes_lines[mode] then
        -- a line can't hold a NUL
        local lines = {}
        for line in (paste:gsub('%z', ''):gsub('\r\n?', '\n') .. '\n'):gmatch '(.-)\n' do
            if line:find '%S' then table.insert(lines, line) end
        end
        editor.insert_lines(control.editor(), table.concat(lines, '\n'))
        dispatch.dirty()
    elseif mode then
        -- a line can't hold a line break or NUL: the first line goes in
        local first, rest = paste:match '^([^%z\r\n]*)(.*)$'
        if rest:find '[^%z\r\n]' then
            log.add('error', 'paste cut at its first line break')
        end
        editor.insert(control.editor(), first)
        dispatch.dirty()
    end
    compose()
end

-- An action of a view's or detail kind's, its failure reported as theirs
local function click(owner, action, shifted)
    control.attempt(control.click_failed, owner, action, shifted)
end

function entry.on_mouse(y, x, shifted)
    if clicks.hit(y, x, shifted, click) then
        dispatch.dirty()
    end
    compose()
end

-- The wheel scrolls what it is over, the detail pane or else the view,
-- a few lines a notch
function entry.on_wheel(y, _, delta)
    keymap.scroll(y < layout.detail_rows, 0, 3 * delta)
    dispatch.dirty()
end

-- Also after a stop (^Z), which put back the title the terminal had
function entry.on_resize()
    tty.forget_title()
    make_layout()
    dispatch.dirty()
end

-- ^C, kill or a closed terminal: the first starts quitting, the next
-- shuts down at once, and after shutdown the signal ends the process
function entry.on_signal(name)
    log.add('app', 'received %s', name)
    dispatch.route 'app.quit' ()
end

function entry.print(str)
    log.add('print', '%s', str)
end

-- Module interface ===================================================

M.init_state = control.init_state

-- A view module returns a view or a list of views, and may bring commands
-- of its own in `commands` and subscriptions in `subscribe(sub)`, which
-- runs from M.subscribe on each generation's bus. Each view also gets a
-- command that shows it, unless it sets command = false. A view may offer
-- names() too, nicks it shows that Tab adds to its default candidates.
local view_modules <const> = {
    require 'hub.ui.views.bans',
    require 'hub.ui.views.buffer',
    require 'hub.ui.views.channels',
    require 'hub.ui.views.netcount',
    require 'hub.ui.views.watches',
    require 'hub.ui.views.repeats',
    require 'hub.ui.views.console',
    require 'hub.ui.views.help',
    require 'hub.ui.views.networks',
    require 'hub.ui.views.plugins',
    require 'hub.ui.views.session',
    require 'hub.ui.views.client',
    require 'hub.ui.views.status',
    require 'hub.ui.views.recent_conn',
    require 'hub.ui.views.server_load',
    require 'hub.ui.views.simple_load',
}

M.views = {}
M.commands = {
    {
        name = 'filter',
        spec = '$R',
        usage = '[pattern]',
        group = 'client',
        help = 'Show only lines of this view, or of the detail pane, that match; no pattern clears it',
        fn = function(_, pattern)
            control.set_filter(details.filter_target(), pattern)
        end,
    },
    {
        name = 'profile',
        spec = '$g',
        usage = 'dashboard|chat|all',
        group = 'client',
        help = 'Switch the view rotation',
        fn = function(_, name)
            if not control.profiles[name] then
                fail.raise('unknown profile: ' .. name)
            end
            HUB.state.ui.profile = name
            dispatch.dirty()
        end,
        complete = completion.one_of(function()
            local names = {}
            for name in pairs(control.profiles) do table.insert(names, name) end
            return names
        end),
    },
    {
        name = 'net',
        spec = '$g',
        usage = 'network',
        group = 'client',
        help = 'Choose the network that views and commands act on',
        fn = function(_, id)
            if not HUB.state.nets[id] then fail.raise('no such network: ' .. id) end
            control.set_current_net(id)
        end,
        complete = completion.one_of(function()
            local ids = {}
            for id in pairs(HUB.state.nets) do table.insert(ids, id) end
            return ids
        end),
    },
}

for _, m in ipairs(view_modules) do
    for _, view in ipairs(m.id and {m} or m) do
        table.insert(M.views, view)
        -- a view has a command; a network's view's command also takes a
        -- network (/name@network) to show that network's view, and one
        -- for a feature needs it there
        if view.command ~= false then
            local net_scoped = view.scope == 'net'
            table.insert(M.commands, {
                name = view.id,
                spec = '',
                help = 'Show the ' .. view.title .. ' view',
                -- /help lists the views together, by name
                group = 'views',
                scope = net_scoped and 'net' or nil,
                feature = view.feature,
                fn = function(ctx)
                    if net_scoped then control.set_current_net(ctx.net) end
                    control.set_view(view.id)
                end,
            })
        end
    end
    for _, cmd in ipairs(m.commands or {}) do
        table.insert(M.commands, cmd)
    end
end

function M.subscribe(sub)
    sub.on('task.prompt', control.add_prompt)
    sub.on('task.canceled', function() control.check_prompts() end)
    details.subscribe(sub)
    for _, m in ipairs(view_modules) do
        if m.subscribe then m.subscribe(sub) end
    end
    -- the UI decides how to get attention
    sub.on('notify.alert', function(ev)
        if ev.beep then ncurses.beep() end
        if ev.flash then ncurses.flash() end
    end)
    sub.on('chat.message', function() dispatch.dirty() end)
    sub.on('net.shelved', function(ev) control.net_shelved(ev.net) end)
    sub.on('clock.tick', compose)
end

M.routes = {
    ['ui.entry'] = function(ev, ...)
        local f = entry[ev]
        if f then
            f(...)
        else
            log.add('ui', 'unknown native event: %s', ev)
        end
    end,
    ['ui.draw'] = render_or_explain,
    -- for code below the UI, through dispatch.show_view and open_detail
    ['ui.show_view'] = function(id)
        if HUB.current.views[id] == nil then
            error('no such view: ' .. tostring(id), 0)
        end
        control.set_view(id)
    end,
    ['ui.open_detail'] = function(kind, net, data)
        if details.kinds[kind] == nil then
            error('no such detail kind: ' .. tostring(kind), 0)
        end
        control.open_detail(kind, net, data)
    end,
    -- details.kinds is this generation's, so a plugin's kind ends with it
    ['ui.add_detail_kind'] = function(kind)
        if details.kinds[kind.kind] then
            error('detail kind ' .. kind.kind .. ' is already defined', 0)
        end
        details.kinds[kind.kind] = kind
    end,
}
for k, v in pairs(control.routes) do
    M.routes[k] = v
end

function M.activate(first)
    -- the windows first: should the rest fail, there is a screen to say so
    make_layout()
    ncurses.clear()
    dispatch.dirty()
    control.apply_config(HUB.state.config)
    if first then
        control.set_view(control.first_view())
    else
        control.ensure_usable_view()
    end
    control.check_prompts()
end

return M
