-- Reading and validating configuration.
--
-- The result is plain data:
--   {file, dir, absent, ui, plugins, notifications, mention, spell,
--    networks = {{id, features = {[name] = true}, ...}, ...}}
-- `absent` is set when there is no file at `file` yet.
-- Secrets stay as configured (strings, {command=}, {file=}, {prompt=});
-- they are resolved at connect time by runtime/secrets.lua. A network's
-- servers file is read here into `servers`; one that can't be read fails
-- the load like the configuration file itself.
--
-- What only a feature knows how to check, such as chat's hide rules, it
-- checks itself, in its check_config (app.lua).

local pl_dir  <const> = require 'pl.dir'
local file    <const> = require 'pl.file'
local path    <const> = require 'pl.path'
local tablex  <const> = require 'pl.tablex'
local fail    <const> = require 'hub.lib.fail'
local pin     <const> = require 'hub.lib.pin'
local argv    <const> = require 'hub.runtime.argv'
local schema  <const> = require 'hub.lib.schema'
local cschema <const> = require 'hub.runtime.config_schema'
local nav     <const> = require 'hub.runtime.config_nav'
local timer   <const> = require 'hub.runtime.timer'

local M = {}

--- Directory holding configuration, plugins and saved data.
function M.config_dir()
    local config_home = os.getenv 'XDG_CONFIG_HOME'
        or path.join(assert(os.getenv 'HOME', 'HOME not set'), '.config')
    return path.join(config_home, 'snowcone')
end

--- The keys of a KEY.PATH: split at dots, a key of decimal digits
--- indexing a list, $ its last entry, and + a new one at its end
--- (M.resolve). `src` names the setting in errors.
---@param keypath string
---@param src string
---@return (string|integer)[]
function M.path_keys(keypath, src)
    local keys = {}
    for key in (keypath .. '.'):gmatch '([^.]*)%.' do
        if key == '' then
            error('empty key in ' .. src, 0)
        end
        if key:find '[= \t\r\n]' then
            error('= or a space in a key in ' .. src, 0)
        end
        table.insert(keys, key:find '^%d+$' and math.tointeger(tonumber(key)) or key)
    end
    return keys
end

--- The keys turned to positions in raw: $ to a list's last entry, + to
--- the one after it, and each name of an entry, in a list that names them
--- (schema.entry_key), to its entry's. A number names an entry there.
--- `src` names the setting in errors.
---@param raw table|nil
---@param keys (string|integer)[]
---@param src string
---@return (string|integer)[]
function M.resolve(raw, keys, src)
    local out = {}
    ---@type table|nil, any
    local s, value = cschema.file, raw
    for i, key in ipairs(keys) do
        local list = s and s ~= nav.ANY and nav.choose(s, value)
        local by = list and list.name_by
        local n = type(value) == 'table' and #value or 0
        if key == '+' or key == '$' then
            local where = table.concat(table.move(keys, 1, i - 1, 1, {}), '.')
            -- a table of any keys is a list when it has no names
            local named = type(value) == 'table' and n == 0 and next(value) ~= nil
            if list and not list.elements or named then
                error(string.format('%s is not a list, for %s to name an entry of: %s', where, key, src), 0)
            elseif key == '$' and n == 0 then
                error(string.format('no entry in %s for $ to name: %s', where, src), 0)
            end
            key = key == '$' and n or n + 1
        elseif math.type(key) == 'integer' then
            -- past a value in the way, walking says so
            if (value == nil or type(value) == 'table') and (key < 1 or key > n) then
                error(string.format('no entry %d in %s', key, src), 0)
            end
        elseif by and type(key) == 'string' then
            local at = schema.entry_position(type(value) == 'table' and value or {}, by, key)
            if not at then
                local where = table.concat(table.move(keys, 1, i - 1, 1, {}), '.')
                error(string.format(at == false and 'more than one entry is %s in %s: %s'
                    or 'no entry %s in %s: %s', key, where, src), 0)
            end
            key = at
        end
        out[i] = key
        if s then s, value = nav.descend(s, value, key) end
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
    for i = 1, #keys do
        local key = keys[i]
        if i == #keys then break end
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

-- Whether a table read with its layout has a comment anywhere in it
local function has_comment(t)
    local mt = getmetatable(t)
    local layout = mt and mt.__toml
    if layout then
        if layout.comments and layout.comments[1] then return true end
        for _, item in pairs(layout.items or {}) do
            if item.comments and item.comments[1] then return true end
        end
    end
    for _, v in pairs(t) do
        if type(v) == 'table' and has_comment(v) then return true end
    end
    return false
