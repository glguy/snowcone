-- Text with each byte that isn't valid UTF-8 as U+FFFD. lib/scrub does this
-- for what it is given; text drawn in pieces is made valid whole first, so
-- that bytes a formatting code parts count the same with the code removed.

---@param str string
---@return string
return function(str)
    if utf8.len(str) then return str end
    local parts, i = {}, 1
    while true do
        local n, bad = utf8.len(str, i)
        if n then break end
        table.insert(parts, str:sub(i, bad - 1))
        table.insert(parts, '\u{fffd}')
        i = bad + 1
    end
    table.insert(parts, str:sub(i))
    return table.concat(parts)
end
