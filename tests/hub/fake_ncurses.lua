-- A stand-in for the ncurses module, so the UI can load and draw without a
-- terminal. It has the real module's names (tests-terminal checks that they
-- match) and raises an error for any other. The colors and WA_ attributes
-- have the values ncurses gives them, COLORS is 256 unless install says
-- otherwise, and the other constants are distinct numbers; functions do
-- nothing unless defined below. Windows track the cursor through wmove
-- and waddstr, and keep their text and each cell's colors and attributes.
-- The refreshes build M.screen, the terminal's cells as they would show,
-- and M.cursor, where its cursor would be.
--
--   local fake = dofile 'fake_ncurses.lua'
--   fake.install()    -- sets the ncurses, tty_width and tty_height globals

local M = {}

-- The real module's names
M.functions = {
    'addstr', 'attrget', 'attroff', 'attron', 'attrset', 'beep', 'clear',
    'colorset', 'cursset', 'doupdate', 'erase', 'flash', 'getmaxyx', 'getyx',
    'move', 'mvaddstr', 'newpad', 'newwin', 'noutrefresh', 'refresh', 'width',
}
M.methods = {
    'delwin', 'pnoutrefresh', 'prefresh', 'waddstr', 'wclear', 'werase',
    'wmove', 'wresize',
}
M.constants = {
    'COLORS', 'COLOR_BLACK', 'COLOR_BLUE', 'COLOR_CYAN', 'COLOR_DEFAULT', 'COLOR_GREEN',
    'COLOR_MAGENTA', 'COLOR_RED', 'COLOR_WHITE', 'COLOR_YELLOW',
    'WA_ALTCHARSET', 'WA_BLINK', 'WA_BOLD', 'WA_DIM', 'WA_ITALIC', 'WA_NORMAL',
    'WA_REVERSE', 'WA_STANDOUT', 'WA_UNDERLINE',
}

local function set(list)
    local result = {}
    for _, name in ipairs(list) do result[name] = true end
    return result
end
local is_function, is_method, is_constant = set(M.functions), set(M.methods), set(M.constants)

local constant_values = {}
for i, name in ipairs(M.constants) do constant_values[name] = 1000 + i end
constant_values.COLORS = 256 -- as with TERM=xterm-256color
-- the values ncurses gives these, so a cell's colors are terminal colors
for i, name in ipairs {'BLACK', 'RED', 'GREEN', 'YELLOW', 'BLUE', 'MAGENTA', 'CYAN', 'WHITE'} do
    constant_values['COLOR_' .. name] = i - 1
end
constant_values.COLOR_DEFAULT = -1
-- attribute bits, one each, as attrs are combined and compared bitwise
M.attributes = {'standout', 'underline', 'reverse', 'blink', 'dim', 'bold', 'altcharset', 'italic'}
constant_values.WA_NORMAL = 0
for i, name in ipairs(M.attributes) do constant_values['WA_' .. name:upper()] = 1 << i end

--- Whether attrs has an attribute, by name ('bold')
function M.has(attrs, name)
    return attrs & constant_values['WA_' .. name:upper()] ~= 0
end

-- Color pairs as attrget hands them out: {fore, back}, 0 the default; and
-- each pair's number, by "fore,back", so a pair is made once
local color_pairs = {[0] = {-1, -1}}
local pair_numbers = {['-1,-1'] = 0}

-- Characters that take no cell: combining marks, joiners and variation
-- selectors; and those that take two: CJK and emoji. The real module asks
-- the C library, which knows more of them.
local no_cell <const> = {
    {0x0300, 0x036F}, {0x200B, 0x200F}, {0x2028, 0x202E}, {0x2060, 0x206F}, {0x20D0, 0x20F0}, {0xFE00, 0xFE0F},
}
local two_cells <const> = {
    {0x1100, 0x115F}, {0x231A, 0x231B}, {0x2329, 0x232A}, {0x23E9, 0x23EC}, {0x23F0, 0x23F0}, {0x23F3, 0x23F3},
    {0x25FD, 0x25FE}, {0x2614, 0x2615}, {0x2648, 0x2653}, {0x267F, 0x267F}, {0x2693, 0x2693},
    {0x26A1, 0x26A1}, {0x26AA, 0x26AB}, {0x26BD, 0x26BE}, {0x26C4, 0x26C5}, {0x26CE, 0x26CE},
    {0x26D4, 0x26D4}, {0x26EA, 0x26EA}, {0x26F2, 0x26F3}, {0x26F5, 0x26F5}, {0x26FA, 0x26FA},
    {0x26FD, 0x26FD}, {0x2705, 0x2705}, {0x270A, 0x270B}, {0x2728, 0x2728}, {0x274C, 0x274C},
    {0x274E, 0x274E}, {0x2753, 0x2755}, {0x2757, 0x2757}, {0x2795, 0x2797}, {0x27B0, 0x27B0},
    {0x27BF, 0x27BF}, {0x2B1B, 0x2B1C}, {0x2B50, 0x2B50}, {0x2B55, 0x2B55}, {0x2E80, 0xA4CF}, {0xAC00, 0xD7A3}, {0xF900, 0xFAFF},
    {0xFE30, 0xFE4F}, {0xFF00, 0xFF60}, {0xFFE0, 0xFFE6}, {0x1F300, 0x1FAFF}, {0x20000, 0x3FFFD},
}
local function within(ranges, c)
    for _, r in ipairs(ranges) do
        if r[1] <= c and c <= r[2] then return true end
    end
    return false
