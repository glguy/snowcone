-- IRC formatting removed from text, for matching and quoting it
-- (lib/message_text.lua).

local formatting <const> = require 'hub.lib.formatting'

--- The text without its IRC formatting: the color codes and their
--- parameters, and the style codes. Other control characters stay.
---@param str string
---@return string
return function(str)
    local out, i = {}, 1
    while true do
        local at, after = formatting.next(str, i)
        if not at then break end
        ---@cast after -nil a code that starts also ends
        table.insert(out, str:sub(i, at - 1))
        i = after
    end
    table.insert(out, str:sub(i))
    return table.concat(out)
end