end

--- A value as written in an override or /set: read as a TOML value (true, 3,
--- 'text', [1, 2]), or else taken as text. TOML that is more than the one
--- value, as a line break and another key, or has a comment, is refused
--- rather than cut short.
---@param text string
---@return any
function M.parse_value(text)
    local laid = mytoml.parse_toml('v = ' .. text, {layout = true})
    if not laid then
        return text
    end
    for k in pairs(laid) do
        if k ~= 'v' then
            error('more than one TOML value: ' .. text, 0)
        end
    end
    if has_comment(laid) then
        error('a TOML value with a comment: ' .. text, 0)
    end
    return mytoml.parse_toml('v = ' .. text).v
end

-- A key as TOML writes it: bare when it can be
local function key_literal(k)
    if type(k) == 'string' and k:match '^[A-Za-z0-9_-]+$' then return k end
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
--- The path is split at dots; a number indexes a list, $ is its last
--- entry, + adds one at its end, and a name is an entry of a list that
--- names them (M.resolve), as a network by its id.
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

--- The text of a configuration file, or '' when there is no file there:
--- the configuration is then empty, and saving it makes the file. Nil and
--- why for a file that is there but can't be read.
---@param filename string
---@return string|nil text
---@return string|nil err
function M.read_text(filename)
    local text, err = file.read(filename)
    if text then return text end
    if not path.exists(filename) then return '' end
    return nil, err
end

--- Read the configuration file chosen by /reload, else the one named by
--- --config, else hub.toml in the configuration directory. A file named
--- must be there; without hub.toml, the configuration is empty.
---@param dir string
---@param flags hub.CommandLine
---@param chosen string|nil
---@return table raw
---@return string filename
---@return boolean|nil absent there is no hub.toml
local function read_file(dir, flags, chosen)
    local named = chosen or flags.config
    if named then
        local text, err = file.read(named)
        if not text then
            error('Failed to read configuration file: ' .. tostring(err), 0)
        end
        return parse(named, text), named
    end

    local filename = path.join(dir, 'hub.toml')
    local text, err = M.read_text(filename)
    if not text then
        error('Failed to read configuration file: ' .. tostring(err), 0)
    end
    return parse(filename, text), filename, not path.exists(filename) or nil
end

--- The text of the file cfg was loaded from, to change it: as read_text
--- gives it when there was no file then, else the file must still be
--- there, since a save over one taken away would hold only what it changed.
---@param cfg table
---@return string|nil text
---@return string|nil err
function M.loaded_text(cfg)
    if cfg.absent then return M.read_text(cfg.file) end
    return file.read(cfg.file)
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
---@param name string|nil the credential's name, nil for none
---@return table[]
function M.pick_credentials(cfg, name)
    local credentials = cfg and cfg.credentials or {}
    if name then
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

-- What the schema can't say about a network, which it has checked;
-- `where` names it in errors as a KEY.PATH does
local function normalize_network(net, where)
    -- a key path reads digits as a list position (M.path_keys)
    if net.id:find '^%d+$' then
        error(string.format('%s.id: is all digits; a key path would take it for a position', where), 0)
    end

    for _, section in ipairs {'sasl', 'oper'} do
        local cfg = net[section]
        for _, name in ipairs(cfg and cfg.automatic or {}) do
            if not M.get_credential(cfg.credentials, name) then
                error(string.format('%s.%s.automatic: no credential named %s', where, section, name), 0)
            end
        end
    end

    if net.socket.type == 'sctp' and not snowcone.sctp then
        error(string.format('%s.socket.type: SCTP is supported only on Linux', where), 0)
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
                error(string.format('%s.features: %s requires %s', where, name, needed), 0)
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
        error(string.format('%s.reconnect: max_delay is below min_delay', where), 0)
    end
    if net.rate_limit and net.rate_limit.interval <= 0 then
        error(string.format('%s.rate_limit: interval must be above 0', where), 0)
    end
    net.layers = net.layers or {}
    for i, layer in ipairs(net.layers) do
        if layer.type == 'tls' and layer.pin then
            local ok, err = pcall(pin.parse, layer.pin)
            if not ok then
                error(string.format('%s.layers.%d.pin: %s', where, i, err), 0)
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
    for i, net in ipairs(raw.networks or {}) do
        normalize_network(net, 'networks.' .. tostring(schema.entry_key(raw.networks, 'id', i)))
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