end
local function cells_of(c)
    return within(no_cell, c) and 0 or within(two_cells, c) and 2 or 1
end

-- As the real width, but text that isn't UTF-8 takes a cell a byte
local function text_width(text, max)
    max = max or math.huge
    if not utf8.len(text) then
        local n = math.min(#text, max)
        return n, n
    end
    local cells = 0
    for i, c in utf8.codes(text) do
        local n = cells_of(c)
        if cells + n > max then return cells, i - 1 end
        cells = cells + n
    end
    return cells, #text
end

-- Every window made, in order
M.windows = {}

-- A window of h rows and w columns (unbounded when not given), at screen
-- row at_y and column at_x when it is a window rather than a pad. Text wraps at
-- the right edge and stops at the bottom, as with scrolling off; each
-- row's text is kept for M.row, and each cell's colors and attributes as
-- {fore, back, attrs}. As in ncurses, writing the last column of a row
-- moves the cursor to the start of the next at once, and on the last row
-- it stays in the last column. A wide character takes two cells, the second
-- '', and goes to the next row when only one is left; a combining mark joins
-- the character before it in its cell.
local function new_window(kind, h, w, at_y, at_x)
    local win = {kind = kind, y = 0, x = 0, h = h or math.huge, w = w or math.huge, at_y = at_y or 0, at_x = at_x or 0,
        text = {}, style = {}, shown = {}, attrs = 0, fore = -1, back = -1}
    table.insert(M.windows, win)
    local function put(self, c, cells)
        if self.y >= self.h then return end
        if cells == 0 then
            local row = self.text[self.y]
            local x = self.x
            if row and row[x] == '' then x = x - 1 end
            if row and row[x] then row[x] = row[x] .. c end
            return
        elseif cells == 2 and self.x + 2 > self.w then
            if self.y + 1 >= self.h then return end
            self.y, self.x = self.y + 1, 0
        end
        local row = self.text[self.y] or {}
        self.text[self.y] = row
        -- half of a wide character written over leaves the other blank
        if row[self.x + 1] == '' then row[self.x] = ' ' end
        if row[self.x + cells + 1] == '' then row[self.x + cells + 1] = ' ' end
        row[self.x + 1] = c
        local style = self.style[self.y] or {}
        self.style[self.y] = style
        style[self.x + 1] = {self.fore, self.back, self.attrs}
        if cells == 2 then
            row[self.x + 2], style[self.x + 2] = '', style[self.x + 1]
        end
        self.x = self.x + cells
        if self.x >= self.w then
            if self.y + 1 < self.h then
                self.y, self.x = self.y + 1, 0
            else
                self.x = self.w - 1
            end
        end
    end
    return setmetatable(win, {__index = function(_, name)
        if name == 'wmove' then
            return function(self, y, x) self.y, self.x = y, x end
        elseif name == 'waddstr' then
            return function(self, ...)
                for i = 1, select('#', ...) do
                    for _, c in utf8.codes(tostring((select(i, ...)))) do
                        if c == 10 then
                            if self.y + 1 < self.h then self.y, self.x = self.y + 1, 0 end
                        else
                            put(self, utf8.char(c), cells_of(c))
                        end
                    end
                end
            end
        elseif name == 'werase' then
            return function(self) self.y, self.x, self.text, self.style = 0, 0, {}, {} end
        elseif name == 'wresize' then
            return function(self, rows, cols) self.h, self.w = rows, cols end
        elseif name == 'pnoutrefresh' then
            -- the pad row last shown at each screen row it was shown from,
            -- and the column the last refresh showed from; its cells go
            -- on the screen
            return function(self, top, left, at, x0, y1, x1)
                self.top, self.left = top, left
                self.shown[at] = top
                x0, y1, x1 = x0 or 0, y1 or at, x1 or (rawget(_G, 'tty_width') or 1) - 1
                M.copy(self, top, left, at, x0, y1, x1)
                local y, x = at + self.y - top, x0 + self.x - left
                M.cursor = y >= at and y <= y1 and x >= x0 and x <= x1 and {y, x} or nil
            end
        elseif is_method[name] then
            return function() end
        end
        error('fake ncurses: windows have no method ' .. tostring(name), 2)
    end})
end

--- The terminal's cells, by row and column from 0: {char, fore, back,
--- attrs}, or nil for a blank on the default colors
M.screen = {}

