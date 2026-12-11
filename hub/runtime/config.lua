-- Reading and validating configuration.
--
-- The result is plain data:
--   {file, dir, ui, plugins, notifications, mention, spell,
--    networks = {{id, features = {[name] = true}, ...}, ...}}
-- Secrets stay as configured (strings, {command=}, {file=}, {prompt=});
-- they are resolved at connect time by runtime/secrets.lua. A network's
-- servers file is read here into `servers`; one that can't be read fails
-- the load like the configuration file itself.
--
-- What only a feature knows how to check, such as chat's hide rules, it
-- checks itself, in its check_config (app.lua).

local file    <const> = require 'pl.file'
local path    <const> = require 'pl.path'
local tablex  <const> = require 'pl.tablex'
local pin     <const> = require 'hub.lib.pin'
local cmdline <const> = require 'hub.runtime.cmdline'
local schema  <const> = require 'hub.lib.schema'
local cschema <const> = require 'hub.runtime.config_schema'
local timer   <const> = require 'hub.runtime.timer'

local M = {}

--- Directory holding configuration, plugins and saved data.
function M.config_dir()
    local config_home = os.getenv 'XDG_CONFIG_HOME'
        or path.join(assert(os.getenv 'HOME', 'HOME not set'), '.config')
    return path.join(config_home, 'snowcone')
end

--- The keys of a KEY.PATH: split at dots, a number indexing a list.
--- `src` names the setting in errors.
---@param keypath string
---@param src string
---@return (string|integer)[]
function M.path_keys(keypath, src)
    local keys = {}
    for key in (keypath .. '.'):gmatch '([^.]*)%.' do
        if key == '' then
            error('empty key in ' .. src, 0)
        end
        table.insert(keys, math.tointeger(tonumber(key)) or key)
    end
    return keys
end

-- Naming entries =====================================================
--
-- A list whose schema has `name_by` names its entries in a KEY.PATH by
-- that field, as networks.libera names a network by its id: by its value
-- when that reads back as the same key, and no other entry has it, else
-- by the entry's number.

--- The position of the entry of list whose `by` field is name: nil when
--- none is, false when more than one is.
---@param list table
---@param by string
---@param name string
---@return integer|false|nil
function M.entry_position(list, by, name)
    local found
    for i, entry in ipairs(list) do
        if type(entry) == 'table' and entry[by] == name then
            if found then return false end
            found = i
        end
    end
    return found
end

--- How entry i of list is named in a KEY.PATH, when the list's schema
--- names its entries by the field `by`.
---@param list table
---@param by string|nil
---@param i integer
---@return string|integer
function M.entry_key(list, by, i)
    local entry = list[i]
    local name = by and type(entry) == 'table' and entry[by]
    if type(name) == 'string' and name ~= '' and not name:find('.', 1, true) and tonumber(name) == nil
        and M.entry_position(list, by, name) == i then
        return name
    end
    return i
end

-- The schema of value[key], where s is value's: a oneOf goes by the
-- alternative value fits, and nil is past what the schema can say
local function schema_under(s, value, key)
    if s and s.oneOf then
        local fitting
        for _, alternative in ipairs(s.oneOf) do
            if pcall(schema.check, alternative, value) then fitting = alternative end
        end
        s = fitting
    end
    if s == nil then return nil end
    if s.fields then return s.fields[key] end
    return s.elements or s.assocs
end

--- The keys with each name of an entry, in a list that names them,
--- turned to the entry's position in raw. `src` names the setting in
--- errors.
---@param raw table
---@param keys (string|integer)[]
---@param src string
---@return (string|integer)[]
function M.resolve(raw, keys, src)
    local out = {}
    local s, value = cschema.file, raw
    for i, key in ipairs(keys) do
        local by = s and s.name_by
        if by and type(key) == 'string' then
            local at = M.entry_position(type(value) == 'table' and value or {}, by, key)
            if not at then
                local list = table.concat(table.move(keys, 1, i - 1, 1, {}), '.')
                error(string.format(at == false and 'more than one entry is %s in %s: %s'
                    or 'no entry %s in %s: %s', key, list, src), 0)
            end
            key = at
        end
        out[i] = key
        s = schema_under(s, value, key)
        value = type(value) == 'table' and value[key] or nil
    end
    return out
end

