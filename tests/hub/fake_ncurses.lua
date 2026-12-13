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
    'move', 'mvaddstr', 'newpad', 'newwin', 'noutrefresh', 'refresh',
}
M.methods = {
    'delwin', 'pnoutrefresh', 'prefresh', 'waddstr', 'wclear', 'werase',
    'wmove', 'wresize',
}
M.constants = {
    'COLORS', 'COLOR_BLACK', 'COLOR_BLUE', 'COLOR_CYAN', 'COLOR_DEFAULT', 'COLOR_GREEN',
    'COLOR_MAGENTA', 'COLOR_RED', 'COLOR_WHITE', 'COLOR_YELLOW',
    'KEY_BACKSPACE', 'KEY_BTAB', 'KEY_DC', 'KEY_DOWN', 'KEY_END', 'KEY_EXIT',
    'KEY_F1', 'KEY_F10', 'KEY_F11', 'KEY_F12', 'KEY_F2', 'KEY_F3', 'KEY_F4',
    'KEY_F5', 'KEY_F6', 'KEY_F7', 'KEY_F8', 'KEY_F9', 'KEY_HOME', 'KEY_LEFT',
    'KEY_NPAGE', 'KEY_PPAGE', 'KEY_RESUME', 'KEY_RIGHT', 'KEY_UP',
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

-- Every window made, in order
M.windows = {}

-- A window of h rows and w columns (unbounded when not given), at screen
-- row at_y and column at_x when it is a window rather than a pad. Text wraps at
-- the right edge and stops at the bottom, as with scrolling off; each
-- row's text is kept for M.row, and each cell's colors and attributes as
-- {fore, back, attrs}. As in ncurses, writing the last column of a row
-- moves the cursor to the start of the next at once, and on the last row
-- it stays in the last column.
local function new_window(kind, h, w, at_y, at_x)
    local win = {kind = kind, y = 0, x = 0, h = h or math.huge, w = w or math.huge, at_y = at_y or 0, at_x = at_x or 0,
        text = {}, style = {}, shown = {}, attrs = 0, fore = -1, back = -1}
    table.insert(M.windows, win)
    local function put(self, c)
        if self.y >= self.h then return end
        local row = self.text[self.y] or {}
        self.text[self.y] = row
        row[self.x + 1] = c
        local style = self.style[self.y] or {}
        self.style[self.y] = style
        style[self.x + 1] = {self.fore, self.back, self.attrs}
        self.x = self.x + 1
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
                            put(self, utf8.char(c))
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
--- rows y0 to y1 and columns x0 to x1, blanks and all.
function M.copy(win, top, left, y0, x0, y1, x1)
    for y = y0, y1 do
        local text, style = win.text[top + y - y0] or {}, win.style[top + y - y0] or {}
        local row = M.screen[y] or {}
        M.screen[y] = row
        for x = x0, x1 do
            local c = text[left + x - x0 + 1]
            local st = style[left + x - x0 + 1]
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