--- Check and complete one network's entry, as `[[networks]]` holds one,
--- given apart from the file (a plugin's, features/plugins): a copy,
--- checked by the schema and normalized as loading does the file's, with
--- its servers file read relative to dir. It raises as loading does,
--- naming the setting from networks.<id>.
---@param raw table
---@param dir string
---@return table
function M.check_network(raw, dir)
    local net = tablex.deepcopy(raw)
    local id = type(net) == 'table' and type(net.id) == 'string' and net.id or '?'
    schema.check(cschema.network, net, {'networks', id})
    normalize_network(net, 'networks.' .. id)
    read_servers(net, dir)
    return net
end

-- The configuration a file's tables make, once the command line's
-- overrides apply: normalized, with the servers files read. An override
-- that can't apply says it is one: a file changed since hub started may
-- no longer have what it names.
local function from_file(raw, filename, args)
    for _, o in ipairs(argv.parse(args).overrides) do
        local ok, err = pcall(M.apply_override, raw, o)
        if not ok then
            error('command-line override: ' .. tostring(err), 0)
        end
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
    local raw, filename, absent = read_file(M.config_dir(), argv.parse(args), chosen)
    local cfg = from_file(raw, filename, args)
    cfg.absent = absent
    return cfg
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
---
--- While /set and /unset have changes staged (runtime/config_edit.lua),
--- only their own save may write: another would change the text they
--- were staged on, and leave them to be discarded. Their save gives that
--- text, `staged`, and is refused when the file read here has another.
---@param edit fun(raw: table)
---@param staged string|nil for the save of the staged changes, the text they were staged on
function M.save(edit, staged)
    local pending = HUB.state.config_edit
    if not staged and pending and #pending.changes > 0 then
        fail.raise('changes to the configuration file are staged: /config save or /config discard them first')
    end
    local cfg = HUB.state.config
    local filename = cfg and cfg.file
    if filename == nil or filename == '(provided)' then
        fail.raise('the configuration was not read from a file')
    end
    ---@cast filename -nil fail.raise raised otherwise
    ---@cast cfg -nil it has the filename
    local text, read_err = M.loaded_text(cfg)
    if not text then
        fail.raise('Failed to read configuration file: ' .. tostring(read_err))
    end
    ---@cast text -nil fail.raise raised otherwise
    if staged and text ~= staged then
        fail.raise(filename .. ' changed since the changes were staged on it: /config discard drops them')
    end
    local raw, err = mytoml.parse_toml(text, {layout = true})
    if raw == nil then
        fail.raise(filename .. ': ' .. tostring(err))
    end
    ---@cast raw -nil fail.raise raised otherwise
    -- what edit raises passes on as it is: a failure, or a fault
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
    -- a result that wouldn't load, as a required setting left out, is
    -- the edit's to fix: the checks' messages are failures here
    fail.call(function()
        local candidate = from_file(reread, filename, HUB.boot.args)
        for _, entry in ipairs(HUB.current and HUB.current.modules or {}) do
            local m = entry.module
            if type(m) == 'table' and m.check_config then
                m.check_config(candidate)
            end
        end
    end)

    -- the first save makes the configuration directory too
    local made, made_err = pl_dir.makepath(path.dirname(path.abspath(filename)))
    if not made then
        fail.raise('Failed to write configuration file: ' .. tostring(made_err))
    end
    local ok, write_err = snowcone.replace_file(filename, out)
    if not ok then
        fail.raise('Failed to write configuration file, which is left as it was: ' .. tostring(write_err))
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

--- A file's path as snowcone shows it: under the home directory, from
--- `~`, as in ~/.config/snowcone/hub.toml.
---@param filename string
---@return string
function M.shown_path(filename)
    local home = os.getenv 'HOME'
    if home and home ~= '' and home ~= '/' then
        home = home:gsub('/+$', '')
        if filename == home then return '~' end
        if filename:sub(1, #home + 1) == home .. '/' then return '~' .. filename:sub(#home + 1) end
    end
    return filename
end

--- Resolve a path the configuration names: a leading `~` or `~/` is the
--- home directory (`~user` is left as written), an absolute path is kept,
--- and a relative one is relative to `dir`, by default the configuration
--- file's directory (the configuration directory for a configuration not
--- read from a file). The handbook's "Paths" describes this rule; every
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
