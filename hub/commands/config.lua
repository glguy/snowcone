-- Editing the configuration file from inside hub: /set and /unset stage
-- changes (runtime/config_edit.lua), /config shows them in the detail
-- pane over the file, and saves or discards them.

local config      <const> = require 'hub.runtime.config'
local config_edit <const> = require 'hub.runtime.config_edit'
local fail        <const> = require 'hub.lib.fail'
local nav         <const> = require 'hub.runtime.config_nav'
local plural      <const> = require 'hub.lib.plural'
local schema      <const> = require 'hub.lib.schema'
local tablex      <const> = require 'pl.tablex'
local dispatch    <const> = require 'hub.runtime.dispatch'
local log         <const> = require 'hub.runtime.log'

local M = {}

-- Say what was staged at path, and o, the command-line overrides that
-- will load in place of it, or of part of it (config_edit.overrides)
local function staged(what, path, o)
    log.add('config', '%s; %s staged, /config shows them', what, plural(#config_edit.changes(), 'change'))
    if o.over[1] then
        log.add('config', 'the command-line override %s loads in place of %s while snowcone runs with it',
            table.concat(o.over, ', '), path)
    elseif o.under[1] then
        log.add('config', 'the command-line override %s loads in place of part of %s while snowcone runs with it',
            table.concat(o.under, ', '), path)
    end
end

-- Tab ================================================================
--
-- A KEY.PATH completes a key at a time: the schema's fields, and from the
-- file with the staged changes on it, a list's entries (a network by its
-- id), + for one more in /set, and the keys of a table of any keys. After
-- KEY.PATH, the value set now, a table or list written inline, its
-- default, and the values the schema lists: true and false, or the words
-- it takes. The value set now is offered even when it is or holds a
-- secret: Tab is asking for it.

local ANY <const> = nav.ANY

-- What Tab completes from: the file with the changes staged on it, or
-- without them when they no longer fit it; nil when there is no file
local function configuration()
    local v = config_edit.view()
    return v.preview or v.base
end

-- Whether v, set, is not a table where one belongs
local function in_the_way(v)
    return v ~= nil and type(v) ~= 'table'
end

-- The schema and value at path, the whole file's for none, as
-- config_edit.target finds them; nil where /set refuses to go
local function locate(raw, path)
    if path == nil then return config_edit.at(raw, {}) end
    local ok, s, v = pcall(config_edit.target, raw, path)
    if ok then return s, v end
end

-- The names of the keys under the setting with schema s and value v
local function key_names(s, v)
    if in_the_way(v) then return {} end
    local inside = v or {}
    if s ~= ANY then s = nav.choose(s, v) end
    local names = {}
    if s ~= ANY and s.oneOf then
        -- not given yet: the keys of each table form, a key giving its form
        local seen = {}
        for _, alternative in ipairs(s.oneOf) do
            for name in pairs(alternative.fields or {}) do
                if not seen[name] then names[#names + 1], seen[name] = name, true end
            end
        end
        table.sort(names)
    elseif s ~= ANY and s.fields then
        for name in pairs(s.fields) do names[#names + 1] = name end
        table.sort(names)
    elseif s ~= ANY and s.elements then
        for i = 1, #inside do
            names[i] = tostring(schema.entry_key(inside, s.name_by, i))
        end
    elseif s == ANY or s.assocs or s.type == 'table' then
        for i = 1, #inside do names[i] = tostring(i) end
        local keys = {}
        for k in pairs(inside) do
            if type(k) == 'string' and schema.nameable(k) then keys[#keys + 1] = k end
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
    s = nav.choose(s, v)
    if s.fields or s.assocs then return true end
    -- not given yet, and only tables, as a socket: filled in by key
    if s.oneOf then
        for _, alternative in ipairs(s.oneOf) do
            if not alternative.fields then return false end
        end
        return true
    end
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
-- followed by its dot and a setting by a space, a list's entries by +,
-- one more, and the one table that fits on its own is gone into; the key
-- after a + is the last, as /set takes it. /unset leaves out what it
-- refuses: +, and a field that says what kind of entry it is in.
local function complete_path(raw, seed, assign)
    local head, part = seed:match '^(.*)%.([^.]*)$'
    local keys = {}
    if head then keys = keys_of(head) end
    if not keys then return {} end
    local s, v = locate(raw, head)
    if s == nil then return {} end
    local new = tablex.find(keys, '+')
    -- only /set names a new entry, and by one key of it
    if new and (not assign or new < #keys) then return {} end
    local before = head and head .. '.' or ''
    local t = {}
    part = (part or seed):lower()
    local names = key_names(s, v)
    local adds = assign and not new and s ~= ANY and not in_the_way(v) and nav.choose(s, v).elements
    if adds then names[#names + 1] = '+' end
    for _, name in ipairs(names) do
        -- as config.path_keys reads it
        keys[#keys + 1] = name:find '^%d+$' and math.tointeger(tonumber(name)) or name
        -- by position, as at finds them; none where a path can't go, as +
        -- into a list the file gives names
        local resolves, resolved = pcall(config.resolve, raw, keys, seed)
        keys[#keys] = nil
        if resolves and name:sub(1, #part):lower() == part then
            local child_s, child_v = config_edit.at(raw, resolved)
            local text = before .. name
            if assign then
                local holds = not new and child_s and holds_settings(child_s, child_v)
                t[#t + 1] = text .. (holds and '.' or ' ')
            elseif not child_s or config_edit.removable(child_s) then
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

-- A value as it is written after KEY.PATH: text bare when it is one
-- line that reads back as itself, else as TOML writes it on one line
local function value_text(value)
    if type(value) == 'string' and value:match '^[^ ]' and not value:find '[\0-\x1f\x7f]' then
        -- text that reads as TOML, or that TOML refuses, is quoted
        local ok, read = pcall(config.parse_value, value)
        if ok and read == value then return value end
    end
    return config.literal(value)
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
    elseif nav.only_value(s) then
        add(nav.only_value(s))
    end
end

-- Tab's candidates for the value after KEY.PATH
local function complete_value(path, part)
    local s, v = locate(configuration(), path)
    if s == nil then return {} end
    local t, seen = {}, {}
    part = part:lower()
    local function add(value)
        if value == nil then return end
        local text = value_text(value)
        if text and not seen[text] and text:sub(1, #part):lower() == part then
            seen[text] = true
            t[#t + 1] = text
        end
    end
    -- a secret too: Tab is asking for it
    add(v)
    if s == ANY then return t end
    add(s.default)
    choices(s, add)
    return t
end

local function complete_set(_, before, seed)
    if before == '' then return complete_path(configuration(), seed, true) end
    local path = before:match '^([^ ]+) +$'
    if path then return complete_value(path, seed) end
    return {}
end

local function complete_unset(_, before, seed)
    if before:find '%S' then return {} end
    return complete_path(configuration(), seed, false)
end

M.commands = {
    {
        name = 'config', spec = '$g?', usage = '[save|discard]', group = 'client',
        help = 'Show the configuration file and its staged changes; save or discard them',
        fn = function(_, word)
            if word == 'save' then
                config_edit.save()
                log.add('config', 'saved into %s; reloading', config.shown_path(HUB.state.config.file))
            elseif word == 'discard' then
                config_edit.discard()
                log.add('config', 'staged changes discarded')
            elseif word then
                fail.raise('config takes save or discard, not ' .. word)
            else
                config_edit.refresh()
                dispatch.open_detail('config', nil, {})
            end
        end,
        manual = {
            text = {
                '/set and /unset, and clicks in the pane this opens, only stage changes. Nothing is written, and '
                    .. 'nothing running changes, until you save, which also reloads the configuration.',
            },
            examples = {
                {'/config', 'the file with the staged changes in it, to look over or change'},
                {'/config save', 'write them to the file and reload it'},
                {'/config discard', 'drop them'},
            },
            see = {'set', 'unset', 'reload'},
        },
    },
    {
        name = 'set', spec = '$g $r', usage = 'KEY.PATH value', group = 'client',
        help = 'Stage a change to the configuration file, its value read as in a command-line override',
        fn = function(_, path, value)
            -- the value as typed, which runtime/config reads
            -- found once set: a new entry has its number then
            path = config_edit.set(path, fail.call(config.parse_value, value))
            staged('set ' .. path, path, config_edit.overrides(path))
        end,
        complete = complete_set,
        manual = {
            text = {
                'The change waits until /config save writes it to the file. Tab completes the path a key at a '
                    .. 'time, then offers the value set now, the default and the words the setting takes.',
            },
            examples = {
                {'/set ui.theme classic', 'one setting'},
                {'/set networks.libera.quit_message Back soon', "a network's, by its id"},
                {'/set networks.libera.reclaim_nick false', 'on or off is true or false'},
                {'/set mention.patterns.+ snowcone', 'one more in a list'},
            },
            sections = {
                {
                    title = 'Paths',
                    {'networks.libera', 'the entry of a list by its name or id'},
                    {'networks.libera.layers.2', 'by its number, from 1'},
                    {'networks.libera.layers.+', 'a new entry, at the end'},
                    {'networks.libera.layers.$', 'the last entry, as to fill in the one just added'},
                },
                {
                    title = 'Values',
                    {'true, 30, [1, 2]', 'as in the TOML file'},
                    {'Back soon', 'anything else is text, with no need for quotes'},
                    {"'30'", 'quotes keep a number, true or false as text'},
                },
            },
            see = {'unset', 'config'},
        },
    },
    {
        name = 'unset', spec = '$g', usage = 'KEY.PATH', group = 'client',
        help = 'Stage removing a setting from the configuration file',
        fn = function(_, path)
            -- found before: an entry taken out is gone after
            local o = config_edit.overrides(path)
            path = config_edit.unset(path)
            staged('unset ' .. path, path, o)
        end,
        complete = complete_unset,
        manual = {
            text = {
                'The setting goes back to its default once /config save writes the change to the file. A list '
                    .. 'entry goes whole, and those after it move up a number.',
            },
            examples = {
                {'/unset networks.libera.quit_message', 'one setting'},
                {'/unset mention.patterns.$', 'the last entry of a list'},
            },
            see = {'set', 'config'},
        },
    },
}

return M
