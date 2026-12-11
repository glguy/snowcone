-- Editing the configuration file from inside hub: /set and /unset stage
-- changes (runtime/config_edit.lua), /config shows them in the detail
-- pane over the file, and saves or discards them.

local config      <const> = require 'hub.runtime.config'
local config_edit <const> = require 'hub.runtime.config_edit'
local dispatch    <const> = require 'hub.runtime.dispatch'
local log         <const> = require 'hub.runtime.log'

local M = {}

M.init_state = config_edit.init_state

local function staged(what)
    local n = #config_edit.changes()
    log.add('config', '%s; %d %s staged, /config shows them', what, n, n == 1 and 'change' or 'changes')
end

-- Tab ================================================================
--
-- A KEY.PATH completes a key at a time: the schema's fields, and from the
-- file with the staged changes on it, a list's entries (a network by its
-- id) and the keys of a table of any keys. After KEY.PATH=, the value set
-- now, a table or list written inline, its default, and the values the
-- schema lists: true and false, or the words it takes. The value set now
-- is left out when it is or holds a secret, or a setting of a table of
-- any keys (plugins.custom), which can't say it is one.

local ANY <const> = config_edit.ANY

-- What Tab completes from: the file with the changes staged on it, or
-- without them when they no longer fit it; nil when there is no file
local function configuration()
    local v = config_edit.view()
    return v.preview or v.base
end

-- Whether a key reads back as itself in a KEY.PATH
local function nameable(key)
    return key ~= '' and not key:find '[.=%s]' and tonumber(key) == nil
end

-- Whether v, set, is not a table where one belongs
local function in_the_way(v)
    return v ~= nil and type(v) ~= 'table'
end

-- The schema and value at keys, as config_edit.at gives them, and
-- whether a secret is on the way; nil where /set refuses to go: an entry
-- of a list that isn't there, or past a value that is not a table
local function locate(raw, keys)
    local s, v = config_edit.at(raw, {})
    local secret = false
    for i = 1, #keys do
        local up_s, up_v = s, v
        if in_the_way(up_v) then return nil end
        s, v = config_edit.at(raw, table.move(keys, 1, i, 1, {}))
        if s == nil then return nil end
        if v == nil and up_s ~= ANY and config_edit.choose(up_s, up_v).elements then return nil end
        secret = secret or s.secret == true
    end
    return s, v, secret
end

