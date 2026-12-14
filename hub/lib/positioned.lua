-- Whether an error message starts with the source position Lua gives an
-- error raised by code: a .lua file's, /eval's, or a loaded string's,
-- then a line number. A message raised with level 0 has none, though it
-- may echo text such as a:1:b that looks like one.

local patterns <const> = {
    '^[^:\n]*%.lua:%d+:',
    '^%(eval%):%d+:',
    '^%[string ".-"%]:%d+:',
}

---@param text string
---@return boolean
return function(text)
    for _, pattern in ipairs(patterns) do
        if text:find(pattern) then return true end
    end
    return false
end
