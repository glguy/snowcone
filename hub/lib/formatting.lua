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

return M
