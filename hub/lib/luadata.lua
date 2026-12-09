-- Plain data as Lua source: tables of strings, booleans, finite numbers
-- and such tables, written so that reading it back gives the same value.
-- Floats keep every bit and stay floats (1.0 is not 1), integers stay
-- integers, and keys come out in a fixed order, so the same value always
-- writes the same text.

local M = {}

local keywords <const> = {}
for word in ([[
    and break do else elseif end false for function global goto if in
    local nil not or repeat return then true until while
]]):gmatch '%a+' do
    keywords[word] = true
end

--- What in value isn't plain data, as 'a <type> at <where>', or nil when
--- it all is.
---@param value any
---@param where? string how to name value, default 'value'
---@return string?
function M.problem(value, where)
    local inside = {}
    local function check(v, at, is_key)
        local kind = type(v)
        if kind == 'number' then
            if v ~= v or v == math.huge or v == -math.huge then
                return 'a number that is not finite at ' .. at
            end
        elseif kind == 'table' and not is_key then
            if inside[v] then return 'a table inside itself at ' .. at end
            inside[v] = true
            for k, x in pairs(v) do
                local p = check(k, at .. ' (key)', true) or check(x, at .. '.' .. tostring(k))
                if p then return p end
            end
            inside[v] = nil
        elseif kind ~= 'string' and kind ~= 'boolean' then
            return 'a ' .. kind .. ' at ' .. at
        end
    end
    return check(value, where or 'value')
end

-- the decimal point %g writes, which the locale may make a comma
local point <const> = ('%.1f'):format(0.5):sub(2, 2)

-- The shortest of 15 to 17 digits that reads back as the same float,
-- with a point or exponent so it reads back as a float
---@param x number
---@return string
local function float(x)
    local s
    for digits = 15, 17 do
        s = ('%.' .. digits .. 'g'):format(x)
        if point ~= '.' then
            local at = s:find(point, 1, true)
            if at then s = s:sub(1, at - 1) .. '.' .. s:sub(at + 1) end
        end
        if tonumber(s) == x then break end
    end
    if not s:find '[.e]' then s = s .. '.0' end
    return s
end

---@param v string|number|boolean
---@return string
local function scalar(v)
    ---@diagnostic disable-next-line: param-type-mismatch
    if math.type(v) == 'float' then return float(v) end
    if type(v) == 'boolean' then return tostring(v) end
    -- %q writes an integer that reads back the same, math.mininteger too
    return ('%q'):format(v)
end

-- numbers, then strings, then false and true
local rank <const> = {number = 1, string = 2, boolean = 3}
local function before(a, b)
    local ra, rb = rank[type(a)], rank[type(b)]
    if ra ~= rb then return ra < rb end
    if ra == 3 then return not a and b end
    return a < b
end

---@param k string|number|boolean
---@return string
local function key(k)
    if type(k) == 'string' and k:find '^[%a_][%w_]*$' and not keywords[k] then
        return k
    end
    return '[' .. scalar(k) .. ']'
end

--- value as Lua source for read, one entry to a line. value must be plain
--- data, as problem checks.
---@param value table|string|number|boolean
---@return string
function M.write(value)
    local out = {}
    local function emit(v, indent)
        if type(v) ~= 'table' then
            out[#out + 1] = scalar(v)
            return
        end
        if next(v) == nil then
            out[#out + 1] = '{}'
            return
        end
        local inner = indent .. '    '
        out[#out + 1] = '{\n'
        -- the sequence from 1 goes first, without keys
        local n = 0
        while v[n + 1] ~= nil do
            n = n + 1
            out[#out + 1] = inner
            emit(v[n], inner)
            out[#out + 1] = ',\n'
        end
        local keys = {}
        for k in pairs(v) do
            if not (math.type(k) == 'integer' and 1 <= k and k <= n) then
                keys[#keys + 1] = k
            end
        end
        table.sort(keys, before)
        for _, k in ipairs(keys) do
            out[#out + 1] = inner .. key(k) .. ' = '
            emit(v[k], inner)
            out[#out + 1] = ',\n'
        end
        out[#out + 1] = indent .. '}'
    end
    emit(value, '')
    out[#out + 1] = '\n'
    return table.concat(out)
end

--- The value in text, as write wrote it, or nil and a message starting
--- with name. The text runs with no globals, so it can only build values.
---@param text string
---@param name string names the text in messages, such as its file
---@return table|string|number|boolean|nil value
---@return string? err
function M.read(text, name)
    local chunk, err = load('return ' .. text, '=' .. name, 't', {})
    if not chunk then return nil, err end
    local ok, value = pcall(chunk)
    if not ok then return nil, name .. ': ' .. tostring(value) end
    local problem = M.problem(value)
    if problem then return nil, name .. ': ' .. problem end
    return value
end

return M
