-- The key handler tables. A key goes, in order, to the input mode (text
-- into the line, then M.input), the detail pane's kind, the view, and
-- last M.global (ui/init.lua).
--
-- M.input, while an input mode is active: editing, history, completion
-- and spelling suggestions, and Enter, which acts as the mode says.
-- Commands and talking take several lines (M.takes_lines): Meta-Enter
-- breaks the line, and Enter acts on the first line, leaving the rest,
-- and the mode, for the next Enter.
--
-- M.global:
--
--   Esc                 dismiss the log line; then abort a prompt, or
--                       close the detail pane (outside input modes), or
--                       end the input mode and reset the view: scroll,
--                       filter and its own reset
--   / and Ctrl-S        command and filter modes
--   Ctrl-N, Ctrl-P      next and previous view of the rotation
--   F1..F12, Meta-1..9  a view of the rotation, a network as the status
--                       bar shows them
--   Meta-A, Meta-S      the next buffer with unseen messages (mentions
--                       first), and back to the previous one
--   Meta-P              the formatting palette
--   Page Up/Down, arrows  scroll; Left and Right a wide view or detail
--   Home, End           scroll to the top or oldest, the bottom or newest
--   Ctrl-L              redraw, a rolling log laid out afresh
--   Ctrl-C, Ctrl-Z      quit, suspend
--
-- The terminal's focus reports arrive as keys too (KEY_RESUME, KEY_EXIT).

local chat      <const> = require 'hub.features.chat'
local cmdline   <const> = require 'hub.ui.cmdline'
local common    <const> = require 'hub.features.common'
local irc_model <const> = require 'hub.net.irc'
local control   <const> = require 'hub.ui.control'
local details   <const> = require 'hub.ui.details'
local editor    <const> = require 'hub.ui.editor'
local keys      <const> = require 'hub.ui.keys'
local pads      <const> = require 'hub.ui.pads'
local spell     <const> = require 'hub.runtime.spell'
local dispatch  <const> = require 'hub.runtime.dispatch'
local log       <const> = require 'hub.runtime.log'
local talk      <const> = require 'hub.ui.talk'
local tty       <const> = require 'hub.runtime.tty'

local ctrl <const>, meta <const> = keys.ctrl, keys.meta

local M = {}

--- The input modes whose text can hold several lines
M.takes_lines = {command = true}
for mode in pairs(talk.modes) do M.takes_lines[mode] = true end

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
-- part of, or with a tag the server refuses, stays to be changed.
local function talk_with(say)
    local ed = control.editor()
    local text = editor.first_line(ed)
    local net = control.current_net()
    local target, tags
    if net then target, tags = talk.destination(net) end
    local over = net and select(2, talk.overflow(net, HUB.state.ui.input.mode, text))
    if over then
        log.add('error', 'not sent: the line is too long by %d %s', over, over == 1 and 'byte' or 'bytes')
        return
    end
    if target and text ~= '' then
        ---@cast net -nil there is a target only with a network
        for tag in pairs(tags) do
            local refusal = chat.client_tag_refusal(net, tag)
            if refusal then
                log.add('error', 'not sent: %s', refusal)
                return
            end
        end
    end
    local last = next_line(ed, text ~= '')
    if last and net then talk.clear_settings(net) end
    if text == '' then return end
    if not target then
        log.add('error', 'no buffer to talk in')
        return
    end
    ---@cast net -nil there is a target only with a network
    local ok, err = pcall(say, net, target, text, tags)
    if not ok then
        log.add('error', '%s', err)
    end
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
    local rec = net and HUB.state.nets[net]
    local irc = rec and rec.irc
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

-- Where the cycle over sorted candidates starts: Shift-Tab at the last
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

