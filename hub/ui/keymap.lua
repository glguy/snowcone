-- The input and global key maps (lib/bindings.lua). A key goes, in order,
-- to the input mode (text into the line, then M.input), the detail pane's
-- kind, the view, and last M.global (ui/init.lua).
--
-- M.input, while an input mode is active: editing, history, completion
-- and spelling suggestions, and Enter, which acts as the mode says.
-- M.layers before it, the keys of a while (hub.Layer in ui/control.lua):
-- searching history, the key after C-x, and picking a color.
-- Commands and talking take several lines (ui/input_modes.lua): M-Enter
-- breaks the line, and Enter acts on the first line, leaving the rest,
-- and the mode, for the next Enter.
--
-- M.global: leaving modes and the detail pane (Esc), command and filter
-- modes, the key listing (? and, while typing, M-?), choosing views and
-- networks, scrolling, and the screen itself.

local chat      <const> = require 'hub.features.chat'
local cmdline   <const> = require 'hub.ui.cmdline'
local irc_model <const> = require 'hub.net.irc'
local control   <const> = require 'hub.ui.control'
local details   <const> = require 'hub.ui.details'
local editor    <const> = require 'hub.ui.editor'
local format    <const> = require 'hub.ui.details.format'
local fail      <const> = require 'hub.lib.fail'
local manager   <const> = require 'hub.net.manager'
local pads      <const> = require 'hub.ui.pads'
local plural    <const> = require 'hub.lib.plural'
local scrub     <const> = require 'hub.lib.scrub'
local spell     <const> = require 'hub.runtime.spell'
local dispatch  <const> = require 'hub.runtime.dispatch'
local log       <const> = require 'hub.runtime.log'
local talk      <const> = require 'hub.ui.talk'

local M = {}

-- The current input mode, for what acts only in one
---@return hub.InputMode
local function input_mode()
    return control.input_mode() --[[@as hub.InputMode]]
end

-- Take the first line out of the editor, ending the input mode when
-- nothing is left; the line goes into history when `remember`. Returns
-- whether it was the last.
local function next_line(ed, remember)
    editor.next_line(ed, remember)
    local last = editor.is_empty(ed)
    if last then control.set_input_mode() end
    return last
end

-- Enter in each input mode
local execute = {}

function execute.command()
    local ed = control.editor()
    local text = editor.first_line(ed)
    local blank = text:match '^%s*$' ~= nil
    next_line(ed, not blank)
    if not blank then cmdline.execute(text) end
end

function execute.filter()
    local ed = control.editor()
    control.set_filter(HUB.state.ui.input.filter_target or HUB.state.ui.view, editor.content(ed))
    editor.reset(ed)
    control.set_input_mode()
end

-- Send the first line to the shown buffer with say(net, target, text,
-- tags), as its talk settings have it (ui/talk.lua), which clear when the
-- last line ends the mode, sent or not. A line others would get only
-- part of, or with a tag the server refuses, stays to be changed: a
-- failure (lib/fail), as say's own refusals of the text are.
local function talk_with(say)
    local ed = control.editor()
    local text = editor.first_line(ed)
    local net = control.current_net()
    local target, tags
    if net then target, tags = talk.destination(net) end
    local over = net and select(2, talk.overflow(net, HUB.state.ui.input.mode, text))
    if over then
        fail.raise('not sent: the line is too long by ' .. plural(over, 'byte'))
    end
    if target and text ~= '' then
        ---@cast net -nil there is a target only with a network
        for tag in pairs(tags) do
            local refusal = chat.client_tag_refusal(net, tag)
            if refusal then fail.raise('not sent: ' .. refusal) end
        end
    end
    local last = next_line(ed, text ~= '')
    if last and net then talk.clear_settings(net) end
    if text == '' then return end
    if not target then fail.raise('no buffer to talk in') end
    ---@cast net -nil there is a target only with a network
    say(net, target, text, tags)
end

function execute.talk() talk_with(chat.say) end
function execute.quiet() talk_with(chat.say) end
function execute.action() talk_with(chat.action) end
function execute.notice() talk_with(chat.notice) end

