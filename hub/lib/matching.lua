-- Filter patterns.
--
-- Patterns are PCRE2 regular expressions when rex_pcre2 is installed, and
-- Lua patterns otherwise. A pattern without capital letters matches
-- without regard to case.
--
-- Neither may run away: PCRE2's match limit counts as no match, and Lua
-- patterns, which have no limit, may repeat at most two items with *, +
-- or -, since each more multiplies the work by the subject's length.

local luapattern <const> = require 'hub.lib.luapattern'

local has_rex, rex = pcall(require, 'rex_pcre2')

local M = {}

M.kind = has_rex and 'pcre2' or 'lua'

local max_repeats <const> = 2

-- How many items of a Lua pattern repeat with *, + or -
local function repeats(pat)
    local count, i, n = 0, 1, #pat
    while i <= n do
        local c = pat:sub(i, i)
        local item = true
        if c == '%' then
            local e = pat:sub(i + 1, i + 1)
            if e == 'b' then
                i, item = i + 4, false
            elseif e == 'f' then
                i, item = (pat:find(']', i + 4, true) or n) + 1, false
            else
                i = i + 2
            end
        elseif c == '[' then
            local j = i + 1
            if pat:sub(j, j) == '^' then j = j + 1 end
            if pat:sub(j, j) == ']' then j = j + 1 end
            while j <= n and pat:sub(j, j) ~= ']' do
                j = j + (pat:sub(j, j) == '%' and 2 or 1)
            end
            i = j + 1
        elseif c == '(' or c == ')' then
            i, item = i + 1, false
        else
            i = i + 1
        end
        if item and pat:find('^[*+-]', i) then
            count = count + 1
            i = i + 1
        end
    end
    return count
end

--- A pattern that matches text as it is, in the engine in use.
---@param text string
---@return string
function M.literal(text)
    if M.kind == 'pcre2' then
        return (text:gsub('[\\^$.|?*+()%[%]{}]', '\\%0'))
    end
    return (text:gsub('[%^%$%(%)%%%.%[%]%*%+%-%?]', '%%%0'))
end

--- Why a pattern can't be used, or nil when it can.
---@param pat string
---@return string|nil
function M.check(pat)
    if has_rex then
        local ok, err = pcall(rex.new, pat)
        return not ok and tostring(err) or nil
    end
    local err = luapattern.check(pat)
    if err then return err end
    if repeats(pat) > max_repeats then
        return string.format('repeats more than %d items with *, + or -', max_repeats)
    end
    return nil
end

--- Compile a pattern into a matcher, or nil when it is invalid.
---@param pat string
---@return (fun(str: string): boolean)|nil
function M.compile(pat)
    -- the letter of an escape isn't one to match, as in \S; but a Lua
    -- pattern with %U or %L is about case
    local insensitive = not pat:gsub(has_rex and '\\.' or '%%[^UL]', ''):find '[A-Z]'
    if has_rex then
        local ok, re = pcall(rex.new, pat, insensitive and 'i' or nil)
        if ok then
            return function(str)
                local done, found = pcall(re.exec, re, str)
                return done and found ~= nil
            end
        end
        return nil
    end

    if M.check(pat) then return nil end
    return function(str)
        if insensitive then str = str:gsub('[A-Z]+', string.lower) end
        local ok, found = pcall(string.find, str, pat)
        return ok and found ~= nil
    end
end

-- Compiled patterns, false for invalid ones; emptied when it fills, so
-- it holds the patterns in use (watches, filters)
local cache, cached = {}, 0
local cache_limit <const> = 256

--- Match str against pat. A nil or invalid pattern matches everything.
---@param str string
---@param pat string|nil
---@return boolean
function M.safematch(str, pat)
    if pat == nil then return true end
    local matcher = cache[pat]
    if matcher == nil then
        if cached >= cache_limit then
            cache, cached = {}, 0
        end
        matcher = M.compile(pat) or false
        cache[pat] = matcher
        cached = cached + 1
    end
    if not matcher then return true end
    return matcher(str)
end

return M