-- The names of the keys under the setting with schema s and value v
local function key_names(s, v)
    if in_the_way(v) then return {} end
    local inside = v or {}
    if s ~= ANY then s = config_edit.choose(s, v) end
    local names = {}
    if s ~= ANY and s.fields then
        for name in pairs(s.fields) do names[#names + 1] = name end
        table.sort(names)
    elseif s ~= ANY and s.elements then
        for i, entry in ipairs(inside) do
            names[i] = tostring(config_edit.entry_key(entry, s.name_by, i))
        end
    elseif s == ANY or s.assocs or s.type == 'table' then
        for i = 1, #inside do names[i] = tostring(i) end
        local keys = {}
        for k in pairs(inside) do
            if type(k) == 'string' and nameable(k) then keys[#keys + 1] = k end
        end
        table.sort(keys)
        table.move(keys, 1, #keys, #names + 1, names)
    end
    return names
end

-- Whether a setting is a table of settings to name the keys of, rather
-- than one given whole, as text or a list of words is
local function holds_settings(s, v)
    if in_the_way(v) then return false end
    if s == ANY then return v ~= nil end
    s = config_edit.choose(s, v)
    if s.fields or s.assocs then return true end
    local elements = s.elements
    if elements then
        if elements.fields then return true end
        for _, alternative in ipairs(elements.oneOf or {}) do
            if alternative.fields then return true end
        end
        return false
    end
    return s.type == 'table' and s.oneOf == nil
end

-- The keys of a KEY.PATH, or nil for one that has an empty key
local function keys_of(path)
    local ok, keys = pcall(config.path_keys, path, path)
    if ok then return keys end
end

-- Tab's candidates for a KEY.PATH in raw. For /set (assign), a table is
-- followed by its dot and a setting by its =, and the one table that
-- fits on its own is gone into; /unset leaves out what it refuses, a
-- field that says what kind of entry it is in.
local function complete_path(raw, seed, assign)
    local head, part = seed:match '^(.*)%.([^.]*)$'
    local keys = {}
    if head then keys = keys_of(head) end
    if not keys then return {} end
    local s, v = locate(raw, keys)
    if s == nil then return {} end
    local before = head and head .. '.' or ''
    local t = {}
    part = (part or seed):lower()
    for _, name in ipairs(key_names(s, v)) do
        if name:sub(1, #part):lower() == part then
            keys[#keys + 1] = math.tointeger(tonumber(name)) or name
            local child_s, child_v = config_edit.at(raw, keys)
            keys[#keys] = nil
            local text = before .. name
            if assign then
                t[#t + 1] = text .. (child_s and holds_settings(child_s, child_v) and '.' or '=')
            elseif not (child_s and child_s ~= ANY and child_s.required and config_edit.only_value(child_s)) then
                t[#t + 1] = text
            end
        end
    end
    if assign and #t == 1 and t[1]:sub(-1) == '.' then
        local deeper = complete_path(raw, t[1], assign)
        if next(deeper) then return deeper end
    end
    return t
end

-- A value as it is written after KEY.PATH=: text bare when it is one
-- line that reads back as itself, else as TOML writes it on one line
local function value_text(value)
    if type(value) == 'string' and value:match '^%S' and not value:find '%c'
        and config.parse_value(value) == value then
        return value
    end
    return config.literal(value)
end

-- Whether the setting at keys, with schema s and value v, is or holds
-- what Tab must not show: a secret, or a setting whose schema can't say
-- it is one, as a plugin's own are
local function hides(raw, keys, s, v)
    if s == nil or s == ANY or s.secret then return true end
    if type(v) ~= 'table' then return false end
    for k in pairs(v) do
        local under = table.move(keys, 1, #keys, 1, {})
        under[#under + 1] = k
        if hides(raw, under, config_edit.at(raw, under)) then return true end
    end
    return false
end

-- The values the schema s lists, in order: true and false, the words it
-- takes, or the one it fits
local function choices(s, add)
    for _, alternative in ipairs(s.oneOf or {}) do choices(alternative, add) end
    if s.type == 'boolean' then
        add(true)
        add(false)
    elseif s.values then
        local names = {}
        for name in pairs(s.values) do names[#names + 1] = name end
        table.sort(names)
        for _, name in ipairs(names) do add(name) end
    elseif config_edit.only_value(s) then
        add(config_edit.only_value(s))
    end
end

-- Tab's candidates for the value after KEY.PATH=
local function complete_value(path, part)
    local keys = keys_of(path)
    if not keys then return {} end
    local raw = configuration()
    local s, v, secret = locate(raw, keys)
    if s == nil or s == ANY then return {} end
    local t, seen = {}, {}
    part = part:lower()
    local function add(value)
        if value == nil then return end
        local text = value_text(value)
        if text and not seen[text] and text:sub(1, #part):lower() == part then
            seen[text] = true
            t[#t + 1] = path .. '=' .. text
        end
    end
    if not (secret or hides(raw, keys, s, v)) then add(v) end
    add(s.default)
    choices(s, add)
    return t
end

local function complete_set(_, before, seed)
    if before:find '%S' then return {} end
    local path, part = seed:match '^([^=]*)=(.*)$'
    if path then return complete_value(path, part) end
    return complete_path(configuration(), seed, true)
end

local function complete_unset(_, before, seed)
    if before:find '%S' then return {} end
    return complete_path(configuration(), seed, false)
end

M.commands = {
    {
        name = 'config', spec = '$R', usage = '[save|discard]', group = 'client',
        help = 'Show the configuration file and its staged changes; save or discard them',
        fn = function(_, word)
            word = word:match '^%s*(.-)%s*$'
            if word == 'save' then
                config_edit.save()
                log.add('config', 'saved into %s; reloading', HUB.state.config.file)
            elseif word == 'discard' then
                config_edit.discard()
                log.add('config', 'staged changes discarded')
            elseif word ~= '' then
                error('config takes save or discard, not ' .. word, 0)
            else
                config_edit.refresh()
                dispatch.open_detail('config', nil, {})
            end
        end,
    },
    {
        name = 'set', spec = '$r', usage = 'KEY.PATH=value', group = 'client',
        help = 'Stage a change to the configuration file, as a command-line override is written',
        fn = function(_, text)
            local path, value = text:match '^%s*([^=%s]+)%s*=%s?(.*)$'
            if not path then
                error('set needs KEY.PATH=value', 0)
            end
            config_edit.set(path, config.parse_value(value))
            staged('set ' .. path)
        end,
        complete = complete_set,
    },
    {
        name = 'unset', spec = '$g', usage = 'KEY.PATH', group = 'client',
        help = 'Stage removing a setting from the configuration file',
        fn = function(_, path)
            config_edit.unset(path)
            staged('unset ' .. path)
        end,
        complete = complete_unset,
    },
}

return M