--- Where the terminal's cursor is, {row, column}, as the last refresh
--- left it, and whether cursset last showed it
M.cursor = nil
M.cursor_shown = false

--- Copy a window's cells from row top and column left onto the screen's
--- rows y0 to y1 and columns x0 to x1, blanks and all. A wide character
--- with only half of it in there is a blank.
function M.copy(win, top, left, y0, x0, y1, x1)
    for y = y0, y1 do
        local text, style = win.text[top + y - y0] or {}, win.style[top + y - y0] or {}
        local row = M.screen[y] or {}
        M.screen[y] = row
        for x = x0, x1 do
            local c = text[left + x - x0 + 1]
            local st = style[left + x - x0 + 1]
            if x == x0 and c == '' or x == x1 and text[left + x - x0 + 2] == '' then c = ' ' end
            row[x] = c and {c, st[1], st[2], st[3]} or nil
        end
    end
end

--- The text of row y of a window, with gaps as spaces.
function M.row(win, y)
    local row = win.text[y] or {}
    local last = 0
    for x in pairs(row) do last = math.max(last, x) end
    local out = {}
    for x = 1, last do out[x] = row[x] or ' ' end
    return table.concat(out)
end

-- The runs of row y of a window whose cells have an attribute
local function runs_in(win, y, attr)
    local row, style = win.text[y] or {}, win.style[y] or {}
    local last = 0
    for x in pairs(row) do last = math.max(last, x) end
    local runs, run = {}, nil
    for x = 1, last + 1 do
        if row[x] and style[x] and M.has(style[x][3], attr) then
            run = (run or '') .. row[x]
        elseif run then
            table.insert(runs, run)
            run = nil
        end
    end
    return runs
end

--- The runs of italic text in row y of a window, in order.
function M.italics(win, y)
    return runs_in(win, y, 'italic')
end

--- The runs of underlined text in row y of a window, in order.
function M.underlines(win, y)
    return runs_in(win, y, 'underline')
end

--- The runs of text in reverse video in row y of a window, in order.
function M.reversed(win, y)
    return runs_in(win, y, 'reverse')
end

-- The window a call names, its last argument, or nil for stdscr
local function window_of(...)
    local n = select('#', ...)
    local win = n > 0 and select(n, ...) or nil
    return type(win) == 'table' and win or nil
end

local defined = {
    attron = function(attr, ...)
        local win = window_of(...)
        if win then win.attrs = win.attrs | attr end
    end,
    attroff = function(attr, ...)
        local win = window_of(...)
        if win then win.attrs = win.attrs & ~attr end
    end,
    attrset = function(attr, pair, ...)
        local win = window_of(...)
        if not win then return end
        win.attrs = attr
        local colors = color_pairs[pair] or color_pairs[0]
        win.fore, win.back = colors[1], colors[2]
    end,
    attrget = function(win)
        if type(win) ~= 'table' then return 0, 0 end
        local key = win.fore .. ',' .. win.back
        local pair = pair_numbers[key]
        if not pair then
            table.insert(color_pairs, {win.fore, win.back})
            pair = #color_pairs
            pair_numbers[key] = pair
        end
        return win.attrs, pair
    end,
    colorset = function(fore, back, ...)
        local win = window_of(...)
        if win then win.fore, win.back = fore or -1, back or -1 end
    end,
    -- stdscr, which is never drawn on, blanks the screen; a window goes
    -- where it was made
    noutrefresh = function(win)
        if type(win) == 'table' then
            M.copy(win, 0, 0, win.at_y, win.at_x, win.at_y + win.h - 1, win.at_x + win.w - 1)
            M.cursor = {win.at_y + win.y, win.at_x + win.x}
        else
            M.screen = {}
            M.cursor = nil
        end
    end,
    width = text_width,
    cursset = function(n) M.cursor_shown = n ~= 0 end,
}

M.ncurses = setmetatable({}, {__index = function(_, name)
    if defined[name] then
        return defined[name]
    elseif is_constant[name] then
        return constant_values[name]
    elseif name == 'newwin' or name == 'newpad' then
        return function(h, w, y, x) return new_window(name, h, w, y, x) end
    elseif name == 'getyx' then
        return function(win)
            if type(win) == 'table' then return win.y, win.x end
            return 0, 0
        end
    elseif name == 'getmaxyx' then
        return function(win)
            if type(win) == 'table' then return win.h, win.w end
            return rawget(_G, 'tty_height'), rawget(_G, 'tty_width')
        end
    elseif is_function[name] then
        return function() end
    end
    error('fake ncurses: no ' .. tostring(name), 2)
end})

--- Install the fake as the ncurses global, for a terminal of width by
--- height cells and of colors colors (256 when not given; 2^24 is direct
--- color, where a color is 0xRRGGBB).
function M.install(width, height, colors)
    constant_values.COLORS = colors or 256
    rawset(_G, 'ncurses', M.ncurses)
    rawset(_G, 'tty_width', width or 150)
    rawset(_G, 'tty_height', height or 40)
end

return M