function execute.password()
    control.answer_prompt(editor.content(control.editor()))
end

-- Channel names, and nicks in the talk target when it is a channel, or
-- the talk target itself when it is a nick, and the names the current
-- view offers (its names())
local function names_like(seed)
    local net = control.current_net()
    local irc = irc_model.of(net)
    local t = {}
    if not irc then return t end
    ---@cast net -nil there is a model only with a network
    local starts = chat.name_matcher(net, seed)
    for _, channel in pairs(irc.channels) do
        if starts(channel.name) then table.insert(t, channel.name) end
    end
    local target = talk.target(net)
    if target and irc_model.is_channel_name(irc, target) then
        local channel = irc_model.get_channel(irc, target)
        if channel then
            for _, member in pairs(channel.members) do
                if starts(member.user.nick) then table.insert(t, member.user.nick) end
            end
        end
    elseif target and starts(target) then
        table.insert(t, target)
    end
    -- and the nicks the view shows, once each
    local view = control.current_view()
    if view and view.names then
        local seen = {}
        for _, name in ipairs(t) do seen[chat.fold(net, name)] = true end
        for _, name in ipairs(view.names()) do
            local folded = chat.fold(net, name)
            if not seen[folded] and starts(name) then
                seen[folded] = true
                table.insert(t, name)
            end
        end
    end
    return t
end

-- Where the cycle over sorted candidates starts: S-Tab at the last
local function cycle_end(t, dir)
    return dir == 1 and 1 or #t
end

-- The cycle over names, sorted as the network folds them. Either direction
-- starts at whichever of them spoke last in the shown buffer.
local function name_cycle(t, dir)
    local net = control.current_net()
    if not net then
        table.sort(t)
        return cycle_end(t, dir), t
    end
    local folded = {}
    for _, name in ipairs(t) do folded[name] = chat.fold(net, name) end
    table.sort(t, function(a, b) return folded[a] < folded[b] end)
    local index = {}
    for i, name in ipairs(t) do index[folded[name]] = i end
    local target = talk.target(net)
    return target and chat.last_speaker(net, target, index) or cycle_end(t, dir), t
end

local function do_tab(dir)
    -- an answer shows only as a spinner, so a name added wouldn't be seen
    if control.current_prompt() then return end
    local ed = control.editor()
    editor.tab(ed, dir, function(prefix, seed)
        local command = HUB.state.ui.input.mode == 'command'
        if command and prefix == '' then
            local t = cmdline.complete(seed)
            if next(t) then return cycle_end(t, dir), t end
            return
        end
        -- a command's candidates come in its own order, unless they are
        -- names; the default's are names
        local t, names
        if command then t, names = cmdline.complete_args(prefix, seed) end
        if t then
            if not next(t) then return end
            if not names then return cycle_end(t, dir), t end
        else
            t = names_like(seed)
        end
        if next(t) then return name_cycle(t, dir) end
    end)
end

