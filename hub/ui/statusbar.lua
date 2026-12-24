-- The bottom line, in fragments separated as ui.separators says
-- (ui/theme.lua). It starts with the view's name, on red while a K-Line
-- is staged on the current network; click it for the next view.
--
-- In an input mode, then the mode, with the STATUSMSG prefix talking goes
-- out with, by how much the first line is too long to send, and +n for n
-- lines waiting after it; and the input box: a filter's pattern green
-- when it compiles, a command line colored as it parses with placeholders
-- for the arguments not yet typed (ui/cmdline.lua), and other lines
-- formatted as they will be seen, misspellings marked. Of several lines,
-- only the cursor's is drawn so; the rest are their text as typed, each
-- line break a reversed ␤. A password prompt shows only its label and a
-- spinner.
--
-- Otherwise, then the networks (click one to choose it, shift-click one
-- to dismiss its unseen chat), each marked !
-- for a mention waiting or + for other unseen chat, and then, while we
-- are an operator there, the oper modes we have; the view's own
-- fragments (view.status); its modes in yellow, with its scroll and
-- filter; and the last log line.

local addircstr <const> = require 'hub.ui.irc_formatting'
local chat      <const> = require 'hub.features.chat'
local clicks    <const> = require 'hub.ui.clicks'
local cmdline   <const> = require 'hub.ui.cmdline'
local control   <const> = require 'hub.ui.control'
local draw      <const> = require 'hub.ui.draw'
local editor    <const> = require 'hub.ui.editor'
local format    <const> = require 'hub.ui.details.format'
local ircd      <const> = require 'hub.net.ircd'
local manager   <const> = require 'hub.net.manager'
local matching  <const> = require 'hub.lib.matching'
local oper      <const> = require 'hub.features.oper'
local scrub     <const> = require 'hub.lib.scrub'
local spell     <const> = require 'hub.runtime.spell'
local talk      <const> = require 'hub.ui.talk'
local theme     <const> = require 'hub.ui.theme'

local phase_palette <const> = {
    connected = ncurses.COLOR_GREEN,
    idle = ncurses.COLOR_RED,
}

local M = {}

-- The separator between fragments of the bar, and its line version for
-- fragments that share a background, by ui.separators (ui/theme.lua): set
-- at each draw
M.separator = theme.glyph_sets.powerline.right
M.thin_separator = theme.glyph_sets.powerline.right_thin

