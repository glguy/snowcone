-- The formatting palette in the detail pane (M-p): buttons that put
-- IRC formatting codes into the line being typed, at the cursor, so no
-- one has to remember control characters or color numbers. Styles
-- toggle; a color sets the text or the background, as the switch says,
-- which shows both colors at the cursor. The first row shows the
-- formatting in effect there.
--
-- The same from the keyboard: C-x and a style's first letter toggles it
-- (M.toggle, M.plain), and C-x c picks a color here (M.pick): the arrows
-- move over the swatches or digits type a number, and Enter puts it in.
-- ui/keymap.lua has the keys.
--
-- Each change rewrites the codes right before the cursor, with the least
-- that makes the formatting asked for, so changing one's mind leaves
-- nothing behind and a text color and a background picked one after the
-- other make one code. Colors go in with two digits, so a digit typed
-- after one isn't read as part of its number, and a text color before a
-- comma brings the background, which the comma would otherwise start, now
-- or once a digit is typed after it.
-- Where a code would still take in the text after it, a style on and off
-- again keeps them apart.
--
-- Detail state: target, 'text' or 'background'. The color being picked is
-- in the state of the color key layer (hub.ColorPick), as it is for the
-- line being typed.

local addircstr  <const> = require 'hub.ui.irc_formatting'
local colors     <const> = require 'hub.ui.colors'
local control    <const> = require 'hub.ui.control'
local draw       <const> = require 'hub.ui.draw'
local editor     <const> = require 'hub.ui.editor'
local formatting <const> = require 'hub.lib.formatting'

local M = {kind = 'format'}

-- The usual names of IRC colors 0-15
local names <const> = {
    [0] = 'white', 'black', 'blue', 'green', 'red', 'brown', 'magenta', 'orange',
    'yellow', 'light green', 'cyan', 'light cyan', 'light blue', 'pink', 'grey', 'light grey',
}

