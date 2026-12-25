-- A small query language for connection entries, used by /prefilter.
--
--   query  := conj ('or' query)?
--   conj   := atom ('and' conj)?
--   atom   := '(' query ')' | 'not' atom | field |regex| | field |regex|I
--           | field 'string' | 'ip' address/prefix
--
-- A field is one of the connection entry fields below. |regex| is PCRE2
-- extended syntax (|...|I ignores case) and needs rex_pcre2; it can't
-- hold a |, so alternatives are written with `or`. 'string' matches
-- exactly; a backslash in it takes the next character as it is (\' or
-- \\). An address range (lib/address_range.lua), IPv4 or IPv6, matches
-- the addresses in it, as TESTMASK and MASKTRACE count them.

local address_range <const> = require 'hub.lib.address_range'
local fail <const> = require 'hub.lib.fail'
local has_rex, rex = pcall(require, 'rex_pcre2')

local M = {}

local STRING1 <const> = "^(['\"])%1" -- empty string
local STRING2 <const> = [[^(['"])(\*)%2%1]]
local STRING3 <const> = [[^(['"]).-[^\](\*)%2%1]]

local function stringlit(x)
    return 'string', (x:sub(2, -2):gsub('\\(.)', '%1'))
end

-- Each anchored pattern with what makes its token from the text it
-- matched, tried in order; spaces only separate tokens
local matches <const> = {
    {'^ +'},
    -- before words, which an IPv6 range can start like
    {'^[%x:.]+/%d+', function(text)
        local ok, result = pcall(address_range.parse, text)
        if ok then
            return 'range', result
        else
            return 'bad range', result
        end
    end},
    {'^%a+', function(word) return 'word', word end},
    {'^|[^|]*|I?', function(regex)
        local flags
        if 'I' == regex:sub(-1) then
            flags = 'ix'
            regex = regex:sub(2, -3)
        else
            flags = 'x'
            regex = regex:sub(2, -2)
        end
        if not has_rex then
            return 'bad regex', 'regular expressions need rex_pcre2'
        end
        local success, result = pcall(rex.new, regex, flags)
        if success then
            return 'regex', result
        else
            return 'bad regex', result
        end
    end},
    {STRING1, stringlit},
    {STRING2, stringlit},
    {STRING3, stringlit},
    {'^%(', function(x) return 'open', x end},
    {'^%)', function(x) return 'close', x end},
    {'^.', function(x) return 'error', x end},
}

--- The tokens of s, as type and value, one a call; nothing at its end.
--- '^.' takes any character, so some match always matches.
---@param s string
---@return fun(): any, any
local function scanner(s)
    local at = 1
    local function scan()
        if at > #s then return end
        for _, m in ipairs(matches) do
            local i, j = s:find(m[1], at)
            if i then
                at = j + 1
                if m[2] == nil then return scan() end
                return m[2](s:sub(i, j))
            end
        end
    end
    return scan
end

-- A field's name in a query, and the entry's field it reads; ban is the
-- key of the ban that disconnected the user ('kline *@192.0.2.9')
local fields <const> = {
    account = 'account',
    asn = 'asn',
    ban = 'ban_key',
    class = 'class',
    gecos = 'gecos',
    host = 'host',
    ip = 'ip',
    mask = 'mask',
    nick = 'nick',
    org = 'org',
    reason = 'reason',
    server = 'server',
    user = 'user',
}

--- Compile a query into a predicate on entries. Raises with a message
--- naming what was expected.
---@param s string
---@return fun(entry: table): boolean
function M.compile(s)
    local scan = scanner(s)
    local token, lexeme

    local function next_token()
        token, lexeme = scan()
    end

    local function failure(expected)
        local got
        if lexeme then
            if token == 'bad regex' then
                got = 'bad regex (' .. tostring(lexeme) .. ')'
            elseif token == 'bad range' then
                got = tostring(lexeme)
            elseif token == 'range' then
                got = '`' .. lexeme.label .. '`'
            elseif token == 'open' or token == 'close' or token == 'error' then
                got = '`' .. lexeme .. '`' -- as typed
            elseif type(token) == 'string' and token ~= 'word' then
                got = '`' .. token .. '`'
            else
                got = tostring(lexeme)
            end
        else
            got = '`end-of-input`'
        end
        fail.raise('got ' .. got .. ' expected ' .. expected)
    end

    local disjunct

    local function atom()
        if token == 'open' then
            next_token()
            local body = disjunct()
            if token == 'close' then
                next_token()
                return body
            end
            failure('`)`')
        elseif token == 'word' then
            if lexeme == 'not' then
                next_token()
                local body = atom()
                return function(x) return not body(x) end
            end
            local field = fields[lexeme]
            if field then
                next_token()
                if token == 'regex' then
                    local r = lexeme
                    next_token()
                    return function(x)
                        -- PCRE2's match limit raises; it counts as no match
                        local done, found = pcall(r.exec, r, tostring(x[field] or ''))
                        return done and found ~= nil
                    end
                elseif token == 'string' then
                    local str = lexeme
                    next_token()
                    return function(x)
                        return tostring(x[field] or '') == str
                    end
                elseif token == 'range' and field == 'ip' then
                    local range = lexeme
                    next_token()
                    return function(x)
                        local ip = x.ip
                        return type(ip) == 'string' and address_range.contains(range, ip)
                    end
                end
            end
        end
        failure('a pattern')
    end

    local function conjunct()
        local lhs = atom()
        if token == 'word' and lexeme == 'and' then
            next_token()
            local rhs = conjunct()
            return function(x) return lhs(x) and rhs(x) end
        end
        return lhs
    end

    function disjunct()
        local lhs = conjunct()
        if token == 'word' and lexeme == 'or' then
            next_token()
            local rhs = disjunct()
            return function(x) return lhs(x) or rhs(x) end
        end
        return lhs
    end

    next_token()
    local result = disjunct()
    if token then
        failure('`end-of-input`')
    end
    return result
end

--- A 'string' of the language that matches text exactly.
---@param text string
---@return string
function M.literal(text)
    return "'" .. text:gsub("[\\']", '\\%0') .. "'"
end

return M
