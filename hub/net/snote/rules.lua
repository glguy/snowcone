-- Server notice parsers from tables of rules, one table for each ircd
-- (parse_solanum.lua, parse_hybrid.lua).
--
-- A rule is {name, pattern, fields, finish}. The pattern matches the
-- whole notice, but for a few that stop short of text nothing here needs
-- (the end of Solanum's badlogin), and fields names its captures in order, separated by
-- spaces; a name may end in a conversion, as in 'ip:address'. finish(record),
-- for what that can't express, changes the record made, and can return
-- false to say that it isn't the rule's notice after all. The first rule
-- that matches wins, so a notice with several wordings has a rule for
-- each, and the most common notices come first.

local address <const> = require 'hub.lib.shown_address'

local conversions <const> = {
    address = address, -- nil for one the server hides
    integer = math.tointeger,
    lower = string.lower,
}

-- How many captures a pattern has: its parentheses, but for those
-- escaped or in a set
local function captures(pattern)
    local bare = pattern:gsub('%%.', ''):gsub('%[%^?[^%]]*%]', '')
    return select(2, bare:gsub('%(', ''))
end

-- A rule's fields as lists of their names and conversions
local function compile(rule)
    local name, pattern, fields, finish = table.unpack(rule, 1, 4)
    local names, convert = {}, {}
    for field in (fields or ''):gmatch '%S+' do
        local label, conversion = field:match '^(.-):(.*)$'
        local i = #names + 1
        names[i] = label or field
        convert[i] = conversion and assert(conversions[conversion], conversion) or false
    end
    assert(#names == captures(pattern), pattern)
    return {name = name, pattern = pattern, names = names, convert = convert, finish = finish}
end

-- The record a rule makes of its captures, or nil for no match. A pattern
-- without captures gives the text matched, which no field names.
local function build(rule, server, ...)
    if (...) == nil then return nil end
    local record = {name = rule.name, server = server}
    local convert = rule.convert
    for i, name in ipairs(rule.names) do
        local value = (select(i, ...))
        if convert[i] then value = convert[i](value) end
        record[name] = value
    end
    if rule.finish and rule.finish(record) == false then return nil end
    return record
end

--- A parser from its rules: parse(server, text) returns a flat record
--- with `name`, `server` and the notice's fields, or nil.
---@param rules table[]
---@return fun(server: string, text: string): table|nil
return function(rules)
    local compiled = {}
    for i, rule in ipairs(rules) do compiled[i] = compile(rule) end
    return function(server, text)
        for _, rule in ipairs(compiled) do
            local record = build(rule, server, text:match(rule.pattern))
            if record then return record end
        end
    end
end