-- Styles in the order of their buttons: name, code, and how the button
-- shows it (nil when the terminal can't)
local styles <const> = {
    {'bold',      '\x02', draw.bold},
    {'italic',    '\x1d', draw.italic},
    {'underline', '\x1f', draw.underline},
    {'strike',    '\x1e'},
    {'mono',      '\x11'},
    {'reverse',   '\x16', draw.reversevideo},
}
local style_of <const> = {}
for _, style in ipairs(styles) do style_of[style[2]] = style[1] end

--- The formatting in effect after str: a style's name for each style on,
--- and fg and bg, an IRC color number or a hex string RRGGBB (nil for the
--- default, as is 99).
---@param str string
---@return table
function M.state_at(str)
    local s = {}
    local i = 1
    while true do
        local at, after, fore, back = formatting.next(str, i)
        if not at then break end
        ---@cast after -nil a code that starts also ends
        i = after
        local c = str:sub(at, at)
        if style_of[c] then
            s[style_of[c]] = not s[style_of[c]] or nil
        elseif c == '\x0f' then
            s = {}
        elseif not fore then
            s.fg, s.bg = nil, nil
        else
            local function value(v)
                if c == '\x04' then return v:upper() end
                local n = tonumber(v)
                if n ~= 99 then return n end
            end
            s.fg = value(fore)
            if back then s.bg = value(back) end
        end
    end
    return s
end

-- A color in words
local function color_name(color)
    if type(color) == 'string' then return '#' .. color end
    if color == 99 then return 'default' end
    return names[color] or ('color ' .. color)
end

--- The formatting of a state in words, and the codes that make it.
---@param s table from state_at
---@return string words
---@return string codes
local function describe(s)
    local words, codes = {}, {}
    for _, style in ipairs(styles) do
        if s[style[1]] then
            table.insert(words, style[1])
            table.insert(codes, style[2])
        end
    end
    -- only IRC color numbers here: the hex form isn't drawn as words
    local function irc(color) return type(color) == 'number' and color or 99 end
    if s.fg or s.bg then
        local color = s.fg and color_name(s.fg) or 'default'
        if s.bg then color = color .. ' on ' .. color_name(s.bg) end
        table.insert(words, color)
        local code = string.format('\x03%02d', irc(s.fg))
        if s.bg then code = code .. string.format(',%02d', irc(s.bg)) end
        table.insert(codes, code)
    end
    if not words[1] then return 'plain', '' end
    return table.concat(words, ', '), table.concat(codes)
end

--- Whether the input mode takes formatting.
---@return boolean
function M.accepted()
    local mode = control.input_mode()
    return mode ~= nil and mode.formatting == true
end

-- The codes that change the colors in effect from those of s to those of
-- t, both from state_at; `comma`, that a comma comes next. A code of one
-- kind can't name a color of the other, so mixed ones take two codes:
-- one for the background, then the text color's, which leaves it.
local function color_codes(s, t, comma)
    if s.fg == t.fg and s.bg == t.bg then return '' end
    local fore = type(t.fg) == 'string' and '\x04' .. t.fg or string.format('\x03%02d', t.fg or 99)
    local with_back = comma and type(t.fg) ~= 'string' and type(t.bg) ~= 'string'
    if s.bg == t.bg and not with_back then return fore end
    if type(t.bg) == 'string' then
        if type(t.fg) == 'string' then return fore .. ',' .. t.bg end
        return '\x04000000,' .. t.bg .. fore
    end
    local back = string.format(',%02d', t.bg or 99)
    if type(t.fg) == 'string' then return '\x0399' .. back .. fore end
    return fore .. back
end

-- The least codes that change the formatting in effect from s to t
local function change_codes(s, t, comma)
    local codes = {}
    for _, style in ipairs(styles) do
        if s[style[1]] ~= t[style[1]] then table.insert(codes, style[2]) end
    end
    local colors_changed = s.fg ~= t.fg or s.bg ~= t.bg
    if not next(t) and (colors_changed or codes[2]) then return '\x0f' end
    -- colors last, next to the text they must not run into
    table.insert(codes, color_codes(s, t, comma))
    return table.concat(codes)
end

-- Whether a formatting code in text would take in some of what comes
-- after it
local function runs_on(text, after)
    -- only the last code can, and it starts within its longest
    local tail = text:sub(-formatting.longest)
    local all = tail .. after:sub(1, formatting.longest)
    local at, stop = formatting.next(all, 1)
    while at and at <= #tail do
        ---@cast stop -nil a code that starts also ends
        if stop > #tail + 1 then return true end
        at, stop = formatting.next(all, stop)
    end
    return false
end

-- A code that changes nothing and takes no parameters
local separator <const> = '\x02\x02'

-- Change the formatting at the cursor with f(state), which returns the
-- state to have instead, starting talk mode when nothing is being typed.
-- Nothing in a mode that takes no formatting.
local function change(f)
    if not HUB.state.ui.input.mode then control.set_input_mode 'talk' end
    if not M.accepted() then return end
    editor.replace_codes(control.editor(), function(before, codes, after)
        local wanted = f(M.state_at(before .. codes))
        local new = change_codes(M.state_at(before), wanted, after:sub(1, 1) == ',')
        if runs_on(before .. new, after) then new = new .. separator end
        return new
    end)
end

--- Turn a style on or off at the cursor.
---@param name string
function M.toggle(name)
    change(function(s)
        s[name] = not s[name] or nil
        return s
    end)
end

--- End all formatting at the cursor.
function M.plain()
    change(function() return {} end)
end

local function put_color(n, background)
    change(function(s)
        s[background and 'bg' or 'fg'] = n ~= 99 and n or nil
        return s
    end)
end

-- Picking a color from the keyboard ==================================

--- A color being picked, the state of its key layer.
---@class hub.ColorPick: hub.LayerState
---@field color integer its number, 99 the default
---@field typed string|nil the digits typed of it
---@field opened boolean picking opened the palette

--- The color being picked, else nil.
---@return hub.ColorPick|nil
function M.picking()
    local layer, state = control.layer()
    if layer and layer.name == 'color' then return state --[[@as hub.ColorPick]] end
end

--- Start picking a color, the text's, from the one at the cursor, opening
--- the palette when the pane shows something else.
function M.pick()
    local detail = control.detail()
    local opened = not (detail and detail.kind == M.kind)
    if opened then
        control.open_detail(M.kind, nil, {})
        detail = control.detail()
    end
    ---@cast detail -nil open_detail sets it
    detail.target = 'text'
    local color = M.state_at(editor.formatted_before(control.editor())).fg
    control.start_layer('color', {color = type(color) == 'number' and color or 0, opened = opened})
end

--- After picking ends: close the palette if picking opened it.
---@param pick hub.ColorPick
function M.picked(pick)
    local detail = control.detail()
    if pick.opened and detail and detail.kind == M.kind then control.leave_detail() end
end

--- Put in the color picked, or n when given, and stop picking.
---@param n integer|nil
function M.take(n)
    local pick = M.picking()
    if not pick then return end
    put_color(n or pick.color, control.detail().target == 'background')
    control.end_layer()
end

--- Switch what the color picked sets, the text or the background.
function M.switch_target()
    if not M.picking() then return end
    local detail = control.detail()
    ---@cast detail -nil the palette shows while picking
    detail.target = detail.target == 'background' and 'text' or 'background'
end

--- Type a digit of the number to pick: a third starts another number.
---@param digit string
function M.type_digit(digit)
    local pick = M.picking()
    if not pick then return end
    local typed = (pick.typed or '') .. digit
    if #typed > 2 then typed = digit end
    pick.typed = typed
    pick.color = math.tointeger(tonumber(typed)) --[[@as integer]] -- digits
end

-- Where the swatches were last drawn: {row, first column, last column}
-- by color number
local places = {}

--- Move the pick by dx colors, or by dy rows to the swatch nearest above
--- or below, staying at the ends.
---@param dx integer
---@param dy integer
function M.move_pick(dx, dy)
    local pick = M.picking()
    if not pick then return end
    local color = math.max(0, math.min(pick.color + dx, 98))
    local here = places[color]
    if dy ~= 0 and here then
        local middle, best = here[2] + here[3], nil
        for n = 0, 98 do
            local place = places[n]
            if place and place[1] == here[1] + dy then
                local off = math.abs(place[2] + place[3] - middle)
                if not best or off < best then color, best = n, off end
            end
        end
    end
    pick.color, pick.typed = color, nil
end

-- Start a new row unless `width` more columns fit on this one
local function fit(win, cols, width)
    local _, x = ncurses.getyx(win)
    if x > 0 and x + width > cols then win:waddstr '\n' end
end

-- A swatch of IRC color n, its name on it if it has one, which puts the
-- color in; the one picked is in brackets
local function swatch(ctx, win, n, background)
    local name = names[n] or ''
    local pick = M.picking()
    local text = pick and pick.color == n and '[' .. name .. ']' or ' ' .. name .. ' '
    fit(win, ctx.cols, #text + 1)
    local y, x = ncurses.getyx(win)
    if x == 0 then
        -- off the screen's edge: some terminals color the window's margin
        -- as the cell beside it, which would make this swatch look wider
        win:waddstr ' '
        x = 1
    end
    places[n] = {y, x, x + #text - 1}
    local count = ncurses.COLORS
    local fore = colors.light(n) and ncurses.COLOR_BLACK or ncurses.COLOR_WHITE
    ncurses.colorset(fore, colors.irc(n, count), win)
    ctx.add_button(win, text, function()
        put_color(n, background)
        control.end_layer()
    end, true)
    draw.normal(win)
    win:waddstr ' '
end

function M.title()
    return 'formatting'
end

function M.render(ctx, win)
    local detail = ctx.vs
    local background = detail.target == 'background'
    local mode = HUB.state.ui.input.mode
    local ed = control.editor()

    -- what the cursor is in, drawn as it looks
    draw.blue(win)
    win:waddstr 'at the cursor: '
    draw.normal(win)
    if mode and not M.accepted() then
        win:waddstr('none while typing a ' .. mode)
    else
        local words, codes = describe(M.state_at(mode and editor.formatted_before(ed) or ''))
        addircstr(win, codes .. words)
        if not mode then
            draw.yellow(win)
            win:waddstr '  (a click starts a message to the shown buffer)'
            draw.normal(win)
        end
    end
    win:waddstr '\n'

    -- styles toggle; plain ends them all and the colors
    local s = mode and M.state_at(editor.formatted_before(ed)) or {}
    for _, style in ipairs(styles) do
        local name, show = style[1], style[3]
        fit(win, ctx.cols, #name + 3)
        -- each in its own style, lit when on at the cursor
        if show then show(win) end
        ctx.add_chip(win, name, function() M.toggle(name) end, s[name] and 'accent' or nil)
        draw.normal(win)
        win:waddstr ' '
    end
    fit(win, ctx.cols, 7)
    ctx.add_chip(win, 'plain', M.plain)
    win:waddstr '\n'

    -- what a color sets
    draw.blue(win)
    win:waddstr 'colors set: '
    draw.normal(win)
    -- one control, a segment each, the one a pick sets lit
    local shown = {text = s.fg, background = s.bg}
    local segments = {}
    for _, choice in ipairs {'text', 'background'} do
        local color = shown[choice]
        table.insert(segments, {
            label = string.format('%s: %s', choice, color and color_name(color) or 'default'),
            on = (choice == 'background') == background,
            action = function() detail.target = choice end,
        })
    end
    ctx.add_segments(win, segments)
    win:waddstr ' '
    ctx.add_chip(win, 'default', function()
        put_color(99, background)
        control.end_layer()
    end)
    win:waddstr '\n'

    -- the keys
    local picking = M.picking()
    if picking then
        draw.bold(win)
        win:waddstr(string.format('%d %s', picking.color, color_name(picking.color)))
        draw.normal(win)
        win:waddstr '  arrows or digits, Tab text/background, Enter takes it\n'
    else
        draw.muted(win)
        win:waddstr 'typing, C-x and a first letter sets a style, C-x c picks a color\n'
        draw.normal(win)
    end

    -- the 16 named colors, then the rest in their hue and gray rows
    for n = 0, 15 do
        swatch(ctx, win, n, background)
    end
    win:waddstr '\n'
    for row = 0, 5 do
        for n = 16 + 12 * row, 27 + 12 * row do
            swatch(ctx, win, n, background)
        end
        win:waddstr '\n'
    end
    for n = 88, 98 do
        swatch(ctx, win, n, background)
    end
    win:waddstr '\n'

    -- the color picked stays in sight
    local place = picking and places[picking.color]
    if place then
        local y = place[1]
        detail.scroll = math.max(y - ctx.rows + 1, math.min(detail.scroll or 0, y))
    end
end

return M
