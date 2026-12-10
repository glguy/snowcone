-- Draw text with IRC formatting codes.

local colors           <const> = require 'hub.ui.colors'
local draw             <const> = require 'hub.ui.draw'
local scrub            <const> = require 'hub.lib.scrub'
local strip_formatting <const> = require 'hub.lib.strip_formatting'

-- A color as sent, an IRC color number or a 0xRRGGBB value with this bit,
-- to the terminal's color; nil is the default
local HEX <const> = 0x1000000
local function terminal(color, count)
    if color == nil then return -1 end
    if color & HEX ~= 0 then return colors.rgb(color & ~HEX, count) end
    return colors.irc(color, count)
end

local hex6 <const> = string.rep('%x', 6)

local cut_marker <const> = '|'

-- The text str draws without edit, by the rules the drawing below follows:
-- color codes and their parameters, and the style codes, take no cells;
-- any other control character shows as its glyph. strip_formatting reads
-- left to right as the drawing reads it, so what a code consumes is the
-- same in both
local function visible(str)
    return scrub(strip_formatting(str))
end

--- Draw text with its formatting at the cursor.
---
--- With `edit`, for the line being typed: each control character shows
--- as its glyph (lib/scrub), drawn in the formatting it starts, so every
--- code point keeps a cell and the cursor moves over codes as over text.
--- Colors left at the default are edit.color. Returns the column of the
--- byte after the first edit.mark bytes, where the cursor goes. A marker
--- is drawn after the first edit.cut bytes, if given, where the line stops
--- reaching others; it must fall inside str, before a character.
--- edit.bad lists byte ranges, lo to hi inclusive, sorted and apart, of
--- words misspelled: they are drawn underlined in red. Each must fall
--- inside text, between control characters.
---
--- With `wrap` (and no edit), the text wraps at spaces to continue at
--- column wrap.indent, as draw.wrap_text does, judging words by the text
--- shown, so a code inside a word doesn't break it.
---@param win ncurses.Window
---@param str string
---@param edit {mark: integer, color: integer, cut: integer|nil, bad: {lo: integer, hi: integer}[]|nil}|nil
---@param wrap {cols: integer, indent: integer}|nil
---@return integer|nil
return function(win, str, edit, wrap)
    local on_b, on_b_
    local on_u, on_u_
    local on_r, on_r_
    local on_i, on_i_
    local foreground, background

    -- draws text shown, broken as the whole of it shown would be
    local wrapped
    if wrap and not edit then
        local _, x = ncurses.getyx(win)
        local breaks = draw.wrap_breaks(visible(str), x, wrap.cols, wrap.indent)
        wrapped = draw.wrapper(win, breaks, wrap.indent)
    end

    -- the window's base colors stand for the default, so text drawn on a
    -- band of color stays on it
    local base_fore, base_back = draw.base(win)
    local default = edit and edit.color or base_fore or -1
    local mark = edit and edit.mark
    local cut = edit and edit.cut
    local bad = edit and edit.bad or {}
    local bad_i = 1 -- the first range not yet drawn past
    local cursor_x
    local pos = 0 -- bytes of str drawn

    -- Different colors that come out the same on this terminal show the
    -- background as the default; the same color sent for both is meant to
    -- hide the text, and stays. 99 is the default too. On a window's base
    -- (a band of color), text that comes out as the band's color is drawn
    -- in the base's text color.
    local function set_colors(fore_override)
        local count = ncurses.COLORS
        local fore = fore_override
            or (foreground == nil or foreground == 99) and default or terminal(foreground, count)
        local back = (background == nil or background == 99) and base_back or terminal(background, count)
        if fore == back and foreground ~= background then
            back = base_back or -1
            if fore == back then fore = base_fore end
        end
        ncurses.colorset(fore, back, win)
    end

    local function init()
        on_b, on_b_ = draw.bold,         draw.bold_
        on_u, on_u_ = draw.underline,    draw.underline_
        on_r, on_r_ = draw.reversevideo, draw.reversevideo_
        on_i, on_i_ = draw.italic,       draw.italic_
        foreground, background = nil, nil
        draw.normal(win)
        if edit then set_colors() end
    end

    init()

    -- With edit, on reaching the byte after pos bytes: the cut's marker,
    -- then the cursor's column
    local function arrive()
        if cut == pos then
            ncurses.colorset(ncurses.COLOR_WHITE, ncurses.COLOR_RED, win)
            win:waddstr(cut_marker)
            set_colors()
        end
        if mark == pos then
            cursor_x = select(2, ncurses.getyx(win))
        end
    end

    -- Text of str between its controls, scrubbed of the C1 controls it may
    -- still hold, code point for code point as visible measures it; edit
    -- draws it in runs that end where the mark and the cut fall
    local function put(text)
        if not edit then
            if wrapped then
                wrapped(scrub(text))
            else
                win:waddstr(scrub(text))
            end
            return
        end
        while text ~= '' do
            arrive()
            local k = #text
            if mark > pos then k = math.min(k, mark - pos) end
            if cut and cut > pos then k = math.min(k, cut - pos) end
            while bad[bad_i] and bad[bad_i].hi <= pos do bad_i = bad_i + 1 end
            local range = bad[bad_i]
            local inside = range and range.lo <= pos + 1
            if range then
                k = math.min(k, (inside and range.hi or range.lo - 1) - pos)
            end
            if inside then
                set_colors(ncurses.COLOR_RED)
                draw.underline(win)
            end
            win:waddstr(scrub(text:sub(1, k)))
            if inside then
                set_colors()
                -- on_u turns underline off when formatting has it on
                if on_u ~= draw.underline_ then draw.underline_(win) end
            end
            text = text:sub(k + 1)
            pos = pos + k
        end
    end

    -- A control character and its parameters, shown only with edit
    local function code(ctrl, params)
        if edit then
            arrive()
            win:waddstr(scrub(ctrl))
            pos = pos + 1
            if params ~= '' then put(params) end
        end
    end

    while str ~= '' do
        local prefix, ctrl
        prefix, ctrl, str = string.match(str, '^([^\x00-\x1f\x7f]*)(.?)(.*)$')

        if prefix ~= '' then
            put(prefix)
        end

        -- done
        if ctrl == '' then
            break

        -- ^B - bold
        elseif ctrl == '\x02' then
            on_b(win)
            on_b, on_b_ = on_b_, on_b
            code(ctrl, '')

        -- ^O - reset
        elseif ctrl == '\x0f' then
            init()
            code(ctrl, '')

        -- ^C - color: ^C, ^CN or ^CNN, then ,N or ,NN for the background
        elseif ctrl == '\x03' then
            local params, fore, back, rest = string.match(str, '^((%d%d?),(%d%d?))(.*)$')
            if fore == nil then
                fore, rest = string.match(str, '^(%d?%d?)(.*)$')
                params = fore
            end
            str = rest

            if fore == '' then
                foreground, background = nil, nil
            else
                foreground = tonumber(fore)
                if back ~= nil then
                    background = tonumber(back)
                end
            end
            set_colors()
            code(ctrl, params)

        -- ^D - hex color: as ^C, with RRGGBB for each color
        elseif ctrl == '\x04' then
            local params, fore, back, rest = string.match(str, '^((' .. hex6 .. '),(' .. hex6 .. '))(.*)$')
            if fore == nil then
                fore, rest = string.match(str, '^(' .. hex6 .. ')(.*)$')
                params = fore
            end
            if fore == nil then
                foreground, background = nil, nil
                params = ''
            else
                str = rest
                foreground = HEX | tonumber(fore, 16)
                if back ~= nil then
                    background = HEX | tonumber(back, 16)
                end
            end
            set_colors()
            code(ctrl, params)

        -- ^_ - underline
        elseif ctrl == '\x1f' then
            on_u(win)
            on_u, on_u_ = on_u_, on_u
            code(ctrl, '')

        -- ^V - reverse video
        elseif ctrl == '\x16' then
            on_r(win)
            on_r, on_r_ = on_r_, on_r
            code(ctrl, '')

        -- ^] - italic
        elseif ctrl == '\x1d' then
            on_i(win)
            on_i, on_i_ = on_i_, on_i
            code(ctrl, '')

        -- ^Q - monospace, ^^ - strikethrough: the terminal is already
        -- monospace, and ncurses has no strikethrough
        elseif ctrl == '\x11' or ctrl == '\x1e' then
            code(ctrl, '')

        -- unsupported control character
        elseif edit then
            code(ctrl, '')
        elseif wrapped then
            wrapped(scrub(ctrl))
        else
            win:waddstr(scrub(ctrl))
        end
    end

    if mark and not cursor_x then
        cursor_x = select(2, ncurses.getyx(win))
    end
    draw.normal(win)
    return cursor_x
end
