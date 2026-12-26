-- The start of text in at most `limit` bytes, not ending inside a
-- character. For limits on what is sent or worked on; draw.cut and
-- draw.clip (ui/draw.lua) cut to the cells text is drawn in.

---@param text string
---@param limit integer
---@return string
return function(text, limit)
    if #text <= limit then return text end
    -- a character has at most three bytes after its first; more in a row
    -- are not UTF-8, and are cut anywhere
    for n = limit, math.max(limit - 3, 0), -1 do
        if text:byte(n + 1) & 0xC0 ~= 0x80 then return text:sub(1, n) end
    end
    return text:sub(1, limit)
end
