-- The words of a line of chat worth spell checking: words(text).

local formatting <const> = require 'hub.lib.formatting'

-- Code points that are part of words: ASCII letters, and other
-- characters but for punctuation, symbols and emoji
local function is_letter(c)
    if c < 0x80 then
        return 0x41 <= c and c <= 0x5a or 0x61 <= c and c <= 0x7a
    end
    if c <= 0xbf or c == 0xd7 or c == 0xf7 then return false end
    if 0x2000 <= c and c <= 0x2bff then return false end -- punctuation, arrows, symbols
    if 0x3000 <= c and c <= 0x303f then return false end -- CJK punctuation
    if 0xfe00 <= c and c <= 0xfe0f then return false end -- variation selectors
    if c == 0xfeff or c == 0xfffd then return false end -- BOM, replacement
    if 0xff00 <= c and c <= 0xff20 then return false end -- fullwidth punctuation
    if c >= 0x1f000 then return false end -- emoji and pictographs
    return true
end

local function is_apostrophe(c)
    return c == 0x27 or c == 0x2019
end

-- The text of a line in tokens, split at spaces and at control
-- characters other than formatting codes. A formatting code and its
-- parameters are left out of the token but don't end it, so a word
-- with a code inside it is still one word. Each code point keeps its
-- first and last bytes, p and e.
local function tokens(text)
    local out, token = {}, {}
    local i = 1
    while i <= #text do
        local after = formatting.code(text, i)
        if not after then
            local c = utf8.codepoint(text, i)
            after = utf8.offset(text, 2, i)
            if c <= 0x20 or c == 0x7f then
                if token[1] then table.insert(out, token) end
                token = {}
            else
                table.insert(token, {p = i, e = after - 1, c = c})
            end
        end
        i = after
    end
    if token[1] then table.insert(out, token) end
    return out
end

-- The text of code points i to j of a token, without formatting
local function text_of(token, i, j)
    local t = {}
    for k = i, j do t[#t + 1] = utf8.char(token[k].c) end
    return table.concat(t)
end

-- The byte ranges of code points i to j of a token: one for each run
-- between formatting codes
local function ranges_of(token, i, j)
    local ranges = {{lo = token[i].p, hi = token[i].e}}
    for k = i + 1, j do
        local last = ranges[#ranges]
        if token[k].p == last.hi + 1 then
            last.hi = token[k].e
        else
            table.insert(ranges, {lo = token[k].p, hi = token[k].e})
        end
    end
    return ranges
end

-- Tokens that aren't prose: URLs, channels, words with digits, names
-- with dots like example.com
local function prose(text)
    if text:find('://', 1, true) then return false end
    if text:find '^[#&]' then return false end
    if text:find '%d' then return false end
    if text:find '%a%.%a' then return false end
    return true
end

-- Characters of nicks, for the token a word may be part of
local nick_chars <const> = '%w%[%]\\`_%^{|}%-'
local trim_nick <const> = '^[^' .. nick_chars .. ']*(.-)[^' .. nick_chars .. ']*$'

---@class hub.SpellWord
---@field word string the word as checked, without formatting codes
---@field lo integer its first byte in the line
---@field hi integer its last byte
---@field ranges {lo: integer, hi: integer}[] the bytes of its text, split
--- where formatting codes come between
---@field name string the space-separated token holding it, without
--- formatting or the punctuation around it, to compare with nicks

--- The words of a line worth checking, in order. Inner apostrophes are
--- part of a word.
---@param text string valid UTF-8
---@return hub.SpellWord[]
return function(text)
    local out = {}
    if not utf8.len(text) then return out end
    for _, token in ipairs(tokens(text)) do
        local whole = text_of(token, 1, #token)
        if prose(whole) then
            local name = whole:match(trim_nick)
            local i, n = 1, #token
            while i <= n do
                if is_letter(token[i].c) then
                    local j = i
                    while j < n and (is_letter(token[j + 1].c)
                        or is_apostrophe(token[j + 1].c) and j + 1 < n and is_letter(token[j + 2].c)) do
                        j = j + 1
                    end
                    table.insert(out, {
                        word = text_of(token, i, j),
                        lo = token[i].p,
                        hi = token[j].e,
                        ranges = ranges_of(token, i, j),
                        name = name,
                    })
                    i = j + 1
                else
                    i = i + 1
                end
            end
        end
    end
    return out
end
