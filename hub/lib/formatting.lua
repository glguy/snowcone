-- Reading IRC formatting codes: the one place that knows how far a code
-- reaches, for what draws, strips, checks and edits formatted text.
--
-- - ^B ^] ^_ ^^ ^Q ^V: bold, italic, underline, strikethrough, monospace
--   and reverse, each toggled; ^O: all formatting off. No parameters.
-- - ^C: a color, N or NN, then ,N or ,NN for the background
-- - ^D: a hex color, RRGGBB, then ,RRGGBB for the background
--
-- ^C and ^D without a color end the colors. A comma without a color on
-- both sides of it is text.
--
-- A terminal can't show monospace, being all monospace, and ncurses has
-- no strikethrough, so where formatting is drawn a mark at either end
-- stands for them (M.marker).

local M = {}

--- The code points in the longest code: ^D and two hex colors
M.longest = 14

local starts <const> = '[\x02\x03\x04\x0f\x11\x16\x1d\x1e\x1f]'
local hex6 <const> = string.rep('%x', 6)

-- The pattern of one color after each code that takes them
local color_of <const> = {['\x03'] = '%d%d?', ['\x04'] = hex6}

--- The formatting code at byte i: where the text after it starts, and its
--- text color and background as written, nil when it has none. Nil when
--- no code starts there.
---@param str string
---@param i integer
---@return integer|nil after
---@return string|nil fore
---@return string|nil back
function M.code(str, i)
    if not str:find('^' .. starts, i) then return nil end
    local color = color_of[str:sub(i, i)]
    i = i + 1
    if not color then return i end
    local fore = str:match('^' .. color, i)
    if not fore then return i end
    i = i + #fore
    local back = str:match('^,(' .. color .. ')', i)
    if back then i = i + 1 + #back end
    return i, fore, back
end

--- The first formatting code from byte i: where it starts, then as M.code.
--- Nil when there are no more.
---@param str string
---@param i integer
---@return integer|nil at
---@return integer|nil after
---@return string|nil fore
---@return string|nil back
function M.next(str, i)
    local at = str:find(starts, i)
    if not at then return nil end
    return at, M.code(str, at)
end

-- The marks that stand for the styles a terminal can't show
local marks <const> = {['\x11'] = '`', ['\x1e'] = '~'}

--- A function to call with each code of a text in order, and then with
--- nil at its end, for the marks to draw there, '' for none: one where
--- monospace or strikethrough starts and one where it ends, by its own
--- code, by ^O or with the text.
---@return fun(ctrl: string|nil): string
function M.marker()
    local open = {} -- the marks of the styles on, the latest first
    return function(ctrl)
        if ctrl == nil or ctrl == '\x0f' then
            local ends = table.concat(open)
            open = {}
            return ends
        end
        local mark = marks[ctrl]
        if not mark then return '' end
        for i, m in ipairs(open) do
            if m == mark then
                table.remove(open, i)
                return mark
            end
        end
        table.insert(open, 1, mark)
        return mark
    end
end

--- The text as it is drawn: without its codes, and with the marks that
--- stand for some. Other control characters stay.
---@param str string
---@return string
function M.shown(str)
    local mark = M.marker()
    local out, i = {}, 1
    while true do
        local at, after = M.next(str, i)
        if not at then break end
        ---@cast after -nil a code that starts also ends
        table.insert(out, str:sub(i, at - 1))
        table.insert(out, mark(str:sub(at, at)))
        i = after
    end
    table.insert(out, str:sub(i))
    table.insert(out, mark(nil))
    return table.concat(out)
end

return M