-- Background color of the fragment being drawn (nil for the terminal's),
-- and the band's, with the color of text on it: the background of a
-- fragment that has none of its own (nil without a band)
local background
local surface, surface_text

--- Make bg the background the bar's text is drawn on: the window's base
--- (draw.set_base), so views' colors keep it.
local function set_background(win, bg)
    background = bg
    draw.set_base(win, bg == surface and surface_text or nil, bg)
end

--- Draw the separator from a region on background `from` into one on `to`
--- (nil for the terminal's): a triangle in the old background on the new
--- one, so the colors stay connected, or the line when they are the same.
local function transition(win, from, to)
    draw.set_base(win)
    draw.normal(win)
    if from == to then
        ncurses.colorset(to == surface and surface_text or ncurses.COLOR_WHITE, to, win)
        win:waddstr(M.thin_separator)
    elseif from then
        ncurses.colorset(from, to, win)
        win:waddstr(M.separator)
    else
        -- the terminal's background has no color number to draw in, but
        -- reverse video paints the triangle with it
        ncurses.colorset(to, nil, win)
        draw.reversevideo(win)
        win:waddstr(M.separator)
    end
    set_background(win, to)
    draw.normal(win)
end

--- Start a new fragment of the status bar on background `bg` (the band's
--- when not given), padded on either side of the separator by a space in
--- the background of the fragment it belongs to.
---@param win ncurses.Window
---@param bg integer|nil
function M.fragment(win, bg)
    bg = bg or surface
    draw.normal(win)
    win:waddstr ' '
    transition(win, background, bg)
    win:waddstr ' '
end

-- The user modes that rank an operator, by ircd, in the order shown:
-- each needs o, so o shows only without them
local oper_ladders <const> = {
    [ircd.SOLANUM] = {'a', 'h', 'p'},
    [ircd.HYBRID] = {'a', 'S'},
}

--- Our oper modes on a network, as the bar shows them: those of its
--- ircd's ladder we have, or o for an operator with none of them; nil
--- when not an operator.
---@param net string
---@return string|nil
function M.oper_letters(net)
    local rec = HUB.state.nets[net]
    local mode = rec and rec.irc and rec.irc.mode
    if not (mode and mode.o) then return nil end
    local letters = {}
    for _, letter in ipairs(oper_ladders[ircd.of(net)] or {}) do
        if mode[letter] then table.insert(letters, letter) end
    end
    return next(letters) and table.concat(letters) or 'o'
end

-- Every network not shelved, and the current one, as a region of its own,
-- colored by phase (yellow while on the way): the current one on a
-- background of that color, so the bar's colors run through it. The first
-- follows straight on from the title. Each has its unseen-chat marker and
-- oper modes (M.oper_letters). Click one to make it current; shift-click
-- it to dismiss its unseen chat and stay where we are.
local function draw_nets(win, ctx, titlecolor)
    local current = ctx.net
    local first = true
    for _, id in ipairs(control.bar_net_ids()) do
        local rec = HUB.state.nets[id]
        local color = phase_palette[rec.phase] or ncurses.COLOR_YELLOW
        local bg = id == current and color or surface
        if first then
            transition(win, titlecolor, bg)
            win:waddstr ' '
            first = false
        else
            M.fragment(win, bg)
        end

        local lit = id == current
        if lit then
            ncurses.colorset(ncurses.COLOR_BLACK, bg, win)
        else
            ncurses.colorset(color, bg, win)
        end
        ctx.add_button(win, scrub(id), function(shifted)
            if shifted then talk.dismiss(id) else control.set_current_net(id) end
        end, true)

        -- unseen chat: ! for a mention, + otherwise (in black on the
        -- current network, where the colors would vanish)
        local marker = chat.unseen(id)
        if marker then
            if lit then
                ncurses.colorset(ncurses.COLOR_BLACK, bg, win)
                draw.bold(win)
            else
                ncurses.colorset(marker == 'mention' and ncurses.COLOR_MAGENTA or ncurses.COLOR_YELLOW, bg, win)
            end
            win:waddstr(marker == 'mention' and '!' or '+')
        end

        -- oper modes, after the marker's column (a space without one),
        -- muted where the theme has it, so they don't compete with the name
        local letters = M.oper_letters(id)
        if letters then
            draw.normal(win)
            ncurses.colorset(theme.text 'muted' or (lit and ncurses.COLOR_BLACK or color), bg, win)
            win:waddstr(marker and '' or ' ', letters)
        end
    end
    if first then
        transition(win, titlecolor, surface)
    end
    draw.normal(win)
end

local input_mode_palette <const> = {
    command = ncurses.COLOR_BLUE,
    talk = ncurses.COLOR_GREEN,
    quiet = ncurses.COLOR_GREEN,
    action = ncurses.COLOR_MAGENTA,
    notice = ncurses.COLOR_YELLOW,
    filter = ncurses.COLOR_CYAN,
    password = ncurses.COLOR_RED,
}

--- Draw the active modes of the view, as one fragment of lower-case tags
--- in yellow, each with its value (if any) in the normal color: the
--- view's own (from view.modes) and then its scroll, and the filter of
--- one that takes it. Nothing when no mode is on.
local function draw_modes(win, view, ctx)
    local vs = ctx.vs
    local modes = view.modes and control.attempt(control.disable_view, view, view.modes, ctx) or {}

    -- once scrolled, a document shows how far down it is
    local rows
    if vs.scroll ~= 0 then
        rows = view.document and string.format('%d/%d', vs.scroll, vs.max_scroll or 0)
            or tostring(vs.scroll)
    end
    if (vs.hscroll or 0) > 0 then
        table.insert(modes, {'scroll', string.format('%s,+%d', rows or '0', vs.hscroll)})
    elseif rows then
        table.insert(modes, {'scroll', rows})
    end

    if view.filter and vs.filter then
        table.insert(modes, {'filter', scrub(string.format('%q', vs.filter))})
    end

    if #modes == 0 then return end
    M.fragment(win)
    for i, mode in ipairs(modes) do
        if i > 1 then win:waddstr ' ' end
        draw.yellow(win)
        if type(mode) == 'table' then
            win:waddstr(mode[1])
            draw.normal(win)
            win:waddstr(' ', mode[2])
        else
            win:waddstr(mode)
        end
    end
    draw.normal(win)
end

--- Color behind the view title: red while a K-Line is staged on the
--- current network, so it is hard to miss.
function M.title_color()
    local net = control.current_net()
    if net and manager.enabled(net, 'oper') then
        local staged = oper.get(net).staged
        if staged and staged.action == 'kline' then
            return ncurses.COLOR_RED
        end
    end
    return ncurses.COLOR_WHITE
end

-- The misspelled words of the line being talked on net, but for names
-- where it goes, and, while typing, the word at the cursor
---@param net string
---@param ed hub.Editor
local function misspelled(net, ed)
    if not spell.available() then return nil end
    local typing = (ed.state == 'insert' or ed.state == 'erase') and #ed.before_cursor + 1 or nil
    return spell.misspelled_ranges(ed.before_cursor .. ed.at_cursor, talk.names_here(net), typing)
end

-- Lines away from the cursor: their text as typed, each line break
-- reversed
local function draw_plain(win, text, color)
    if text == '' then return end
    local _, back = draw.base(win)
    draw.normal(win)
    ncurses.colorset(color, back, win)
    for line, nl in text:gmatch '([^\n]*)(\n?)' do
        win:waddstr(scrub(line))
        if nl ~= '' then
            draw.reversevideo(win)
            win:waddstr(scrub(nl))
            draw.reversevideo_(win)
        end
    end
    draw.normal(win)
end

-- The bar between a command's arguments
local argument_bar <const> = '│'

--- Draw a command line being typed as ui/cmdline sees it: its command,
--- arguments and message text, then the placeholders of the arguments not
--- yet typed. Returns the cursor's column.
---@param win ncurses.Window
---@param ed hub.Editor
---@param color integer the input mode's color, for text as typed
---@return integer
local function draw_command(win, ed, color)
    local text = ed.before_cursor .. ed.at_cursor
    local cursor = #ed.before_cursor
    local look = cmdline.decorate(text, cursor)
    local _, back = draw.base(win)
    local muted = theme.text 'muted'
    local cursor_x

    local function set(role)
        draw.normal(win)
        if role == 'good' or role == 'warn' or role == 'bad' then
            ncurses.colorset(theme.command(role), back, win)
        elseif role == 'sep' or role == 'ghost' then
            ncurses.colorset(muted or color, back, win)
            if not muted then draw.dim(win) end
        else
            ncurses.colorset(color, back, win)
        end
    end
    local function here()
        cursor_x = cursor_x or select(2, ncurses.getyx(win))
    end
    -- bytes lo to hi of the line, noting the cursor's column among them
    local function put(lo, hi)
        if cursor >= lo - 1 and cursor < hi then
            win:waddstr(scrub(text:sub(lo, cursor)))
            here()
            win:waddstr(scrub(text:sub(cursor + 1, hi)))
        else
            win:waddstr(scrub(text:sub(lo, hi)))
        end
    end

    for _, s in ipairs(look.spans) do
        if s.role == 'text' then
            -- as it will be seen, codes and all, and spell checked
            local sub = text:sub(s.lo, s.hi)
            local inside = cursor >= s.lo - 1 and cursor <= s.hi
            local typing = (ed.state == 'insert' or ed.state == 'erase') and cursor + 2 - s.lo or nil
            local bad = look.net and spell.available()
                and spell.misspelled_ranges(sub, talk.names_here(look.net), typing) or nil
            local x = addircstr(win, sub, {mark = inside and cursor - s.lo + 1 or -1, color = color, bad = bad})
            if inside then cursor_x = cursor_x or x end
        elseif s.role == 'sep' then
            set 'sep'
            if cursor == s.lo - 1 then here() end
            win:waddstr(argument_bar)
            put(s.lo + 1, s.hi)
        else
            set(s.role)
            put(s.lo, s.hi)
        end
    end
    here()

    for i, ghost in ipairs(look.ghosts) do
        set 'ghost'
        if i > 1 or look.ghost_sep then win:waddstr(argument_bar) end
        if ghost.optional then draw.italic(win) end
        win:waddstr(scrub(ghost.label), ghost.repeats and '…' or '')
    end
    draw.normal(win)
    ---@cast cursor_x integer
    return cursor_x
end

--- Draw the status bar.
---@param win ncurses.Window for the bar
---@param textbox ncurses.Window pad for the input text
---@param layout {textbox_offset: integer} shared with the renderer: the bar
--- keeps textbox_offset here
---@param view table the current view
---@param ctx hub.ViewContext of the current view
function M.draw(win, textbox, layout, view, ctx)
    local glyphs = theme.glyphs()
    M.separator, M.thin_separator = glyphs.right, glyphs.right_thin
    surface, surface_text = theme.surface()
    set_background(win, nil)

    local titlecolor = M.title_color()
    local input = HUB.state.ui.input
    local mode = input.mode

    ncurses.colorset(ncurses.COLOR_BLACK, titlecolor, win)
    win:wmove(0, 0)
    win:waddstr(string.format('%-8.8s', view.title or view.id))

    if mode then
        local ed = control.editor()
        local input_mode_color = input_mode_palette[mode]
        transition(win, titlecolor, input_mode_color)
        -- padded on either side, as M.fragment pads a fragment; talking
        -- with settings (a STATUSMSG prefix, a whisper, a reply) shows
        -- them, and a line too long to send shows by how much, for when
        -- its cut is scrolled out of the input line
        ncurses.colorset(ncurses.COLOR_WHITE, input_mode_color, win)
        local net = talk.modes[mode] and control.current_net()
        local settings = net and talk.settings_text(net)
        -- the cut in the cursor's line, the count for the first, which
        -- Enter sends
        local cut, over
        if net then
            cut = talk.overflow(net, mode, ed.before_cursor .. ed.at_cursor)
            over = select(2, talk.overflow(net, mode, editor.first_line(ed)))
        end
        local waiting = editor.waiting(ed)
        local search = ed.search
        win:waddstr(' ', mode, ' ', settings and settings .. ' ' or '', over and '-' .. over .. ' ' or '',
            waiting > 0 and '+' .. waiting .. ' ' or '',
            input.prefix and 'C-x ' or format.picking() and 'color ' or '')
        if search then
            -- the line shows the query found; one not found shows only
            -- here, quoted to show its spaces
            win:waddstr(search.failed and "no match '" .. scrub(search.query) .. "' " or 'search ')
        end
        transition(win, input_mode_color, nil)

        if mode == 'password' then
            local n <const> = editor.size(ed)
            local spinner <const> = {'◇◇◇', '◆◇◇', '◆◆◇', '◆◆◆', '◇◆◆', '◇◇◆'}
            draw.bold(win)
            local prompt = control.current_prompt() or {}
            local label = (prompt.net and prompt.net .. ': ' or '') .. (prompt.label or '')
            win:waddstr(' ', scrub(label), ' ', spinner[n % #spinner + 1])
            ncurses.cursset(0)
            return
        end

        local _, x0 = ncurses.getyx(win)
        textbox:wmove(0, 0)
        draw_plain(textbox, ed.lines_before, input_mode_color)
        local x1
        if search then
            -- plain while searching, the match underlined; the cursor
            -- follows it, so it ends the text before the cursor
            local before = ed.before_cursor
            local split = search.len > 0 and utf8.offset(before, -search.len) or #before + 1
            draw.normal(textbox)
            ncurses.colorset(input_mode_color, select(2, draw.base(textbox)), textbox)
            textbox:waddstr(scrub(before:sub(1, split - 1)))
            draw.underline(textbox)
            textbox:waddstr(scrub(before:sub(split)))
            draw.underline_(textbox)
            x1 = select(2, ncurses.getyx(textbox))
            textbox:waddstr(scrub(ed.at_cursor))
            draw.normal(textbox)
        elseif mode == 'filter' then
            -- a pattern, in green when it compiles
            if matching.compile(editor.content(ed)) then
                draw.green(textbox)
            else
                draw.red(textbox)
            end
            textbox:waddstr(scrub(ed.before_cursor))
            x1 = select(2, ncurses.getyx(textbox))
            textbox:waddstr(scrub(ed.at_cursor))
        elseif mode == 'command' then
            x1 = draw_command(textbox, ed, input_mode_color)
        else
            -- formatted as it will be seen, codes and all
            x1 = addircstr(textbox, ed.before_cursor .. ed.at_cursor,
                {mark = #ed.before_cursor, color = input_mode_color, cut = cut,
                 bad = net and misspelled(net, ed)})
        end
        draw_plain(textbox, ed.lines_after, input_mode_color)
        textbox:wmove(0, x1)
        ncurses.cursset(1)

        -- the pad is shown after the cell for the … marker; scrolling
        -- keeps up to 8 cells of context, fewer when that would push the
        -- cursor off the other side
        local width = tty_width - x0 - 1
        local margin = math.min(8, math.max(1, width // 2))
        local offset = layout.textbox_offset

        -- cursor would exceed the right side of the terminal
        if x1 >= offset + width then
            offset = x1 - width + margin
        end

        -- cursor would exceed the left side of the terminal
        if x1 < offset then
            offset = math.max(0, x1 - margin)
        end
        layout.textbox_offset = offset

        if offset > 0 then
            draw.yellow(win)
            win:waddstr('…')
        else
            win:waddstr(' ')
        end
    else
        draw_nets(win, ctx, titlecolor)

        -- views start each fragment of their own with ctx.fragment
        ctx.fragment = M.fragment
        if view.status then
            clicks.own(view)
            control.attempt(control.disable_view, view, view.status, ctx, win)
            clicks.own(nil)
        end
        draw_modes(win, view, ctx)

        local last = HUB.state.log_last
        if last then
            M.fragment(win)
            addircstr(win, last)
        end

        -- the band runs to the end of the row; without one, a colored
        -- last fragment closes onto the terminal's background
        if surface then
            if background ~= surface then M.fragment(win) end
            draw.normal(win)
            local _, x = ncurses.getyx(win)
            win:waddstr(string.rep(' ', math.max(0, tty_width - x)))
        elseif background then
            M.fragment(win, nil)
        end

        ctx.add_click(0, 0, 9, control.next_view)
        ncurses.cursset(0)
    end
end

return M