-- The line as M-$ sees it, and the network whose names aren't misspelled:
-- while talking, all of it; in a command, its message text, where the
-- line underlines it, with the rest blanked out
---@param line string
---@param at integer the cursor's byte
---@return string|nil, string|nil
local function spell_text(line, at)
    if input_mode().sends then return line, control.current_net() end
    local look = cmdline.decorate(line, at - 1)
    if not look.net then return end
    local parts, from = {}, 1
    for _, s in ipairs(look.spans) do
        if s.role == 'text' then
            table.insert(parts, string.rep(' ', s.lo - from))
            table.insert(parts, line:sub(s.lo, s.hi))
            from = s.hi + 1
        end
    end
    table.insert(parts, string.rep(' ', #line - from + 1))
    return table.concat(parts), look.net
end

-- M-$: the next spelling of the misspelled word at the cursor, or else
-- the last one before it, as the line underlines them
local function do_spell(dir)
    if not input_mode().formatting then return end
    editor.replace_word(control.editor(), dir, function(line, at)
        local text, net = spell_text(line, at)
        if not (text and net) then return end
        local w = spell.pick(text, at, talk.names_here(net))
        if not w then return end
        -- where the codes would go in a different word is a guess
        if line:sub(w.lo, w.hi) ~= w.word then
            log.add('spell', '%s has formatting inside it; fix it by hand', w.word)
            return
        end
        local t = spell.suggest(w.word)
        if not t[1] then log.add('spell', 'no suggestions for %s', w.word) end
        return w.lo, w.hi, t
    end)
end

local function with_editor(f)
    return function() f(control.editor()) end
end

-- f on the editor, in a mode with a history (control.input_history)
local function with_history(f)
    return function()
        if control.input_history() then f(control.editor()) end
    end
end

-- Down: a newer line while recalling, else keep the line being typed
local function newer_or_keep(ed)
    if ed.at then
        editor.newer_history(ed)
    else
        editor.keep_line(ed)
    end
end

-- Keys while an input mode is active
M.input = {
    {key = 'enter', help = 'act on the first line, as the mode says', run = function()
        local f = execute[HUB.state.ui.input.mode]
        if f then f() end
    end},
    {key = 'M-enter', help = 'break the line, in a mode that takes several', run = function()
        if input_mode().lines then
            editor.insert(control.editor(), '\n')
        end
    end},
    -- abandons the line or prompt, but not the view's scroll and filter
    {key = 'C-g', help = 'abandon the line or prompt, keeping the view as it is', run = function()
        if control.current_prompt() then
            control.answer_prompt(nil)
            return
        end
        editor.reset(control.editor())
        control.set_input_mode()
    end},
    {key = 'tab', help = 'complete, the next candidate', run = function() do_tab(1) end},
    {key = 'S-tab', help = 'complete, the previous candidate', run = function() do_tab(-1) end},
    {key = 'M-$', help = 'the next spelling of the misspelled word', run = function() do_spell(1) end},

    {key = {'left', 'C-b'}, help = 'back a character', run = with_editor(editor.move_left)},
    {key = {'right', 'C-f'}, help = 'forward a character', run = with_editor(editor.move_right)},
    {key = 'M-b', help = 'back a word', run = with_editor(editor.move_prev_word)},
    {key = 'M-f', help = 'forward a word', run = with_editor(editor.move_next_word)},
    {key = {'home', 'C-a'}, help = 'to the start of the line', run = with_editor(editor.move_to_beg)},
    {key = {'end', 'C-e'}, help = 'to the end of the line', run = with_editor(editor.move_to_end)},

    {key = {'backspace', 'C-h'}, help = 'delete the character before', run = with_editor(editor.backspace)},
    {key = {'delete', 'C-d'}, help = 'delete the character after', run = with_editor(editor.delete)},
    {key = 'C-w', help = 'kill back to a space', run = with_editor(editor.kill_prev_spaced_word)},
    {key = {'M-backspace', 'M-C-h'}, help = 'kill the word before', run = with_editor(editor.kill_prev_word)},
    {key = 'M-d', help = 'kill the word after', run = with_editor(editor.kill_next_word)},
    {key = 'C-u', help = 'kill to the start of the line', run = with_editor(editor.kill_to_beg)},
    {key = 'C-k', help = 'kill to the end of the line', run = with_editor(editor.kill_to_end)},
    {key = 'C-y', help = 'paste the last kill', run = function()
        editor.paste(control.editor(), not input_mode().lines)
    end},
    {key = 'M-y', help = 'paste an older kill in its place', run = with_editor(editor.paste_older)},
    {key = 'C-_', label = 'C-_, C-/', help = 'undo', run = with_editor(editor.undo)},

    {key = 'C-t', help = 'swap characters', run = with_editor(editor.swap)},
    {key = 'M-t', help = 'swap words', run = with_editor(editor.swap_words)},
    {key = 'M-u', help = 'upper-case the word', run = with_editor(editor.upcase_word)},
    {key = 'M-l', help = 'lower-case the word', run = with_editor(editor.downcase_word)},
    {key = 'M-c', help = 'capitalize the word', run = with_editor(editor.capitalize_word)},
    {key = 'M-k', help = 'turn ^X or x and hex digits before the cursor into that character',
        run = function()
            editor.hexinput(control.editor(), not input_mode().lines)
        end},

    {key = 'C-x', help = 'then a letter: turn a style on or off, or pick a color', run = function()
        if format.accepted() then control.start_layer 'style' end
    end},

    {key = 'up', help = 'older history', run = with_history(editor.older_history)},
    {key = 'down', help = 'newer history; past the newest, keep the line in history unsent',
        run = with_history(newer_or_keep)},
    {key = 'M-<', help = 'oldest history', run = with_history(editor.oldest_history)},
    {key = 'M->', help = 'newest history', run = with_history(editor.newest_history)},
    {key = 'C-r', help = 'search history back as you type', run = with_history(function(ed)
        editor.search_start(ed)
        control.start_layer 'search'
    end)},
}

local function toggle(name)
    return function() format.toggle(name) end
end

--- The key layers, in the order the key listing has them.
---@type hub.Layer[]
M.layers = {
    {
        name = 'style',
        heading = 'While typing, after C-x',
        label = 'C-x',
        available = format.accepted,
        once = true,
        keys = {
            {key = 'b', help = 'bold', run = toggle 'bold'},
            {key = 'i', help = 'italic', run = toggle 'italic'},
            {key = 'u', help = 'underline', run = toggle 'underline'},
            {key = 's', help = 'strikethrough', run = toggle 'strike'},
            {key = 'm', help = 'monospace', run = toggle 'mono'},
            {key = 'r', help = 'reverse', run = toggle 'reverse'},
            {key = 'p', help = 'plain, all formatting off', run = format.plain},
            {key = 'c', help = 'pick a color in the palette', run = format.pick},
            {key = {'esc', 'C-g'}, help = 'nothing, after all', run = function() end},
        },
    },
    {
        name = 'color',
        heading = 'While picking a color',
        label = 'color',
        available = format.accepted,
        detail = format.kind,
        leave = format.picked,
        keys = {
            {key = 'left', help = 'the color before', run = function() format.move_pick(-1, 0) end},
            {key = 'right', help = 'the color after', run = function() format.move_pick(1, 0) end},
            {key = 'up', help = 'the color above', run = function() format.move_pick(0, -1) end},
            {key = 'down', help = 'the color below', run = function() format.move_pick(0, 1) end},
            {key = {'0', '1', '2', '3', '4', '5', '6', '7', '8', '9'}, label = '0..9',
                help = 'the color with the number typed', run = function(_, key) format.type_digit(key) end},
            {key = {'tab', 'S-tab'}, help = 'set the text or the background', run = format.switch_target},
            {key = 'enter', help = 'put the color in', run = function() format.take() end},
            {key = 'd', help = 'put in the default color', run = function() format.take(99) end},
            {key = {'esc', 'C-g'}, help = 'stop picking', run = function() control.end_layer(true) end},
            {key = 'M-p', help = 'stop picking and leave the palette', run = control.leave_detail},
        },
    },
    {
        name = 'search',
        heading = 'While searching history',
        -- the line shows the query found; one not found shows only here,
        -- quoted to show its spaces
        label = function()
            local search = control.editor().search
            ---@cast search -nil the layer is on while searching
            return search.failed and "no match '" .. scrub(search.query) .. "'" or 'search'
        end,
        available = control.input_history,
        text = function(text) editor.search_add(control.editor(), text) end,
        -- a key takes the line found; anything else puts back the line
        -- from before, which wasn't given up for it
        leave = function(_, cancel)
            local ed = control.editor()
            if not ed.search then return end
            if cancel then editor.search_cancel(ed) else editor.search_accept(ed) end
        end,
        keys = {
            {key = 'C-r', help = 'an older line with the search; the last search, when empty',
                run = with_editor(editor.search_older)},
            {key = 'C-s', help = 'a newer line with the search', run = with_editor(editor.search_newer)},
            {key = {'backspace', 'C-h'}, help = 'back a step of the search', run = with_editor(editor.search_back)},
            {key = 'enter', help = 'take the line found, to change or send', run = function() control.end_layer() end},
            {key = {'esc', 'C-g'}, help = 'abandon the search, back to the line as it was',
                run = function() control.end_layer(true) end},
        },
    },
}
for _, layer in ipairs(M.layers) do control.layers[layer.name] = layer end

-- What the scrolling keys move, the detail pane when `detail` and it is
-- open, else the view; and whether that is a document
---@param detail boolean
---@return hub.ViewState vs
---@return boolean document
local function scroll_target(detail)
    local vs = detail and control.detail() --[[@as hub.ViewState|nil]]
    if vs then return vs, true end
    local view = control.current_view()
    return control.view_state(view.id), view.document and true or false
end

--- Scroll by pages and lines toward older entries of a rolling log, or
--- toward the top of a document: the detail pane when `detail` and it is
--- open, else the view. draw.draw_rotation and pads.document
--- (ui/pads.lua) record the page size and limit.
---@param detail boolean
---@param pages integer
---@param lines integer
function M.scroll(detail, pages, lines)
    local vs, document = scroll_target(detail)
    if vs.page then
        -- a document's scroll counts rows down from its top
        local sign = document and -1 or 1
        local target = vs.scroll + sign * (pages * vs.page + lines)
        vs.scroll = math.max(0, math.min(target, vs.max_scroll))
    end
end

--- Scroll all the way to the oldest entries of a rolling log or the top
--- of a document when `top`, else to the newest entries or the bottom.
---@param detail boolean
---@param top boolean
function M.scroll_to_end(detail, top)
    local vs, document = scroll_target(detail)
    if vs.page then
        -- a rolling log's limit is its oldest entries, a document's its
        -- bottom
        vs.scroll = top ~= document and vs.max_scroll or 0
    end
end

-- The scrolling keys go to the detail pane while it is open
local function scroll(pages, lines)
    return function() M.scroll(true, pages, lines) end
end

local function scroll_to_end(top)
    return function() M.scroll_to_end(true, top) end
end

-- Scroll sideways by most of a screen. The detail pane, while it is open,
-- takes this from the view, though only a wide kind has anything to the
-- side; the renderer (ui/init.lua, ui/details/init.lua) keeps its scroll
-- in range. A rolling log goes right only while a row shown is cut there,
-- and otherwise stays where it is, whatever rows come and go, so it never
-- moves sideways by itself.
local function hscroll(direction)
    local vs
    local detail = control.detail()
    if detail then
        local kind = details.kinds[detail.kind]
        if not (kind and kind.wide) then return end
        vs = detail
    else
        vs = control.view_state(HUB.state.ui.view)
        if direction > 0 and vs.cut == false then return end
    end
    local unit = math.max(1, tty_width - 26)
    vs.hscroll = math.max(0, math.min(pads.width - tty_width, (vs.hscroll or 0) + direction * unit))
end

-- Escape: dismiss the log line; then abort a prompt, or close the detail
-- pane (outside input modes), or end the input mode and reset the view:
-- scroll, filter and its own reset
local function escape()
    log.dismiss()
    if control.current_prompt() then
        control.answer_prompt(nil) -- aborts the task's prompt
        return
    end
    -- outside input modes the detail pane closes first
    local input = HUB.state.ui.input
    if control.detail() and not input.mode then
        control.close_detail()
        return
    end
    -- filtering the pane, Esc clears its filter and leaves the view's
    if input.mode == 'filter' and input.filter_target == 'detail' then
        editor.reset(control.editor())
        control.set_input_mode()
        control.set_filter('detail', nil)
        return
    end
    editor.reset(control.editor())
    control.set_input_mode()
    local view = control.current_view()
    local vs = control.view_state(view.id)
    vs.scroll = 0
    vs.hscroll = 0
    vs.filter = nil
    if view.reset then view.reset(vs) end
end

-- Redraw the screen, and return a rolling log to its newest entries laid
-- out from the top: oldest on the first row, newest above the divider at
-- the bottom (ui/draw.lua)
local function redraw()
    ncurses.clear()
    local view = control.current_view()
    if not view.document then
        local vs = control.view_state(view.id)
        vs.scroll = 0
        vs.realign = true
    end
end

-- The next buffer of the current network with unseen messages, mentions
-- first
local function next_active()
    local net = control.current_net()
    if not (net and manager.enabled(net, 'chat')) then return end
    local best = talk.next_active(net)
    if best then
        talk.visit(net, best.name)
        control.set_view 'buffer'
    end
end

-- Back to the previous buffer, or to the buffer view
local function previous_buffer()
    local net = control.current_net()
    if not net then return end
    local vs = control.view_state 'buffer'
    local previous = vs.previous and vs.previous[net]
    if HUB.state.ui.view == 'buffer' and previous then
        talk.set_target(net, previous)
    elseif talk.target(net) then
        control.set_view 'buffer'
    end
end

-- The formatting palette, for the line being typed; again, back to what
-- the pane showed
local function palette()
    local detail = control.detail()
    if detail and detail.kind == 'format' then
        control.leave_detail()
    else
        control.open_detail('format', nil, {})
    end
end

-- The keys that act here, in the detail pane (ui/key_listing.lua),
-- over the pane it shows, which ←BACK returns to; again, back to it
local function key_listing()
    local detail = control.detail()
    if detail and detail.kind == 'bindings' then
        control.leave_detail()
    else
        control.open_detail('bindings', nil, {replaced = detail and detail.kind})
    end
end

-- prefix1 .. prefix<n>
local function numbered(prefix, n)
    local keys = {}
    for i = 1, n do keys[i] = prefix .. i end
    return keys
end

-- F<i>: the i-th view of the current rotation
local function select_view(_, key)
    local id = control.rotation()[tonumber(key:sub(2))]
    if id then control.set_view(id) end
end

-- M-<i>: the i-th network, as the status bar shows them
local function select_net(_, key)
    local id = control.bar_net_ids()[tonumber(key:sub(3))]
    if id then control.set_current_net(id) end
end

-- Keys when neither an input mode nor the view handled them
M.global = {
    {key = 'esc', help = 'leave the prompt, the detail pane or the input mode; then reset the view', run = escape},
    {key = '/', help = 'type a command', run = function()
        editor.reset(control.editor())
        control.set_input_mode 'command'
    end},
    {key = {'?', 'M-?'}, help = 'these keys, or back from them; M-? while typing', run = key_listing},
    {key = 'C-s', help = 'filter the detail pane or the view', run = function()
        -- a prompt is answered or aborted, not left behind, and a line
        -- being typed to someone is sent or abandoned, not lost
        local mode = control.input_mode()
        if control.current_prompt() or mode and mode.sends then return end
        -- refused before the line being typed is cleared
        local target = details.filter_target()
        editor.reset(control.editor())
        control.start_filter(target)
    end},

    {key = 'C-n', help = 'the next view', run = control.next_view},
    {key = 'C-p', help = 'the previous view', run = control.prev_view},
    {key = numbered('f', 12), label = 'F1..F12', help = 'a view, as the rotation orders them', run = select_view},
    {key = numbered('M-', 9), label = 'M-1..M-9', help = 'a network, as the status bar shows them', run = select_net},
    {key = 'M-a', help = 'the next buffer with unseen messages, mentions first', run = next_active},
    {key = 'M-s', help = 'back to the previous buffer', run = previous_buffer},
    {key = 'M-p', help = 'the formatting palette', run = palette},

    {key = 'pageup', help = 'scroll up a page', run = scroll(1, 0)},
    {key = 'pagedown', help = 'scroll down a page', run = scroll(-1, 0)},
    {key = 'up', help = 'scroll up a line', run = scroll(0, 1)},
    {key = 'down', help = 'scroll down a line', run = scroll(0, -1)},
    {key = 'home', help = 'scroll to the top, or the oldest', run = scroll_to_end(true)},
    {key = 'end', help = 'scroll to the bottom, or the newest', run = scroll_to_end(false)},
    {key = 'left', help = 'scroll a wide view or detail left', run = function() hscroll(-1) end},
    {key = 'right', help = 'scroll a wide view or detail right', run = function() hscroll(1) end},

    {key = 'C-l', help = 'redraw the screen', run = redraw},
    {key = 'C-c', help = 'quit', run = function() dispatch.route 'app.quit' () end},
    {key = 'C-z', help = 'suspend', run = function() snowcone.raise(snowcone.SIGTSTP) end},
}

return M