--- Follow keys from raw configuration to the table holding the last one,
--- an entry of a list named as M.resolve says. With `create`, a missing
--- table on the way is made; without, nil is returned. Returns the table
--- and the last key.
---@param tab table
---@param keys (string|integer)[]
---@param src string names the setting in errors
---@param create boolean|nil
---@return table|nil
---@return string|integer
function M.walk(tab, keys, src, create)
    keys = M.resolve(tab, keys, src)
    for i = 1, #keys - 1 do
        local key = keys[i]
        if tab[key] == nil then
            if not create then return nil, keys[#keys] end
            tab[key] = {}
        elseif type(tab[key]) ~= 'table' then
            error('a value that is not a table is in the way: ' .. src, 0)
        end
        tab = tab[key]
    end
    return tab, keys[#keys]
end

--- A value as written after KEY.PATH=: read as a TOML value (true, 3,
--- 'text', [1, 2]), or else taken as text.
---@param text string
---@return any
function M.parse_value(text)
    local parsed = mytoml.parse_toml('v = ' .. text)
    if parsed then
        return parsed.v
    end
    return text
end

-- A key as TOML writes it: bare when it can be
local function key_literal(k)
    if type(k) == 'string' and k:match '^[%w_-]+$' then return k end
    local out = mytoml.format_toml {[tostring(k)] = true}
    return out and out:match '^(.-) = true\n$' or tostring(k)
end

--- A value as TOML writes it on one line, for /set: a table inline.
---@param v any
---@return string
function M.literal(v)
    if type(v) ~= 'table' then
        local out = mytoml.format_toml {v = v}
        return out and out:match '^v = (.-)\n$' or tostring(v)
    end
    if next(v) == nil or #v > 0 then
        local parts = {}
        for i = 1, #v do parts[i] = M.literal(v[i]) end
        return '[' .. table.concat(parts, ', ') .. ']'
    end
    local keys = tablex.keys(v)
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for i, k in ipairs(keys) do parts[i] = key_literal(k) .. ' = ' .. M.literal(v[k]) end
    return '{' .. table.concat(parts, ', ') .. '}'
end

--- Apply a command-line override, KEY.PATH=value, to raw configuration.
--- The path is split at dots; a number indexes a list, and a name an
--- entry of a list that names them (M.resolve), as a network by its id.
--- The value is read as a TOML value (true, 3, 'text', [1, 2]), or else
--- taken as text.
function M.apply_override(tab, src)
    local keypath, value = src:match '^([^=]+)=(.*)$'
    if keypath == nil then
        error('override needs KEY.PATH=value: ' .. src, 0)
    end
    local parent, key = M.walk(tab, M.path_keys(keypath, src), src, true)
    ---@cast parent -nil made when missing
    parent[key] = M.parse_value(value)
end

local function parse(filename, text)
    if path.extension(filename) ~= '.toml' then
        error('Configuration files are TOML, named *.toml: ' .. filename, 0)
    end
    local raw, err = mytoml.parse_toml(text)
    if raw == nil then
        error(filename .. ': ' .. tostring(err), 0)
    end
    return raw
end

--- Read the configuration file chosen by /reload, else the one named by
--- --config, else hub.toml in the configuration directory.
---@param dir string
---@param flags hub.CommandLine
---@param chosen string|nil
---@return table raw
---@return string filename
local function read_file(dir, flags, chosen)
    local named = chosen or flags.config
    if named then
        local text = file.read(named)
        if not text then
            error('Failed to read configuration file: ' .. named, 0)
        end
        return parse(named, text), named
    end

    local filename = path.join(dir, 'hub.toml')
    local text = file.read(filename)
    if not text then
        error('Failed to read configuration file: ' .. filename, 0)
    end
    return parse(filename, text), filename
end

--- The first `sasl` or `oper` credential with a given name; a
--- credential's name defaults to its mechanism.
---@param credentials table[]|nil
---@param name string
---@return table|nil
function M.get_credential(credentials, name)
    for _, credential in ipairs(credentials or {}) do
        if (credential.name or credential.mechanism) == name then
            return credential
        end
    end
end

--- The credentials a `sasl` or `oper` table's `automatic` names, in
--- order. The load checks that each name is found.
---@param cfg table|nil the `sasl` or `oper` table
---@return table[]
function M.automatic_credentials(cfg)
    local credentials = {}
    if not cfg then return credentials end
    for _, name in ipairs(cfg.automatic or {}) do
        table.insert(credentials, M.get_credential(cfg.credentials, name))
    end
    return credentials
end

--- The `sasl` or `oper` credentials a command uses: the one named, or
--- without a name the `automatic` ones, or else the first. Raises when
--- there is none, or none by that name.
---@param cfg table|nil the `sasl` or `oper` table
---@param name string the command's argument, '' for none
---@return table[]
function M.pick_credentials(cfg, name)
    local credentials = cfg and cfg.credentials or {}
    if name ~= '' then
        local credential = M.get_credential(credentials, name)
        if not credential then
            error('unknown credential: ' .. name, 0)
        end
        return {credential}
    end
    local picked = M.automatic_credentials(cfg)
    if not picked[1] then
        picked[1] = credentials[1]
    end
    if not picked[1] then
        error('no credentials', 0)
    end
    return picked
end

local network_fields <const> = cschema.network.fields

-- What the schema can't say about a network, which it has checked
local function normalize_network(net)
    -- a key path reads a number as a list position (M.path_keys)
    if tonumber(net.id) then
        error(string.format('networks.%s.id: reads as a number; a key path would take it for a position', net.id), 0)
    end

    for _, section in ipairs {'sasl', 'oper'} do
        local cfg = net[section]
        for _, name in ipairs(cfg and cfg.automatic or {}) do
            if not M.get_credential(cfg.credentials, name) then
                error(string.format('networks.%s.%s.automatic: no credential named %s', net.id, section, name), 0)
            end
        end
    end

    if net.ircd == nil then
        net.ircd = network_fields.ircd.default
    end

    -- each feature is on unless turned off; the set of those on replaces
    -- the toggles
    local toggles = net.features or {}
    local set = {}
    for _, name in ipairs(cschema.features) do
        if toggles[name] ~= false then set[name] = true end
    end
    for name in pairs(set) do
        for _, needed in ipairs(cschema.feature_requires[name] or {}) do
            if not set[needed] then
                error(string.format('networks.%s.features: %s requires %s', net.id, name, needed), 0)
            end
        end
    end
    net.features = set

    net.buffers = net.buffers or {}

    if net.autoconnect == nil then net.autoconnect = network_fields.autoconnect.default end
    if net.reclaim_nick == nil then net.reclaim_nick = network_fields.reclaim_nick.default end
    local delays = network_fields.reconnect.fields
    net.reconnect = net.reconnect or {}
    net.reconnect.min_delay = net.reconnect.min_delay or delays.min_delay.default
    net.reconnect.max_delay = net.reconnect.max_delay or delays.max_delay.default
    if net.reconnect.max_delay < net.reconnect.min_delay then
        error(string.format('networks.%s.reconnect: max_delay is below min_delay', net.id), 0)
    end
    if net.rate_limit and net.rate_limit.interval <= 0 then
        error(string.format('networks.%s.rate_limit: interval must be above 0', net.id), 0)
    end
    net.layers = net.layers or {}
    for i, layer in ipairs(net.layers) do
        if layer.type == 'tls' and layer.pin then
            local ok, err = pcall(pin.parse, layer.pin)
            if not ok then
                error(string.format('networks.%s.layers[%d].pin: %s', net.id, i, err), 0)
            end
        end
    end
    net.registration = net.registration or {}
    -- the servers file's contents, or these defaults without one
    net.servers = {servers = {}, regions = {}, kline_reasons = {}, kline_tags = {}}
    return net
end

-- The servers file, a TOML file checked against cschema.servers_file:
-- {servers = {[name] = {alias, region, ipv4, ipv6, expect}},
-- regions = {[label] = {hostname, color}}, kline_reasons = {{name, reason}},
-- kline_tags, net_tracks, flags, primary_hub}
local function read_servers(net, dir)
    local name = net.servers_file
    if not name then return end
    local filename = M.resolve_path(name, dir) --[[@as string]]
    if path.extension(filename) ~= '.toml' then
        error(string.format('networks.%s.servers_file: servers files are TOML, named *.toml: %s',
            net.id, filename), 0)
    end
    local text, err = file.read(filename)
    if not text then
        error(string.format('networks.%s.servers_file: %s', net.id, err or filename), 0)
    end
    local value, perr = mytoml.parse_toml(text)
    if not value then
        error(string.format('networks.%s.servers_file %s: %s', net.id, filename, perr), 0)
    end
    schema.check(cschema.servers_file, value, {'networks', net.id, 'servers_file'})
    for k, v in pairs(value) do
        net.servers[k] = v
    end
end

--- Validate and normalize a raw configuration table. The table is copied
--- first, so the caller's stays untouched.
---@param raw table
---@return table
function M.normalize(raw)
    raw = tablex.deepcopy(raw)
    schema.check(cschema.file, raw, {})

    local networks = {}
    local seen = {}
    for _, net in ipairs(raw.networks or {}) do
        normalize_network(net)
        if seen[net.id] then
            error('Duplicate network id: ' .. net.id, 0)
        end
        seen[net.id] = true
        table.insert(networks, net)
    end

    local ui = raw.ui or {}
    ui.profile = ui.profile or cschema.file.fields.ui.fields.profile.default

    return {
        ui = ui,
        plugins = raw.plugins,
        notifications = raw.notifications,
        mention = raw.mention,
        spell = raw.spell,
        networks = networks,
    }
end

-- The configuration a file's tables make, once the command line's
-- overrides apply: normalized, with the servers files read
local function from_file(raw, filename, args)
    for _, o in ipairs(cmdline.parse(args).overrides) do
        M.apply_override(raw, o)
    end
    local cfg = M.normalize(raw)
    cfg.file = filename
    -- relative paths in a file are relative to where it is
    cfg.dir = path.dirname(path.abspath(filename))
    for _, net in ipairs(cfg.networks) do
        read_servers(net, cfg.dir)
    end
    return cfg
end

--- Load configuration from the command line and files.
---@param args string[] command line: --config and key=value overrides
---@param override table|nil raw configuration to use instead of a file
---@param chosen string|nil a file to read in place of --config
---@return table
function M.load(args, override, chosen)
    if override then
        local dir = M.config_dir()
        local cfg = M.normalize(override)
        cfg.file = '(provided)'
        cfg.dir = dir
        for _, net in ipairs(cfg.networks) do
            read_servers(net, dir)
        end
        return cfg
    end
    local raw, filename = read_file(M.config_dir(), cmdline.parse(args), chosen)
    return from_file(raw, filename, args)
end

--- Change the configuration file and load it. `edit` changes the file's
--- tables, read with how they are written (mytoml.parse_toml's layout
--- mode), so comments, order and styles stay where they still apply.
--- The file is written only when the result loads as a reload would load
--- it, overrides included, and passes every module's check_config: else
--- this raises and the file is left as it was. The file is replaced
--- whole (snowcone.replace_file), so a failed write leaves the old one; it
--- keeps its permissions and stays the file a symlink names. The reload
--- follows once the caller returns.
---@param edit fun(raw: table)
function M.save(edit)
    local cfg = HUB.state.config
    local filename = cfg and cfg.file
    if filename == nil or filename == '(provided)' then
        error('the configuration was not read from a file', 0)
    end
    local text = file.read(filename)
    if not text then
        error('Failed to read configuration file: ' .. filename, 0)
    end
    local raw, err = mytoml.parse_toml(text, {layout = true})
    if raw == nil then
        error(filename .. ': ' .. tostring(err), 0)
    end
    edit(raw)
    local out
    out, err = mytoml.format_toml(raw)
    if out == nil then
        error(filename .. ': ' .. tostring(err), 0)
    end

    -- what the writer made, read back as a reload would read it
    local reread, reread_err = mytoml.parse_toml(out)
    if reread == nil then
        error(string.format('%s: the rewritten file would not read back: %s', filename, reread_err), 0)
    end
    local candidate = from_file(reread, filename, HUB.boot.args)
    for _, entry in ipairs(HUB.current and HUB.current.modules or {}) do
        local m = entry.module
        if type(m) == 'table' and m.check_config then
            m.check_config(candidate)
        end
    end

    local ok, write_err = snowcone.replace_file(filename, out)
    if not ok then
        error('Failed to write configuration file, which is left as it was: ' .. tostring(write_err), 0)
    end
    -- not from inside the caller's frame: the reload replaces its code
    timer.start('config', 0, 'app.reload')
end

--- Configuration of one network, from the active configuration.
---@param id string
---@return table|nil
function M.network(id)
    local cfg = HUB.state.config
    if cfg then
        for _, net in ipairs(cfg.networks) do
            if net.id == id then return net end
        end
    end
end

--- Resolve a path the configuration names: a leading `~` or `~/` is the
--- home directory (`~user` is left as written), an absolute path is kept,
--- and a relative one is relative to `dir`, by default the configuration
--- file's directory (the configuration directory for a configuration not
--- read from a file). docs/CONFIG.md "Paths" describes this rule; every
--- path in the configuration goes through here.
---@param entry string|nil
---@param dir string|nil
---@return string|nil
function M.resolve_path(entry, dir)
    if entry == nil then
        return nil
    end
    if entry == '~' or entry:sub(1, 2) == '~/' then
        entry = assert(os.getenv 'HOME', 'HOME not set') .. entry:sub(2)
    end
    if path.isabs(entry) then
        return entry
    end
    if not dir then
        local cfg = HUB.state and HUB.state.config
        dir = cfg and cfg.dir or M.config_dir()
    end
    return path.join(dir, entry)
end

--- A path typed in a command, resolved as configuration paths are but
--- relative to the configuration directory.
---@param text string
---@return string
function M.user_path(text)
    return M.resolve_path(text, M.config_dir()) --[[@as string]]
end

return M
