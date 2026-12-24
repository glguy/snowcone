-- What is wrong with a command's manual (hub.CommandManual, app.lua), in
-- words, or nil when it is well formed. A plugin's is checked as it adds
-- the command, as the pane that shows it couldn't draw a bad one, and the
-- tests check snowcone's own.

local function is_text(value) return type(value) == 'string' and value ~= '' end

-- What is wrong with a list whose entries each pass, or nil. named is a
-- key it may have besides them.
local function bad_list(value, what, each, named)
    if type(value) ~= 'table' then return what .. ' is a list, not a ' .. type(value) end
    if #value == 0 then return what .. ' is empty' end
    for k in pairs(value) do
        if k ~= named and not (math.type(k) == 'integer' and k >= 1 and k <= #value) then
            return string.format('%s is a list, with no %s', what, k)
        end
    end
    for i, entry in ipairs(value) do
        local why = each(entry, what .. ' ' .. i)
        if why then return why end
    end
end

local function paragraph(value, what)
    if not is_text(value) then return what .. ' is not text' end
end

local function row(value, what)
    if type(value) ~= 'table' or #value ~= 2 or not is_text(value[1]) or not is_text(value[2]) then
        return what .. " is not {'term', 'what it means'}"
    end
end

local function section(value, what)
    if type(value) == 'table' and not is_text(value.title) then return what .. ' has no title' end
    return bad_list(value, what, row, 'title')
end

local function command(value, what)
    if not is_text(value) or value:find '[/%s]' then return what .. " is not a command's name, without its slash" end
end

local fields <const> = {
    text = function(value) return bad_list(value, 'text', paragraph) end,
    examples = function(value) return bad_list(value, 'examples', row) end,
    sections = function(value) return bad_list(value, 'sections', section) end,
    see = function(value) return bad_list(value, 'see', command) end,
}

---@param manual table
---@return string|nil
return function(manual)
    for field in pairs(manual) do
        if not fields[field] then return 'no such field: ' .. tostring(field) end
    end
    for _, field in ipairs {'text', 'examples', 'sections', 'see'} do
        local why = manual[field] ~= nil and fields[field](manual[field])
        if why then return why end
    end
end
