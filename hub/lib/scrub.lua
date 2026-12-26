-- Text from the network made safe to draw: C0 controls and DEL become
-- their Unicode control pictures (␀, ␤, ␛, ...), and C1 controls, which
-- some terminals obey, become U+FFFD, as does each byte that isn't valid
-- UTF-8: ncurses holds the start of an unfinished character and drops it
-- along with what is written next, a newline included. Anything a server
-- or user sent goes through it before it reaches the terminal.

local valid <const> = require 'hub.lib.valid_utf8'

local repls = {
    ['\x00'] = '␀', ['\x01'] = '␁', ['\x02'] = '␂', ['\x03'] = '␃',
    ['\x04'] = '␄', ['\x05'] = '␅', ['\x06'] = '␆', ['\x07'] = '␇',
    ['\x08'] = '␈', ['\x09'] = '␉', ['\x0a'] = '␤', ['\x0b'] = '␋',
    ['\x0c'] = '␌', ['\x0d'] = '␍', ['\x0e'] = '␎', ['\x0f'] = '␏',
    ['\x10'] = '␐', ['\x11'] = '␑', ['\x12'] = '␒', ['\x13'] = '␓',
    ['\x14'] = '␔', ['\x15'] = '␕', ['\x16'] = '␖', ['\x17'] = '␗',
    ['\x18'] = '␘', ['\x19'] = '␙', ['\x1a'] = '␚', ['\x1b'] = '␛',
    ['\x1c'] = '␜', ['\x1d'] = '␝', ['\x1e'] = '␞', ['\x1f'] = '␟',
    ['\x7f'] = '␡',
}

return function(str)
    str = valid(str)
    str = string.gsub(str, '[\x00-\x1f\x7f]', repls)
    -- C1 controls (U+0080 to U+009F), which some terminals obey: U+009C
    -- ends an OSC sequence, for one. Rare, so checked for first.
    if string.find(str, '\xc2', 1, true) then
        str = string.gsub(str, '\xc2[\x80-\x9f]', '\u{fffd}')
    end
    -- A zero-width space is left out: ncurses gives it no cell, but iTerm2,
    -- Terminal.app and Konsole give it one, which pushes the rest of the
    -- row over and its end onto the next.
    str = string.gsub(str, '\u{200b}', '')
    -- So is the selector that asks for a symbol as an emoji (U+FE0F, as in
    -- ❤️): terminals then give the symbol two columns, and ncurses still one
    return (string.gsub(str, '\u{fe0f}', ''))
end