-- Meta-$ while talking: the next spelling of the misspelled word at the
-- cursor, or else the last one before it, as the line underlines them
local function do_spell(dir)
    local net = control.current_net()
    if not (net and talk.modes[HUB.state.ui.input.mode]) then return end
    editor.replace_word(control.editor(), dir, function(line, at)
        local w = spell.pick(line, at, talk.names_here(net))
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

-- Keys while an input mode is active
M.input = {
    [0x7f                  ] = with_editor(editor.backspace), -- Del
    [ctrl 'H'              ] = with_editor(editor.backspace),
    [ctrl 'D'              ] = with_editor(editor.delete),
    [ctrl 'M'              ] = function()
        local f = execute[HUB.state.ui.input.mode]
        if f then f() end
    end,
    [-ctrl 'M'             ] = function() -- Meta-Enter
        if M.takes_lines[HUB.state.ui.input.mode] then
            editor.insert(control.editor(), '\n')
        end
    end,
    [ctrl 'U'              ] = with_editor(editor.kill_to_beg),
    [ctrl 'K'              ] = with_editor(editor.kill_to_end),
    [ctrl 'A'              ] = with_editor(editor.move_to_beg),
    [ctrl 'E'              ] = with_editor(editor.move_to_end),
    [ctrl 'W'              ] = with_editor(editor.kill_prev_spaced_word),
    [meta 'd'              ] = with_editor(editor.kill_next_word),
    [-0x7f                 ] = with_editor(editor.kill_prev_word), -- Meta-Del
    [-ctrl 'H'             ] = with_editor(editor.kill_prev_word),
    [ctrl 'B'              ] = with_editor(editor.move_left),
    [ctrl 'F'              ] = with_editor(editor.move_right),
    [ctrl 'Y'              ] = function()
        editor.paste(control.editor(), not M.takes_lines[HUB.state.ui.input.mode])
    end,
    [meta 'y'              ] = with_editor(editor.paste_older),
    [ctrl '_'              ] = with_editor(editor.undo), -- also C-/
    [ctrl 'T'              ] = with_editor(editor.swap),
    [meta 'f'              ] = with_editor(editor.move_next_word),
    [meta 'b'              ] = with_editor(editor.move_prev_word),
    [meta 'k'              ] = with_editor(editor.hexinput),
    [meta 't'              ] = with_editor(editor.swap_words),
    [meta 'u'              ] = with_editor(editor.upcase_word),
    [meta 'l'              ] = with_editor(editor.downcase_word),
    [meta 'c'              ] = with_editor(editor.capitalize_word),
    [meta '<'              ] = with_editor(editor.oldest_history),
    [meta '>'              ] = with_editor(editor.newest_history),
    [meta '$'              ] = function() do_spell(1) end,
    -- abandons the line or prompt, but not the view's scroll and filter
    [ctrl 'G'              ] = function()
        if control.current_prompt() then
            control.answer_prompt(nil)
            return
        end
        editor.reset(control.editor())
        control.set_input_mode()
    end,
    [-ncurses.KEY_LEFT     ] = with_editor(editor.move_left),
    [-ncurses.KEY_RIGHT    ] = with_editor(editor.move_right),
    [-ncurses.KEY_HOME     ] = with_editor(editor.move_to_beg),
    [-ncurses.KEY_END      ] = with_editor(editor.move_to_end),
    [-ncurses.KEY_BACKSPACE] = with_editor(editor.backspace),
    [-ncurses.KEY_DC       ] = with_editor(editor.delete),
    [-ncurses.KEY_UP       ] = with_editor(editor.older_history),
    [-ncurses.KEY_DOWN     ] = with_editor(editor.newer_history),
    [ctrl 'I'              ] = function() do_tab(1) end,
    [-ncurses.KEY_BTAB     ] = function() do_tab(-1) end,
}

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
--- open, else the view. draw.draw_rotation and pads.set_paging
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
-- in range.
local function hscroll(direction)
    local vs
    local detail = control.detail()
    if detail then
        local kind = details.kinds[detail.kind]
        if not (kind and kind.wide) then return end
        vs = detail
    else
        vs = control.view_state(HUB.state.ui.view)
    end
    local unit = math.max(1, tty_width - 26)
    vs.hscroll = math.max(0, math.min(pads.width - tty_width, (vs.hscroll or 0) + direction * unit))
end

-- Keys when neither an input mode nor the view handled them
M.global = {
    [0x1b] = function() -- Esc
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
    end,

    [-ncurses.KEY_PPAGE] = scroll(1, 0),
    [-ncurses.KEY_NPAGE] = scroll(-1, 0),
    [-ncurses.KEY_UP] = scroll(0, 1),
    [-ncurses.KEY_DOWN] = scroll(0, -1),
    [-ncurses.KEY_HOME] = scroll_to_end(true),
    [-ncurses.KEY_END] = scroll_to_end(false),

    [-ncurses.KEY_RESUME] = function() tty.set_focus(true) end,
    [-ncurses.KEY_EXIT] = function() tty.set_focus(false) end,

    -- redraws the screen, and a rolling log returns to its newest
    -- entries laid out from the top: oldest on the first row, newest above
    -- the divider at the bottom (ui/draw.lua)
    [ctrl 'L'] = function()
        ncurses.clear()
        local view = control.current_view()
        if not view.document then
            local vs = control.view_state(view.id)
            vs.scroll = 0
            vs.realign = true
        end
    end,
    [ctrl 'N'] = control.next_view,
    [ctrl 'P'] = control.prev_view,

    [ctrl 'C'] = function() dispatch.route 'app.quit' () end,
    [ctrl 'Z'] = function() snowcone.raise(snowcone.SIGTSTP) end,

    [string.byte '/'] = function()
        editor.reset(control.editor())
        control.set_input_mode 'command'
    end,

    [ctrl 'S'] = function()
        -- a prompt is answered or aborted, not left behind
        if control.current_prompt() then return end
        editor.reset(control.editor())
        control.start_filter(details.filter_target())
    end,

    -- the next buffer of the current network with unseen messages,
    -- mentions first
    [meta 'a'] = function()
        local net = control.current_net()
        if not (net and common.enabled(net, 'chat')) then return end
        local best = talk.next_active(net)
        if best then
            talk.set_target(net, best.name)
            control.set_view 'buffer'
        end
    end,

    -- back to the previous buffer, or to the buffer view
    [meta 's'] = function()
        local net = control.current_net()
        if not net then return end
        local vs = control.view_state 'buffer'
        local previous = vs.previous and vs.previous[net]
        if HUB.state.ui.view == 'buffer' and previous then
            talk.set_target(net, previous)
        elseif talk.target(net) then
            control.set_view 'buffer'
        end
    end,

    -- the formatting palette, for the line being typed
    [meta 'p'] = function()
        local detail = control.detail()
        if detail and detail.kind == 'format' then
            control.close_detail()
        else
            control.open_detail('format', nil, {})
        end
    end,

    [-ncurses.KEY_RIGHT] = function() hscroll(1) end,
    [-ncurses.KEY_LEFT] = function() hscroll(-1) end,
}

-- Meta-1..9 select networks as the status bar shows them
for i = 1, 9 do
    M.global[meta(tostring(i))] = function()
        local id = control.bar_net_ids()[i]
        if id then control.set_current_net(id) end
    end
end

-- F1.. select the views of the current rotation
for i = 1, 12 do
    M.global[-(ncurses.KEY_F1 - 1 + i)] = function()
        local id = control.rotation()[i]
        if id then control.set_view(id) end
    end
end

return M
