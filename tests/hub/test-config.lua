-- Loading and checking configuration (runtime/config.lua).
--
-- Run with:  snowcone tests/hub/test-config.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local FakeTransport = dofile(here .. '/fake_transport.lua')
local N = dofile(here .. '/netlib.lua')(T)
local network, boot = N.network, N.boot

-- A fresh directory, removed when the case ends
local function tempdir()
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.path'.mkdir(dir))
    T.cleanup(function() require 'pl.dir'.rmtree(dir) end)
    return dir
end

local function write(filename, text)
    local f = assert(io.open(filename, 'w'))
    f:write(text)
    f:close()
    return filename
end

local function config_module()
    T.boot()
    return T.require 'hub.runtime.config'
end

local network_toml <const> = [==[
[[networks]]
id = 'test'
socket = {type = 'tcp', host = 'test.example', port = 6667}
identity = {nick = 'me'}
]==]

-- Normalize a configuration and have every module check its part, as a
-- load does
local function check(raw)
    local cfg = T.require 'hub.runtime.config'.normalize(raw)
    for _, entry in ipairs(HUB.current.modules) do
        local m = entry.module
        if type(m) == 'table' and m.check_config then m.check_config(cfg) end
    end
    return cfg
end

T.case('--config names the file; overrides apply on top of it', function()
    local config = config_module()
    local dir = tempdir()
    local file = write(dir .. '/mine.toml', '[ui]\nprofile = "all"\n' .. network_toml)
    local cfg = config.load {'--config=' .. file, 'ui.profile=chat', 'networks.test.identity.nick=you'}
    T.eq({cfg.file, cfg.dir}, {file, dir}, 'the file, and where relative paths start')
    T.eq(cfg.ui.profile, 'chat', 'an override')
    T.eq(cfg.networks[1].identity.nick, 'you', 'an override by network id')
end)

T.case('the command line takes --config, --help and overrides, and nothing else', function()
    config_module()
    local argv = T.require 'hub.runtime.argv'
    T.eq(argv.parse {}, {help = false, overrides = {}}, 'nothing given')
    T.eq(argv.parse {'--config=a.toml', 'ui.profile=chat', '--config', 'b.toml', 'x=a=b'},
        {config = 'b.toml', help = false, overrides = {'ui.profile=chat', 'x=a=b'}},
        'either form of --config, the last one counting; overrides in order')
    T.eq(argv.parse {'-h'}.help, true, '-h')
    T.eq(argv.parse {'ui.profile=chat', '--help'}.help, true, '--help')
    for bad, err in pairs {
        ['--conifg=x.toml'] = 'unknown option: --conifg=x.toml',
        ['-x'] = 'unknown option: -x',
        hub = 'unexpected argument: hub (settings are given as key.path=value)',
        ['=x'] = 'unexpected argument: =x (settings are given as key.path=value)',
        ['--config'] = '--config needs a file: --config=PATH',
        ['--config='] = '--config needs a file: --config=PATH',
    } do
        T.raises(err, argv.parse, {bad})
    end
    T.raises('unknown option: --nope', config_module().load, {'--nope'})
end)

T.case('a configuration file must be readable TOML, named *.toml', function()
    local config = config_module()
    local dir = tempdir()
    T.raises('Configuration files are TOML, named *.toml: ' .. dir .. '/hub.conf', config.load,
        {'--config=' .. write(dir .. '/hub.conf', network_toml)})
    T.raises('Failed to read configuration file: ' .. dir .. '/missing.toml', config.load,
        {'--config=' .. dir .. '/missing.toml'})
    T.raises(dir .. '/bad.toml: ', config.load, {'--config=' .. write(dir .. '/bad.toml', 'x = = 1')})
end)

T.case('without hub.toml the configuration is empty, and a save makes the file', function()
    local config = config_module()
    -- the configuration directory, not made yet
    local dir = tempdir() .. '/snowcone'
    local real_dir = config.config_dir
    ---@diagnostic disable-next-line: duplicate-set-field
    config.config_dir = function() return dir end
    T.cleanup(function() config.config_dir = real_dir end)

    local cfg = config.load {}
    T.eq({cfg.file, #cfg.networks}, {dir .. '/hub.toml', 0}, 'empty, from where the file would be')
    T.raises('Failed to read configuration file: ' .. dir .. '/named.toml', config.load,
        {'--config=' .. dir .. '/named.toml'})

    -- /config shows it as an empty file, and a save makes it, the
    -- directory too
    HUB.state.config = cfg
    local view = T.require 'hub.runtime.config_edit'.view()
    T.eq({view.error, view.text}, {nil, ''}, 'an empty file to /config')
    config.save(function(raw) raw.ui = {theme = 'classic'} end)
    T.eq(require 'pl.file'.read(dir .. '/hub.toml'), '[ui]\ntheme = "classic"\n', 'written')

    -- a file that is there but can't be read isn't taken as empty
    assert(os.execute(string.format('chmod 000 %q', dir .. '/hub.toml')))
    T.cleanup(function() os.execute(string.format('chmod 644 %q', dir .. '/hub.toml')) end)
    T.raises('Failed to read configuration file: ' .. dir .. '/hub.toml', config.load, {})
end)

T.case('a path under the home directory is shown from ~', function()
    local config = config_module()
    local home = assert(os.getenv 'HOME'):gsub('/+$', '')
    T.eq(config.shown_path(home .. '/.config/snowcone/hub.toml'), '~/.config/snowcone/hub.toml', 'under it')
    T.eq(config.shown_path(home), '~', 'the directory itself')
    T.eq(config.shown_path(home .. 'x/hub.toml'), home .. 'x/hub.toml', 'not a directory that only starts the same')
    T.eq(config.shown_path('/etc/hub.toml'), '/etc/hub.toml', 'elsewhere')
end)

T.case('networks are checked as a whole: ids, reconnect delays, rate limits', function()
    local config = config_module()
    local function net(extra)
        local n = {id = 'test', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'me'}}
        for k, v in pairs(extra or {}) do n[k] = v end
        return n
    end
    T.raises('Duplicate network id: test', config.normalize, {networks = {net(), net()}})
    -- named in the error as a KEY.PATH names it: by number when its id can't be
    for id, name in pairs {['a.b'] = 1, ['a b'] = 1, ['a=b'] = 1, ['a@b'] = 'a@b', [''] = 1} do
        T.raises('Pattern failure in networks.' .. name .. '.id: expected letters, digits, _ and -',
            config.normalize, {networks = {net {id = id}}})
    end
    for _, id in ipairs {'1', '0', '01'} do
        T.raises('networks.1.id: is all digits', config.normalize, {networks = {net {id = id}}})
    end
    for _, id in ipairs {'-1', '0x1', '1e3'} do
        T.eq(config.normalize {networks = {net {id = id}}}.networks[1].id, id, 'not all digits: ' .. id)
    end
    T.eq(config.normalize {networks = {net {id = '2600net'}}}.networks[1].id, '2600net', 'digits first')
    T.raises('networks.test.reconnect: max_delay is below min_delay', config.normalize,
        {networks = {net {reconnect = {min_delay = 10, max_delay = 5}}}})
    local cfg = config.normalize {networks = {net()}}
    T.eq(cfg.networks[1].reconnect, {min_delay = 1, max_delay = 300}, 'default delays')
    T.eq({cfg.networks[1].autoconnect, cfg.networks[1].reclaim_nick}, {true, true}, 'default flags')
end)

T.case('a servers file must be readable TOML that fits its schema', function()
    local config = config_module()
    local dir = tempdir()
    local function load_with(servers_file)
        local text = network_toml .. 'servers_file = "' .. servers_file .. '"\n'
        return config.load {'--config=' .. write(dir .. '/hub.toml', text)}
    end
    T.raises('networks.test.servers_file: servers files are TOML, named *.toml', load_with, 'servers.txt')
    T.raises('networks.test.servers_file: ', load_with, 'missing.toml')
    write(dir .. '/bad.toml', 'x = = 1')
    T.raises('networks.test.servers_file ' .. dir .. '/bad.toml: ', load_with, 'bad.toml')
    write(dir .. '/servers.toml', '[servers.a]\nregion = "EU"\n')
    T.eq(load_with('servers.toml').networks[1].servers.servers.a.region, 'EU', 'relative to the configuration')
end)

T.case('configuration paths: ~ is home, absolute kept, relative beside the file', function()
    local config = config_module()
    local home = assert(os.getenv 'HOME')
    T.eq(config.resolve_path('~', '/cfg'), home, '~ alone')
    T.eq(config.resolve_path('~/k.pem', '/cfg'), home .. '/k.pem', '~/')
    T.eq(config.resolve_path('~bob/k.pem', '/cfg'), '/cfg/~bob/k.pem', '~user is not expanded')
    T.eq(config.resolve_path('/etc/k.pem', '/cfg'), '/etc/k.pem', 'absolute')
    T.eq(config.resolve_path('a/~/k.pem', '/cfg'), '/cfg/a/~/k.pem', '~ only at the start')
    T.eq(config.user_path('~/k.pem'), home .. '/k.pem', 'typed paths too')
    T.eq(config.user_path('k.pem'), config.config_dir() .. '/k.pem', 'typed paths: the configuration directory')
end)

T.case('a command picks the credential it names, the automatic ones, or the first', function()
    local config = config_module()
    local creds = {automatic = {'b'}, credentials = {{name = 'a'}, {name = 'b'}, {mechanism = 'c'}}}
    T.eq(config.pick_credentials(creds, 'c'), {{mechanism = 'c'}}, 'by name, a mechanism by default')
    T.eq(config.pick_credentials(creds, nil), {{name = 'b'}}, 'the automatic ones')
    T.eq(config.pick_credentials({credentials = creds.credentials}, nil), {{name = 'a'}}, 'else the first')
    T.raises('unknown credential: d', config.pick_credentials, creds, 'd')
    T.raises('no credentials', config.pick_credentials, nil, nil)
end)

T.case('network defaults', function()
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {{
        id = 'example',
        socket = {type = 'tcp', host = 'irc.example.test', port = 6697},
        identity = {nick = 'n'},
        layers = {{type = 'tls'}},
    }}}}
    local net = HUB.state.config.networks[1]
    T.eq(net.features.snotice and net.features.chat, true, 'all features')
    T.eq({net.autoconnect, net.reclaim_nick}, {true, true}, 'flags')
    T.eq(net.reconnect, {min_delay = 1, max_delay = 300}, 'reconnect')
    T.eq(fake.last().socket.host, 'irc.example.test', 'connects')
    T.eq(fake.last().layers[1].type, 'tls', 'layers')

    local ok, err = pcall(check, {networks = {{
        socket = {type = 'tcp', host = 'irc.example.test', port = 6697},
        identity = {nick = 'n'},
    }}})
    T.eq(ok, false, 'id is required')
    T.ok(err:find('networks.1.id', 1, true), err)
end)

T.case('buffers are checked for repeated names and labels', function()
    T.boot()
    local function load(buffers)
        return pcall(check, {networks = {network('x', {buffers = buffers})}})
    end
    T.ok(load {{name = '#a', label = 'a', activity = false, mention = {patterns = {}}}, {name = '#b', label = false, hidden = true}}, 'accepted')
    local ok, err = load {{name = '#a'}, {name = '#A'}}
    T.ok(not ok and err:find('networks.x.buffers.#A: the same buffer as networks.x.buffers.#a', 1, true),
        tostring(err))
    ok, err = load {{name = '#a', label = 'q'}, {name = '#b', label = 'q'}}
    T.ok(not ok and err:find('networks.x.buffers.#b.label: q is already the label of networks.x.buffers.#a', 1, true),
        tostring(err))
    ok, err = load {{name = '#a', label = true}}
    T.ok(not ok and err:find('networks.x.buffers.#a.label', 1, true), tostring(err))
    ok, err = load {{name = '#a', label = 'ab'}}
    T.ok(not ok and err:find('one letter or digit', 1, true), tostring(err))
    ok, err = load {{name = '#a', level = 'quiet'}}
    T.ok(not ok and err:find('Unexpected field', 1, true), tostring(err))
end)

T.case('hide rules are checked at load', function()
    T.boot()
    local function load(hide)
        local ok, result = pcall(check, {networks = {network('x', {hide = hide})}})
        return ok, ok and result.networks[1].hide or result
    end
    local ok, rules = load {{buffer = '#a', nick = {'b', 'c'}, pattern = '^x'}, {command = 'JOIN', action = 'show'}}
    T.ok(ok, tostring(rules))
    T.eq(rules[1], {buffer = {'#a'}, nick = {'b', 'c'}, pattern = {'^x'}, action = 'hide'}, 'every field a list')
    T.eq(rules[2].command, {'JOIN'}, 'command')
    local _, none = load(nil)
    T.eq(none, {}, 'none')
    local function fails(hide, needle)
        local done, err = load(hide)
        T.ok(not done and tostring(err):find(needle, 1, true), tostring(err))
    end
    fails({{action = 'hide'}}, 'networks.x.hide.1: matches every message')
    fails({{nick = 'a'}, {nick = 'b', pattern = 'x', regex = 'y'}}, 'networks.x.hide.2: a pattern or a regex, not both')
    fails({{pattern = '[x'}}, 'networks.x.hide.1.pattern.1: ')
    fails({{pattern = 'ok', nick = 'a'}, {pattern = {'fine', 'a%b'}}}, 'networks.x.hide.2.pattern.2: missing arguments to %b')
    fails({{nick = 'a', action = 'drop'}}, 'action must be one of discard, hide, show')
    fails({{command = 'join'}}, 'an IRC command in capitals')
    -- what never matches
    fails({{nick = {}}}, 'networks.x.hide.1.nick: an empty list matches nothing')
    fails({{buffer = '#a', pattern = {}}}, 'networks.x.hide.1.pattern: an empty list matches nothing')
    fails({{command = {'JOIN', 'PING'}}}, 'networks.x.hide.1.command.2: no buffer holds PING')
    fails({{command = '404'}}, 'no buffer holds 404')
    T.ok((load {{command = {'474', 'KICK', 'WALLOPS'}}}), 'channel errors by their digits')
    fails({{nick = {'ok', 'bot!*@*'}}}, 'networks.x.hide.1.nick.2: bot!*@* is matched exactly')
    fails({{account = 'some one'}}, 'networks.x.hide.1.account.1: some one is matched exactly')
    fails({{command = {'JOIN', 'PART'}, pattern = 'x'}}, 'networks.x.hide.1: a pattern or regex matches only PRIVMSG and NOTICE')
    T.ok((load {{command = {'JOIN', 'NOTICE'}, pattern = 'x'}}), 'a pattern with NOTICE among the commands')
    T.ok((load {{nick = 'a', action = 'discard'}}), 'discard')
    fails({{nick = 'a', level = 1}}, 'Unexpected field')
    if pcall(require, 'rex_pcre2') then
        fails({{regex = '('}}, 'networks.x.hide.1.regex.1: ')
    else
        fails({{regex = 'x'}}, 'networks.x.hide.1.regex.1: regular expressions need rex_pcre2')
    end
end)

T.case('mention regexes are checked at load, and need rex_pcre2', function()
    T.boot()
    local regex = T.require 'hub.lib.regex'
    local function load(raw)
        return pcall(check, raw)
    end
    local buffered = {networks = {network('x', {buffers = {{name = '#a', mention = {regexes = {'ok'}}}}})}}
    local ok, err = load(buffered)
    if regex.available then
        T.ok(ok, tostring(err))
        ok, err = load {mention = {regexes = {'fine', '('}}}
        T.ok(not ok and err:find('mention.regexes.2: ', 1, true), tostring(err))
        ok, err = load {networks = {network('x', {mention = {regexes = {'[a'}}})}}
        T.ok(not ok and err:find('networks.x.mention.regexes.1: ', 1, true), tostring(err))
    else
        T.ok(not ok and err:find('networks.x.buffers.#a.mention.regexes.1: regular expressions need rex_pcre2', 1, true),
            tostring(err))
    end
    ok, err = load {mention = {patterns = {'^ok', 'me('}}}
    T.ok(not ok and err:find('mention.patterns.2: unfinished capture', 1, true), tostring(err))
    ok, err = load {networks = {network('x', {buffers = {{name = '#a', mention = {patterns = {'a['}}}}})}}
    T.ok(not ok and err:find("networks.x.buffers.#a.mention.patterns.1: malformed pattern (missing ']')", 1, true),
        tostring(err))
    ok, err = load {networks = {network('x', {watches = {{pattern = 'fine'}, {pattern = 'x('}}})}}
    T.ok(not ok and err:find('networks.x.watches.2.pattern: ', 1, true), tostring(err))
end)

T.case('an invalid configuration on reload leaves the old one active', function()
    boot {network('test')}
    local before = HUB.state.config
    local ok, err = T.reload {config = {networks = {{id = 'bad'}}}}
    T.eq(ok, false, 'reload fails')
    T.ok(err:find('Missing field', 1, true), err)
    T.ok(HUB.state.config == before, 'old configuration kept')

    ok, err = T.reload {config = {networks = {network('x', {features = {nope = true}})}}}
    T.eq(ok, false, 'unknown feature')
    T.ok(err:find('Unexpected field networks.x.features.nope', 1, true), err)

    ok, err = T.reload {config = {networks = {network('x', {features = {snotice = false, admin = false, topology = false}})}}}
    T.eq(ok, false, 'a feature without one it requires')
    T.ok(err:find('networks.x.features: oper requires snotice', 1, true), err)
    T.ok(T.reload {config = {networks = {network('x', {features = {admin = false, topology = false, chat = false}})}}}, 'with it')

    -- what the modules check themselves (check_config)
    for needle, net in pairs {
        ['networks.x.hide.1: matches every message'] = network('x', {hide = {{action = 'hide'}}}),
        ['networks.x.buffers.#A: the same buffer as'] = network('x', {buffers = {{name = '#a'}, {name = '#A'}}}),
        ['networks.x.mention.patterns.1: '] = network('x', {mention = {patterns = {'('}}}),
        ['networks.x.watches.1.pattern: '] = network('x', {watches = {{pattern = '('}}}),
    } do
        local current = HUB.current
        ok, err = T.reload {config = {networks = {net}}}
        T.eq(ok, false, needle)
        T.ok(err:find(needle, 1, true), err)
        T.ok(HUB.current == current, 'the old generation kept')
    end

    ok, err = T.reload {config = {networks = {network('x', {features = {snotice = false, oper = false, admin = false, chat = false}})}}}
    T.eq(ok, false, 'topology, which only snotice shows')
    T.ok(err:find('networks.x.features: topology requires snotice', 1, true), err)

    ok, err = T.reload {config = {networks = {network('x', {features = {oper = false, topology = false, chat = false}})}}}
    T.eq(ok, false, 'admin, which is for operators')
    T.ok(err:find('networks.x.features: admin requires oper', 1, true), err)
    T.ok(T.reload {config = {networks = {network('x', {features = {topology = false, chat = false}})}}},
        'admin with oper')

    -- names the client knows, not only words
    ok, err = T.reload {config = {ui = {profile = 'dashbaord'}}}
    T.eq(ok, false, 'an unknown profile')
    T.ok(err:find('ui.profile must be one of all, chat, dashboard, not dashbaord', 1, true), err)
    ok, err = T.reload {config = {notifications = {backend = 'growl'}}}
    T.eq(ok, false, 'an unknown notification backend')
    T.ok(err:find('notifications.backend must be one of bell, iterm2, notify-send, terminal-notifier, not growl', 1, true), err)
    ok, err = T.reload {config = {notifications = {backend = 'terminal-notifier', activate = '-execute'}}}
    T.eq(ok, false, 'an option for a bundle identifier')
    T.ok(err:find('notifications.activate', 1, true) and err:find('a bundle identifier', 1, true), err)
end)

T.case('the SASL mechanisms configuration takes are the ones hub speaks', function()
    T.boot()
    local cschema = T.require 'hub.runtime.config_schema'
    local source = assert(require 'pl.file'.read(T.here .. '/../../hub/net/sasl/init.lua'))
    local spoken = {}
    for name in source:gmatch "mechanism == '([^']+)'" do table.insert(spoken, name) end
    table.sort(spoken)
    local allowed = {table.unpack(cschema.sasl_mechanisms)}
    table.sort(allowed)
    T.eq(allowed, spoken, 'the same mechanisms')

    local ok, err = T.reload {config = {networks = {network('x', {sasl = {credentials = {{mechanism = 'PLAN'}}}})}}}
    T.eq(ok, false, 'a misspelled mechanism')
    T.ok(err:find('networks.x.sasl.credentials.1.mechanism must be one of', 1, true), err)
end)

T.case('each notification backend configuration takes has its module', function()
    T.boot()
    local cschema = T.require 'hub.runtime.config_schema'
    for _, name in ipairs(cschema.notification_backends) do
        T.ok(require 'pl.path'.isfile(T.here .. '/../../hub/features/notify/' .. name .. '.lua'), name)
    end
end)

T.case('the profiles configuration takes are the view rotations', function()
    T.boot()
    local values = T.require 'hub.runtime.config_schema'.file.fields.ui.fields.profile.values
    local profiles = T.require 'hub.ui.control'.profiles
    for name in pairs(values) do T.ok(profiles[name], 'a rotation: ' .. name) end
    for name in pairs(profiles) do T.ok(values[name], 'configurable: ' .. name) end
end)

-- Visit every schema under `schema`: visit(schema, path, name), where name
-- is the field's key, if it is a field
local function walk_schema(schema, path, visit, name)
    visit(schema, path, name)
    for key, field in pairs(schema.fields or {}) do
        walk_schema(field, path .. '.' .. key, visit, key)
    end
    if schema.elements then walk_schema(schema.elements, path .. '[]', visit) end
    if schema.assocs then walk_schema(schema.assocs, path .. '.*', visit) end
    for i, alternative in ipairs(schema.oneOf or {}) do
        walk_schema(alternative, path .. '|' .. (alternative.label or i), visit)
    end
end

-- The handbook's configuration reference is made from these (docs/gen)
T.case('the schema says what each field is for, and names each alternative', function()
    T.boot()
    local cschema = T.require 'hub.runtime.config_schema'
    local function visit(schema, path, name)
        -- a table of named fields is described by its fields
        if name and not schema.fields then
            T.ok(schema.doc, 'a doc: ' .. path)
        end
        for i, alternative in ipairs(schema.oneOf or {}) do
            T.ok(alternative.label, string.format('a label: %s alternative %d', path, i))
        end
    end
    walk_schema(cschema.file, 'file', visit)
    walk_schema(cschema.servers_file, 'servers_file', visit)
end)

T.case("the schema's defaults pass it", function()
    T.boot()
    local cschema = T.require 'hub.runtime.config_schema'
    local schema = T.require 'hub.lib.schema'
    local function visit(field, path)
        if field.default ~= nil then
            T.ok(pcall(schema.check, field, field.default), 'the default passes: ' .. path)
        end
    end
    walk_schema(cschema.file, 'file', visit)
    walk_schema(cschema.servers_file, 'servers_file', visit)
end)

T.case('a failed choice names each alternative by its label', function()
    T.boot()
    local ok, err = T.reload {config = {networks = {{
        id = 'x', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'n'},
        layers = {{type = 'tls', pin = 'nothex'}},
    }}}}
    T.eq(ok, false, 'a bad pin')
    T.ok(err:find('socks5: ', 1, true) and err:find('http: ', 1, true) and err:find('tls: ', 1, true), err)
end)

T.case('a schema error names a network by its id', function()
    T.boot()
    local ok, err = T.reload {config = {networks = {
        {id = 'x', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'n'}},
        {id = 'y', socket = {type = 'tcp', host = 'h', port = 0}, identity = {nick = 'n'}},
    }}}
    T.eq(ok, false, 'port 0')
    T.ok(err:find('networks.y.socket.port', 1, true), err)
end)

T.case('every feature requirement names known features', function()
    T.boot()
    local cschema = T.require 'hub.runtime.config_schema'
    T.eq(T.feature_names, cschema.features, 'the test library knows them all')
    local known = {}
    for _, name in ipairs(cschema.features) do known[name] = true end
    for name, needs in pairs(cschema.feature_requires) do
        T.ok(known[name], 'known: ' .. name)
        for _, needed in ipairs(needs) do
            T.ok(known[needed] and needed ~= name, name .. ' requires known ' .. needed)
        end
    end
end)

T.case('an SCTP socket loads only where snowcone.sctp says it is built', function()
    T.boot()
    local net = {networks = {{id = 'x', socket = {type = 'sctp', host = 'h', port = 6697}, identity = {nick = 'n'}}}}
    local built = snowcone.sctp
    snowcone.sctp = true
    local ok_built, err_built = pcall(check, net)
    snowcone.sctp = false
    local ok_not, err_not = pcall(check, net)
    snowcone.sctp = built
    T.ok(ok_built, 'accepted where built: ' .. tostring(err_built))
    T.ok(not ok_not and err_not:find('networks.x.socket.type: SCTP is supported only on Linux', 1, true),
        'refused elsewhere, saying why: ' .. tostring(err_not))
end)

T.case("a socket's local_address is an IP address", function()
    T.boot()
    local function load(socket)
        return pcall(check, {networks = {{id = 'x', socket = socket, identity = {nick = 'n'}}}})
    end
    for _, address in ipairs {'192.0.2.7', '2001:db8::7', 'fe80::1%en0', '0.0.0.0', '::'} do
        local ok, err = load {type = 'tcp', host = 'h', port = 1, local_address = address}
        T.ok(ok, address .. ' accepted: ' .. tostring(err))
    end
    for _, address in ipairs {'irc.test', 'en0', '192.0.2', '192.0.2.7%en0', 'fe80::1%', '192.0.2.7:0',
                              '[::1]', '192.0.2.7\0'} do
        local ok, err = load {type = 'tcp', host = 'h', port = 1, local_address = address}
        T.ok(not ok and err:find('networks.x.socket.local_address: not an IP address: ' .. address, 1, true),
            address .. ' refused: ' .. tostring(err))
    end
    T.ok(not load {type = 'tcp', host = 'h', port = 1, local_address = ''}, 'empty refused')
    T.ok(not load {type = 'unix', path = '/p', local_address = '192.0.2.7'}, 'a UNIX socket has none')
end)

T.case('the schema accepts network settings in every form, and refuses what would break a line', function()
    T.boot()
    T.ok(pcall(check, {networks = {{id = 'x', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'n'}}}}),
        'baseline accepted')
    T.ok(pcall(check, {networks = {{id = 'x', socket = {type = 'unix', path = '/p'}, identity = {nick = 'n'}}}}),
        'a local socket accepted')
    T.ok(pcall(check, {networks = {{id = 'x', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'n'},
        rate_limit = {burst = 5, interval = 0.5}}}}), 'a rate limit accepted')
    local ok, err = pcall(check, {networks = {{id = 'x', socket = {type = 'tcp', host = 'h', port = 1},
        identity = {nick = 'n'}, layers = {{type = 'http', host = 'p', port = 8080, username = 'a:b'}}}}})
    T.ok(not ok and err:find('expected no colon', 1, true), 'the reason is given: ' .. tostring(err))
    for _, good in ipairs {
        {layers = {{type = 'http', host = 'p', port = 8080, username = 'u', password = ''}}},
        {layers = {{type = 'socks5', host = 'p', port = 1080, username = 'u', password = 'p'}}},
        {layers = {{type = 'socks4', host = 'p', port = 1080}}},
        {layers = {{type = 'socks4', host = 'p', port = 1080, resolve = 'client'}}},
        {layers = {{type = 'socks5', host = 'p', port = 1080, resolve = 'proxy'}}},
        {layers = {{type = 'http', host = 'p', port = 8080, resolve = 'client'}}},
        {layers = {{type = 'tls', pin = 'sha256:' .. string.rep('0123456789ABCDEF', 4)}}},
        {layers = {{type = 'tls', pin = 'SHA512:' .. string.rep('0123456789abcdef', 8)}}},
        {layers = {{type = 'tls', pin = 'sha3-256:' .. string.rep('ab', 32)}}},
        {layers = {{type = 'tls', pin = 'shake256:' .. string.rep('ab', 48)}}},
        {layers = {{type = 'tls', pin = 'sha2-256:' .. string.rep('ab', 32)}}},
        {websocket = {}},
        {websocket = {host = 'irc.example:443', path = '/irc?a=b', origin = 'https://irc.example'}},
        {websocket = {subprotocols = {}}},
        {websocket = {subprotocols = {'text.ircv3.net', 'binary.ircv3.net'}}},
        {registration = {username = 'me/libera', password = 'p', capabilities = {'-batch'}}},
        {identity = {nick = 'n', realname = 'Real Name'}},
        {layers = {{type = 'tls', client_cert = {file = 'c.pem'}, client_key = {store = 'pkcs11:id=%01'}}}},
        {sasl = {credentials = {{mechanism = 'ECDSA-NIST256P-CHALLENGE', username = 'u', key = {store = 'pkcs11:x'}}}}},
        {sasl = {automatic = {'EXTERNAL', 'main'},
            credentials = {{mechanism = 'EXTERNAL'}, {name = 'main', mechanism = 'PLAIN'}}}},
        {oper = {automatic = {'main', 'challenge'}, credentials = {
            {name = 'main', mechanism = 'password', username = 'o', password = {prompt = 'oper'}},
            {mechanism = 'challenge', username = 'o', key = {store = 'pkcs11:x'}, password = 'pw'},
        }}},
    } do
        local net = {id = 'x', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'n'}}
        for k, v in pairs(good) do net[k] = v end
        T.ok(pcall(check, {networks = {net}}), 'accepted: ' .. require 'pl.pretty'.write(good, ''))
    end
    for _, bad in ipairs {
        {identity = {nick = 'has space'}},
        {identity = {nick = 'n', user = 'a\nb'}},
        {identity = {nick = 'n', realname = 'a\rb'}},
        {registration = {password = 'line\nbreak'}},
        {registration = {username = 'a:b', password = 'x'}},
        {registration = {capabilities = {'a b'}}},
        {oper = {credentials = {{mechanism = 'password', username = 'o p', password = 'x'}}}},
        {oper = {credentials = {{mechanism = 'challenge', username = 'o\r', key = 'k'}}}},
        {oper = {credentials = {{mechanism = 'password', username = 'o', key = 'k'}}}},
        {oper = {credentials = {{mechanism = 'challenge', username = 'o'}}}},
        {oper = {credentials = {{mechanism = 'OPER', username = 'o', password = 'x'}}}},
        {oper = {automatic = true}},
        {challenge = {username = 'o', key = 'k'}},
        {identity = {nick = 'n', gecos = 'g'}},
        {socket = {type = 'tcp', host = 'h', port = 1, fingerprint = 'x'}},
        {layers = {{type = 'tls', use_store = true}}},
        {layers = {{type = 'tls', client_key = {store = ''}}}},
        {registration = {password = {store = 'pkcs11:x'}}},
        {sasl = {credentials = {{mechanism = 'EXTERNAL', use_store = true}}}},
        {sasl = {automatic = {'PLAIN'}, credentials = {{name = 'main', mechanism = 'PLAIN'}}}},
        {oper = {automatic = {'missing'}, credentials = {{mechanism = 'password', username = 'o', password = 'x'}}}},
        {socket = {}},
        {socket = {type = 'tcp', host = 'h'}},
        {socket = {type = 'tcp', host = 'h', port = 0}},
        {socket = {type = 'unix', path = '/p', host = 'h'}},
        {socket = {type = 'unix', path = '/p', port = 1}},
        {socket = {host = 'h', port = 1}},
        {socket = {path = '/p'}},
        {socket = {type = 'udp', host = 'h', port = 1}},
        {socket = {type = 'unix', host = 'h', port = 1}},
        {socket = {type = 'tcp', path = '/p'}},
        {socket = {type = 'sctp', path = '/p'}},
        {socket = {type = 'sctp', host = 'h'}},
        {socket = {type = 'unix', path = ''}},
        {socket = {type = 'tcp', host = '', port = 1}},
        {layers = {{type = 'socks5', host = '', port = 1080}}},
        {layers = {{type = 'http', host = 'h\r\nX: y', port = 8080}}},
        {layers = {{type = 'socks4', host = 'a b', port = 1080}}},
        {layers = {{type = 'socks4', host = 'p', port = 1080, username = 'u'}}},
        {layers = {{type = 'socks4', host = 'p', port = 1080, password = 'p'}}},
        {layers = {{type = 'socks5', host = 'p', port = 1080, resolve = 'local'}}},
        {layers = {{type = 'http', host = 'p', port = 8080, resolve = true}}},
        {layers = {{type = 'socks5', host = 'p', port = 1080, username = '', password = 'x'}}},
        {layers = {{type = 'socks5', host = 'p', port = 1080, username = 'u', password = ''}}},
        {layers = {{type = 'http', host = 'p', port = 8080, username = 'a:b', password = 'x'}}},
        {layers = {{type = 'tls', pin = 'sha256:' .. string.rep('a', 63)}}},
        {layers = {{type = 'tls', pin = 'tls=' .. string.rep('a', 64)}}},
        {layers = {{type = 'tls', pin = string.rep('a', 64)}}},
        {layers = {{type = 'tls', pin = 'nope:' .. string.rep('a', 64)}}},
        {layers = {{type = 'tls', pin = 'sha512:' .. string.rep('a', 64)}}},
        {layers = {{type = 'tls', pin = 'shake256:' .. string.rep('a', 63)}}},
        {layers = {{type = 'websocket'}}},
        {websocket = {path = 'irc'}},
        {websocket = {path = '/a b'}},
        {websocket = {host = 'h\r\nX: y'}},
        {websocket = {host = ''}},
        {websocket = {origin = 'a b'}},
        {websocket = {subprotocols = {'irc'}}},
        {websocket = {subprotocols = 'text.ircv3.net'}},
        {rate_limit = {burst = 5}},
        {rate_limit = {interval = 2}},
        {rate_limit = {burst = 0, interval = 2}},
        {rate_limit = {burst = 1.5, interval = 2}},
        {rate_limit = {burst = 5, interval = 0}},
        {reconnect = {min_delay = 0, max_delay = 1}},
        {rate_limit = {burst = 5, interval = 0/0}},
        {reconnect = {min_delay = 1, max_delay = math.huge}},
        {watches = {{pattern = 'x', color = 'duration'}}},
        {watches = {{pattern = 'x', color = 'orange'}}},
        {identity = {nick = 'n', user = ':x'}},
        {snomask = ':+s'},
        {oper = {credentials = {{mechanism = 'password', username = ':o', password = 'x'}}}},
    } do
        local net = {id = 'x', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'n'}}
        for k, v in pairs(bad) do net[k] = v end
        T.ok(not pcall(check, {networks = {net}}), 'rejected: ' .. require 'pl.pretty'.write(bad, ''))
    end
end)

T.case('overrides reach any setting, with TOML values', function()
    T.boot {}
    local config = T.require 'hub.runtime.config'
    local raw = {networks = {{id = 'libera'}, {id = 'oftc'}}}
    config.apply_override(raw, 'networks.oftc.reclaim_nick=false')
    config.apply_override(raw, 'networks.1.features.chat=false')
    config.apply_override(raw, 'ui.profile=chat')
    config.apply_override(raw, "mention.patterns=['a=b']")
    T.eq(raw, {
        networks = {{id = 'libera', features = {chat = false}}, {id = 'oftc', reclaim_nick = false}},
        ui = {profile = 'chat'},
        mention = {patterns = {'a=b'}},
    }, 'applied')
    for _, bad in ipairs {'ui.profile', 'networks.nope.x=1', 'ui..x=1', 'ui.profile.x=1'} do
        local ok, err = pcall(config.apply_override, raw, bad)
        T.ok(not ok and not tostring(err):find 'traceback', bad .. ': ' .. tostring(err))
    end
    T.raises('no entry 3 in networks.3.id=x', config.apply_override, raw, 'networks.3.id=x')
    T.raises('no entry 0 in networks.0.id=x', config.apply_override, raw, 'networks.0.id=x')
    config.apply_override(raw, 'networks.+.id=x')
    T.eq(raw.networks[3], {id = 'x'}, '+ adds one at the end')
    config.apply_override(raw, 'networks.$.quit_message=bye')
    T.eq(raw.networks[3], {id = 'x', quit_message = 'bye'}, '$ is the last')
    T.raises('ui is not a list, for $ to name an entry of: ui.$.x=1', config.apply_override, raw, 'ui.$.x=1')
    T.raises('no entry in plugins.x for $ to name', config.apply_override, raw, 'plugins.x.$=1')
    config.apply_override(raw, 'plugins.x.level=3')
    T.raises('plugins.x is not a list, for + to name an entry of', config.apply_override, raw, 'plugins.x.+=1')
    T.raises('no entry 0x1 in networks', config.apply_override, raw, 'networks.0x1.id=y')
end)

T.case('a value is one TOML value, or text; anything more is refused', function()
    T.boot {}
    local config = T.require 'hub.runtime.config'
    T.eq(config.parse_value "'bye'", 'bye', 'a string')
    T.eq(config.parse_value '[1, 2]', {1, 2}, 'a list')
    T.eq(config.parse_value 'back soon', 'back soon', 'text that is not TOML')
    T.eq(config.parse_value 'a # b', 'a # b', 'all of it')
    T.raises('more than one TOML value', config.parse_value, '1\nb = 2')
    T.raises('a TOML value with a comment', config.parse_value, "'bye' # note")
    T.raises('a TOML value with a comment', config.parse_value, '[1, # one\n2]')
    T.raises('command-line override: no entry 3 in networks.3.x=1', config.load,
        {'--config=' .. write(tempdir() .. '/a.toml', network_toml), 'networks.3.x=1'})
end)

-- A network that stays unconnected, so a case leaves no connection behind
local idle_network_toml <const> = network_toml .. 'autoconnect = false\n'

T.case('a save rewrites the file, keeping its layout, and reloads it', function()
    config_module()
    local dir = tempdir()
    local file = write(dir .. '/hub.toml', '# mine\n[ui]\nprofile = \'chat\' # kept\n' .. idle_network_toml)
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    local generation = HUB.current.id
    local config = T.require 'hub.runtime.config'
    config.save(function(raw) raw.ui.theme = 'classic' end)
    T.eq(require 'pl.file'.read(file),
        "# mine\n[ui]\n# kept\nprofile = 'chat'\ntheme = \"classic\"\n\n" .. idle_network_toml, 'the file')
    T.wait_until(function() return HUB.current.id ~= generation end, 'reloaded')
    T.eq(HUB.state.config.ui.theme, 'classic', 'in effect')
end)

T.case('a save keeps the file\'s mode and its symlink, and leaves no other file', function()
    config_module()
    local dir = tempdir()
    local real = write(dir .. '/real.toml', idle_network_toml)
    local link = dir .. '/hub.toml'
    assert(os.execute(string.format('chmod 640 %q && ln -s real.toml %q', real, link)))
    local function ls(flags, name)
        local p = assert(io.popen(string.format('ls %s %q', flags, name)))
        local out = p:read 'a'
        p:close()
        return out
    end
    T.ok(T.reload {config_file = link}, 'loaded through the link')
    T.require 'hub.runtime.config'.save(function(raw) raw.networks[1].quit_message = 'bye' end)
    T.ok(require 'pl.file'.read(real):find('quit_message = "bye"', 1, true), 'into the file the link names')
    T.eq(ls('-ld', link):sub(1, 1), 'l', 'still a link')
    T.eq(ls('-l', real):sub(1, 10), '-rw-r-----', 'mode kept')
    T.eq(ls('-A', dir), 'hub.toml\nreal.toml\n', 'no temporary file left')
end)

T.case('a save the directory refuses leaves the file as it was', function()
    config_module()
    local dir = tempdir()
    local file = write(dir .. '/hub.toml', idle_network_toml)
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    assert(os.execute(string.format('chmod 555 %q', dir)))
    T.cleanup(function() os.execute(string.format('chmod 755 %q', dir)) end)
    -- root writes anyway, so there is nothing to see
    local probe = io.open(dir .. '/probe', 'w')
    if probe then
        probe:close()
        return
    end
    T.raises('left as it was', T.require 'hub.runtime.config'.save, function(raw)
        raw.networks[1].quit_message = 'bye'
    end)
    T.eq(require 'pl.file'.read(file), idle_network_toml, 'unchanged')
end)

T.case('a save over a read-only file is refused and leaves it alone', function()
    config_module()
    local dir = tempdir()
    local file = write(dir .. '/hub.toml', idle_network_toml)
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    assert(os.execute(string.format('chmod 444 %q', file)))
    -- root writes anyway, so there is nothing to see
    local probe = io.open(file, 'a')
    if probe then
        probe:close()
        return
    end
    T.raises('left as it was', T.require 'hub.runtime.config'.save, function(raw)
        raw.networks[1].quit_message = 'bye'
    end)
    T.eq(require 'pl.file'.read(file), idle_network_toml, 'unchanged')
end)

T.case('a save that would not load leaves the file alone', function()
    config_module()
    local dir = tempdir()
    local text = idle_network_toml .. '[[networks.hide]]\nnick = "x"\n'
    local file = write(dir .. '/hub.toml', text)
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    local config = T.require 'hub.runtime.config'
    T.raises('networks.test.identity.nick', config.save, function(raw)
        raw.networks[1].identity.nick = 'two words'
    end)
    -- what only a module checks counts too
    T.raises('networks.test.hide.1', config.save, function(raw)
        raw.networks[1].hide[1].nick = 'a!b'
    end)
    T.eq(require 'pl.file'.read(file), text, 'unchanged')
end)

T.case('a configuration not read from a file can\'t be saved', function()
    T.boot()
    T.raises('not read from a file', T.require 'hub.runtime.config'.save, function() end)
end)

-- Boot on a configuration file in a fresh directory, with what config_edit
-- stages; returns the module and the file
local function edit_on(text)
    config_module()
    local file = write(tempdir() .. '/hub.toml', text)
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    return T.require 'hub.runtime.config_edit', file
end

T.case('Tab offers no + into a list a file that does not load gives names', function()
    local _, file = edit_on(idle_network_toml)
    write(file, idle_network_toml .. '[mention.patterns]\na = 1\n')
    T.eq(T.complete_args('set ', 'mention.patterns.'), {}, 'nothing, and no fault')
end)

T.case('staged changes are checked against the schema as they are made', function()
    local edit = edit_on(idle_network_toml)
    edit.set('networks.test.quit_message', 'bye')
    edit.set('ui.theme', 'classic')
    T.raises('no setting networks.test.nope', edit.set, 'networks.test.nope', 1)
    T.raises('no entry other in networks', edit.set, 'networks.other.quit_message', 'x')
    T.raises('ui.theme must be one of', edit.set, 'ui.theme', 'loud')
    T.raises('Type mismatch', edit.set, 'networks.test.autoconnect', 'yes')
    T.raises('can take new entries of socks4, socks5, http, tls', edit.append, 'networks.test.layers', '')
    T.eq(#edit.changes(), 2, 'only what fits is staged')
    local preview = assert(edit.view().preview)
    T.eq({preview.ui.theme, preview.networks[1].quit_message}, {'classic', 'bye'}, 'the file with them applied')
    T.eq(mytoml.parse_toml(require 'pl.file'.read(HUB.state.config.file)).ui, nil, 'the file itself unchanged')
end)

T.case('changes that undo each other leave nothing staged', function()
    local edit = edit_on(idle_network_toml)
    edit.set('ui.theme', 'classic')
    edit.set('networks.test.quit_message', 'bye')
    T.eq(edit.differences(), {'networks.test.quit_message', 'ui.theme'}, 'two settings differ')
    edit.set('ui.theme', 'modern')
    edit.unset('ui.theme')
    T.eq(edit.differences(), {'networks.test.quit_message'}, 'one is back as it was')
    T.eq(#edit.changes(), 4, 'its steps still staged, with the other')
    edit.unset('networks.test.quit_message')
    T.eq({#edit.changes(), edit.differences()}, {0, {}}, 'all undone: nothing staged')

    -- a new section or list entry is a change while still empty
    edit.set('mention', {})
    edit.append('networks.test.buffers', '')
    T.eq(edit.differences(), {'mention', 'networks.test.buffers.1'}, 'both staged')
end)

T.case('a list entry moves, and moving it back leaves nothing staged', function()
    local edit = edit_on(idle_network_toml .. [==[

# reach the proxy first
[[networks.layers]]
type = 'tls'

[[networks.layers]]
type = 'socks5'
host = 'proxy'
port = 1080
]==])
    edit.move('networks.test.layers', 2, 1)
    local layers = edit.view().preview.networks[1].layers
    T.eq({layers[1].type, layers[2].type}, {'socks5', 'tls'}, 'moved up')
    T.raises('no entry 3 in', edit.move, 'networks.test.layers', 3, 1)
    T.raises('is not a list', edit.move, 'networks.test.identity', 1, 2)
    edit.move('networks.test.layers', 1, 2)
    T.eq(#edit.changes(), 0, 'back where it was')
    edit.move('networks.test.layers', 2, 1)
    edit.save()
    local saved = require 'pl.file'.read(HUB.state.config.file)
    T.ok(saved:find("type = 'socks5'.-# reach the proxy first\n%[%[networks.layers%]%]\ntype = 'tls'"), 'its comment went with it: ' .. saved)
end)

T.case("removing a value from a list moves the later ones' comments up with them", function()
    local edit = edit_on(idle_network_toml .. "\n[mention]\npatterns = [\n  'a',\n  # about b\n  'b',\n]\n")
    edit.unset('mention.patterns.1')
    edit.set('mention.patterns.+', 'c')
    edit.save()
    local saved = require 'pl.file'.read(HUB.state.config.file)
    T.ok(saved:find("# about b\n%s*'b',"), 'b keeps its comment: ' .. saved)
    T.eq(mytoml.parse_toml(saved).mention.patterns, {'b', 'c'}, 'the values')
end)

T.case('a list in one of its forms moves, and an entry of no kind says so', function()
    local text = idle_network_toml .. "\n[[networks.hide]]\nnick = ['n1', 'n2']\n"
    local edit, file = edit_on(text)
    edit.move('networks.test.hide.1.nick', 2, 1)
    T.eq(edit.view().preview.networks[1].hide[1].nick, {'n2', 'n1'}, 'a hide rule list moved')
    edit.discard()
    -- edited outside hub into what wouldn't load
    write(file, text .. "\n[[networks.layers]]\ntype = 'TLS'\n")
    T.raises('networks.test.layers.1 fits none of its kinds', edit.set, 'networks.test.layers.1.type', 'tls')
    edit.set('networks.test.layers.1', {type = 'tls'})
    T.eq(edit.view().preview.networks[1].layers[1].type, 'tls', 'set whole')
end)

T.case('a staged list entry gets the fields only one value fits', function()
    local edit = edit_on(idle_network_toml)
    edit.append('networks.test.layers', 'tls')
    edit.append('networks.test.oper.credentials', 'challenge')
    edit.set('networks.test.oper.credentials.1.username', 'op')
    local net = edit.view().preview.networks[1]
    T.eq(net.layers, {{type = 'tls'}}, 'a layer of its type')
    T.eq(net.oper.credentials, {{mechanism = 'challenge', username = 'op'}}, 'a credential of its mechanism')
    edit.unset('networks.test.layers.1')
    T.eq(edit.view().preview.networks[1].layers, nil, 'an entry removed by number, and the list it made')
end)

T.case('saving replays the changes on the file they were staged on', function()
    local edit, file = edit_on('# mine\n' .. idle_network_toml)
    edit.set('networks.test.quit_message', 'bye')
    local generation = HUB.current.id
    edit.save()
    T.eq(#edit.changes(), 0, 'nothing left staged')
    local text = require 'pl.file'.read(file)
    T.eq(mytoml.parse_toml(text).networks[1].quit_message, 'bye', 'saved')
    T.ok(text:find('# mine', 1, true), 'its comment kept')
    T.wait_until(function() return HUB.current.id ~= generation end, 'reloaded')
    T.raises('nothing to save', edit.save)
end)

T.case('/set, /unset and /config stage, discard and save changes to the file', function()
    local edit, file = edit_on(idle_network_toml)
    local function said()
        local lines = T.log_lines 'config'
        return lines[#lines]
    end
    T.command 'set networks.test.quit_message bye'
    T.eq(said(), 'set networks.test.quit_message; 1 change staged, /config shows them', 'staged')
    T.command 'unset networks.test.autoconnect'
    T.eq(said(), 'unset networks.test.autoconnect; 2 changes staged, /config shows them', 'and another')
    T.command 'config discard'
    T.eq({#edit.changes(), said()}, {0, 'staged changes discarded'}, 'discarded')

    T.command 'set networks.test.quit_message bye'
    local generation = HUB.current.id
    T.command 'config save'
    T.eq(said(), 'saved into ' .. file .. '; reloading', 'saved')
    T.eq(mytoml.parse_toml(require 'pl.file'.read(file)).networks[1].quit_message, 'bye', 'into the file')
    T.wait_until(function() return HUB.current.id ~= generation end, 'reloaded')

    T.command 'config nonsense'
    T.command 'set nonsense'
    T.command 'set networks.test.quit_message=bye'
    local errors = T.log_lines 'error'
    T.ok(errors[#errors - 2]:find('config takes save or discard, not nonsense', 1, true), errors[#errors - 2])
    T.ok(errors[#errors - 1]:find('usage: /set KEY.PATH value', 1, true), errors[#errors - 1])
    T.ok(errors[#errors]:find('usage: /set KEY.PATH value', 1, true), errors[#errors])

    -- what /set and /unset refuse, here or in reading the path and value,
    -- is a failure: one line, not counted as an error
    T.command 'set nosuch.key 1'
    T.command 'set ui.profile [1'
    T.command 'unset networks.nosuch'
    T.command 'set networks..x 1'
    T.command 'set a:1:..b 1'
    errors = T.log_lines 'error'
    T.eq({table.unpack(errors, #errors - 4)}, {
        '/set: no setting nosuch.key',
        '/set: ui.profile must be one of all, chat, dashboard, not [1',
        '/unset: no entry nosuch in networks: networks.nosuch',
        '/set: empty key in networks..x',
        '/set: empty key in a:1:..b',
    }, 'refused')
    T.eq(T.require 'hub.runtime.log'.errors().total, 0, 'failures, not errors')

    -- the file changed under the staged changes: a failure, the file's
    T.command 'set networks.test.quit_message later'
    write(file, require 'pl.file'.read(file) .. '\n# edited elsewhere\n')
    T.command 'config save'
    errors = T.log_lines 'error'
    T.eq(errors[#errors], '/config: ' .. file .. ' changed since the changes were staged on it: /config discard drops them',
        'refused')
    T.eq(T.require 'hub.runtime.log'.errors().total, 0, 'a failure, not an error')
    T.command 'config discard'

    -- a staged change that no longer applies is a fault in the code, not
    -- the user's: an error, even with a message raised at level 0
    T.command 'set networks.test.quit_message again'
    local current = T.require 'hub.runtime.config_edit' -- the reload's
    local replay = current.replay
    ---@diagnostic disable-next-line: duplicate-set-field
    current.replay = function() error('cannot apply', 0) end
    HUB.boot.strict = false
    T.command 'config save'
    HUB.boot.strict = true
    current.replay = replay
    T.eq(T.require 'hub.runtime.log'.errors().total, 1, 'counted as an error')
    T.command 'config discard'
end)

T.case('Tab completes /set and /unset paths from the schema and the file, and /set values', function()
    local edit = edit_on(idle_network_toml .. [==[
registration = {password = 'hunter2'}
[[networks.hide]]
nick = 'bot'
[[networks]]
id = 'other'
socket = {type = 'tcp', host = 'other.example', port = 6667}
identity = {nick = 'me'}
[plugins.custom.mine]
level = 3
0x10 = 1
]==])
    local function tab(command, seed) return T.complete_args(command .. ' ', seed) end
    local function value(path, seed) return T.complete_args('set ' .. path .. ' ', seed) end
    T.eq(tab('set', 'u'), {'ui.profile ', 'ui.separators ', 'ui.theme '}, 'into the one table that fits')
    T.eq(tab('set', 'networks.'), {'networks.test.', 'networks.other.', 'networks.+.'},
        'networks by id, in order, and one to add')
    T.eq(tab('set', 'networks.test.re'),
        {'networks.test.reclaim_nick ', 'networks.test.reconnect.', 'networks.test.registration.'},
        'settings and tables of them')
    T.eq(tab('set', 'networks.test.mention.p'), {'networks.test.mention.patterns '}, 'a list of words is set whole')
    T.eq(tab('unset', 'networks.test.hide.'), {'networks.test.hide.1'}, 'a list of tables by entry')
    T.eq(tab('set', 'networks.test.hide.'), {'networks.test.hide.1.', 'networks.test.hide.+.'},
        'a list of tables by entry, and one to add')
    T.eq(tab('set', 'networks.test.hide.$.n'), {'networks.test.hide.$.nick '}, 'the last')
    T.eq(tab('set', 'networks.test.layers.')[1], 'networks.test.layers.+.alpn ', 'into a new entry, the only one')
    T.eq(tab('set', 'networks.test.layers.+.p'), {'networks.test.layers.+.password ', 'networks.test.layers.+.pin ',
        'networks.test.layers.+.port '}, 'the keys of each of its forms')
    T.eq(value('networks.test.layers.+.type', ''), {'socks4', 'socks5', 'http', 'tls'}, 'and the types it takes')
    T.eq(tab('set', 'networks.test.identity.nick.'), {}, 'no + where there is no list')
    T.eq(tab('set', 'networks.+.so'), {'networks.+.socket '}, 'a key of a new entry is the last')
    T.eq(tab('set', 'networks.+.socket.'), {}, 'nothing deeper, which /set refuses')
    T.eq(tab('unset', 'networks.test.hide.+.'), {}, 'nor + in /unset')
    T.eq(tab('set', 'plugins.custom.'), {'plugins.custom.mine.0x10 ', 'plugins.custom.mine.level '},
        'any keys, as the file has them, digits that a path reads as a name too')
    T.eq(tab('set', 'networks.test.nope.'), {}, 'nothing under what is not there')
    T.eq(tab('set', 'networks.nope.'), {}, 'nor under a network')
    T.eq(tab('set', 'networks.3.'), {}, 'or an entry')
    T.eq(tab('set', 'networks.test.hide.2.'), {}, 'that is not there')
    T.eq(tab('set', 'networks..'), {}, 'nor under an empty key')

    T.eq(value('ui.theme', ''), {'modern', 'classic'}, 'the default, then the words it takes')
    T.eq(value('networks.test.autoconnect', ''), {'false', 'true'}, 'the value set now first')
    T.eq(value('networks.test.ircd', 'SOL'), {'solanum'}, 'that match, in any case')
    T.eq(value('networks.test.quit_message', ''), {'quitting'}, 'a default')
    T.eq(value('networks.test.registration.password', ''), {'hunter2'}, 'a secret, asked for')
    T.eq(value('plugins.custom.mine.level', ''), {'3'}, 'and what a plugin keeps')
    T.eq(value('networks.test.socket', ''), {'{host = "test.example", port = 6667, type = "tcp"}'}, 'a table inline')
    T.eq(value('networks.test.hide.1.nick', ''), {'bot'}, 'by its number')
    T.eq(value('networks.test.registration', ''), {'{password = "hunter2"}'}, 'and one holding a secret')
    T.eq(value('plugins.custom', ''), {'{mine = {0x10 = 1, level = 3}}'}, "or a plugin's settings")
    T.eq(value('networks.test.identity.nick', 'M'), {'me'}, 'after spaces between')
    T.eq(T.complete_args('set networks.test.identity.nick me ', ''), {}, 'nothing past the first word')
    T.eq(T.complete_args('set  ', 'u'), {'ui.profile ', 'ui.separators ', 'ui.theme '}, 'the path after spaces')

    edit.set('ui.theme', 'classic')
    T.eq(value('ui.theme', ''), {'classic', 'modern'}, 'the value as staged')
    edit.set('networks.test.quit_message', 'true')
    T.eq(value('networks.test.quit_message', ''), {'"true"', 'quitting'}, 'text quoted to stay text')

    edit.set('mention.patterns', {'a b', 'c'})
    T.eq(value('mention.patterns', ''), {'["a b", "c"]'}, 'a list inline')
    edit.set('plugins.directory', 'two\nlines')
    T.eq(value('plugins.directory', ''), {'"two\\nlines"'}, 'and to stay one line')
    edit.append('networks.test.layers', 'tls')

    T.eq(tab('unset', 'networks.o'), {'networks.other'}, '/unset stops at a table')
    T.eq(tab('unset', 'networks.test.layers.1.t'), {}, 'but not the field that says what kind of entry it is')
    T.eq(tab('set', 'networks.test.layers.1.t'), {'networks.test.layers.1.type '}, 'which /set takes')
    T.eq(tab('unset', 'networks.test.identity.'), {'networks.test.identity.bot', 'networks.test.identity.nick',
        'networks.test.identity.realname', 'networks.test.identity.user'}, 'and goes into it after its dot')
end)

T.case('Tab offers nothing past a value that is not a table where one belongs', function()
    local _, file = edit_on(idle_network_toml)
    -- the file as it is read, which would not load
    write(file, idle_network_toml .. 'hide = 3\n[plugins]\ncustom = 3\n')
    T.eq(T.complete_args('set ', 'networks.test.hide.'), {}, 'not its entries')
    T.eq(T.complete_args('set ', 'networks.test.hi'), {'networks.test.hide '}, 'and it is set whole')
    T.eq(T.complete_args('set ', 'plugins.c'), {'plugins.custom '}, 'as a table of any keys is')
end)

T.case('changes are refused on a file that changed since they were staged', function()
    local edit, file = edit_on(idle_network_toml)
    edit.set('networks.test.quit_message', 'bye')
    -- an entry's number would mean another one now
    local changed = idle_network_toml .. 'reclaim_nick = false\n'
    write(file, changed)
    T.ok(edit.view().error:find('changed since the changes were staged', 1, true), edit.view().error)
    T.raises('changed since', edit.set, 'ui.theme', 'classic')
    T.raises('changed since', edit.save)
    T.eq(require 'pl.file'.read(file), changed, 'left alone')
    edit.discard()
    edit.set('ui.theme', 'classic')
    T.eq(#edit.changes(), 1, 'staging again once discarded')
end)

T.case('a save is refused when the file changes as it starts', function()
    local edit, file = edit_on(idle_network_toml)
    local config = T.require 'hub.runtime.config'
    edit.set('networks.1.quit_message', 'bye')
    -- changed after the save looks at its changes, before it reads the file
    local changed = idle_network_toml:gsub("id = 'test'", "id = 'other'")
    T.ok(changed ~= idle_network_toml, 'another network there')
    local save = config.save
    ---@diagnostic disable-next-line: duplicate-set-field
    config.save = function(...)
        write(file, changed)
        return save(...)
    end
    T.cleanup(function() config.save = save end)
    T.raises('changed since the changes were staged', edit.save)
    T.eq(require 'pl.file'.read(file), changed, 'left alone')
    T.eq(#edit.changes(), 1, 'the changes kept')
end)

T.case('a file taken away since it was loaded is not made again by a save', function()
    local edit, file = edit_on(idle_network_toml)
    local config = T.require 'hub.runtime.config'
    edit.set('ui.theme', 'classic')
    os.remove(file)
    T.raises('Failed to read configuration file', edit.save)
    edit.discard()
    T.raises('Failed to read configuration file', edit.set, 'ui.theme', 'classic')
    T.raises('Failed to read configuration file', config.save, function(raw) raw.ui = {theme = 'classic'} end)
    T.ok(not require 'pl.path'.exists(file), 'still gone')
end)

T.case('adding to what the file no longer has as a list is refused', function()
    local edit, file = edit_on(idle_network_toml)
    for _, text in ipairs {"networks = 'x'\n", "networks = {id = 'x'}\n"} do
        write(file, text)
        T.raises('networks is not a list', edit.append, 'networks', '')
        T.eq(#edit.changes(), 0, 'nothing staged')
    end
end)

T.case('the only entry of a [[list]] can be removed', function()
    local edit, file = edit_on(idle_network_toml .. "[[networks.sasl.credentials]]\nmechanism = 'EXTERNAL'\n")
    edit.unset 'networks.test.sasl.credentials.1'
    T.ok(edit.diff(), 'the diff shows it')
    edit.save()
    T.eq(mytoml.parse_toml(require 'pl.file'.read(file)).networks[1].sasl, {credentials = {}}, 'saved')
end)

T.case('changes are refused on another file than they were staged on', function()
    local edit = edit_on(idle_network_toml)
    edit.set('networks.test.quit_message', 'forA')
    local other = write(tempdir() .. '/b.toml', idle_network_toml .. "quit_message = 'B own'\n")
    T.ok(T.reload {config_file = other}, 'switched files')
    T.raises('the staged changes are for', edit.save)
    T.eq(mytoml.parse_toml(require 'pl.file'.read(other)).networks[1].quit_message, 'B own', 'B left alone')
end)

T.case('staging refuses what can only go wrong', function()
    local edit = edit_on(idle_network_toml .. [==[
[[networks.oper.credentials]]
mechanism = 'password'
username = 'op'
password = 'hunter2'
]==])
    T.raises('says what kind of entry it is in', edit.unset, 'networks.test.oper.credentials.1.mechanism')
    -- to be given again, in another form, before saving
    edit.unset('networks.test.oper.credentials.1.password')
    edit.add_form('networks.test.oper.credentials.1.password', 'file')
    T.eq(edit.view().preview.networks[1].oper.credentials[1].password, {}, 'a form to fill in')
    T.raises('networks.test.oper.credentials.1.password is file, which has no command: remove it first to make it command',
        edit.set, 'networks.test.oper.credentials.1.password.command', 'pass')
    edit.set('networks.test.oper.credentials.1.password.file', '/run/pass')
    T.eq(edit.view().preview.networks[1].oper.credentials[1].password, {file = '/run/pass'}, 'filled in')
    T.raises('is set: remove it first', edit.add_form, 'networks.test.oper.credentials.1.password', 'command')
    edit.unset('networks.test.oper.credentials.1.password')
    T.raises('has no form text to add', edit.add_form, 'networks.test.oper.credentials.1.password', 'text')
    T.raises('has only one form', edit.add_form, 'networks.test.quit_message', 'text')
    edit.discard()
    -- a socket in another form, to fill in
    edit.unset('networks.test.socket')
    edit.add_form('networks.test.socket', 'unix')
    T.eq(edit.view().preview.networks[1].socket, {type = 'unix'}, 'a socket to fill in, its type set')
    T.raises('networks.test.socket is unix, which has no host: remove it first to make it tcp or sctp',
        edit.set, 'networks.test.socket.host', 'h')
    edit.set('networks.test.socket.path', '/tmp/irc.sock')
    T.eq(edit.view().preview.networks[1].socket, {type = 'unix', path = '/tmp/irc.sock'}, 'filled in')
    edit.discard()
    -- a table added empty, its required settings to be filled in
    edit.unset('networks.test.identity')
    edit.add_table('networks.test.identity')
    T.eq(edit.view().preview.networks[1].identity, {}, 'a table to fill in')
    edit.set('networks.test.identity.nick', 'me')
    T.raises('is set', edit.add_table, 'networks.test.identity')
    T.raises('is not a table of settings', edit.add_table, 'networks.test.quit_message')
    edit.discard()
    T.raises('no entry 3 in', edit.set, 'networks.test.buffers.3.name', '#x')
    T.raises('no entry 1 in networks.test.oper.automatic.1.foo', edit.set, 'networks.test.oper.automatic.1.foo', 'x')
    T.raises('no entry 2 in', edit.unset, 'networks.test.oper.credentials.2')
    T.raises('a path', edit.set, 'networks.test.registration.password', {file = ''})
    T.raises('no entry 1 in', edit.set, 'networks.test.buffers.1', {name = '#x'})
    T.eq(edit.set('networks.test.buffers.+', {name = '#x'}), 'networks.test.buffers.1', 'named by its number')
    T.eq(#edit.changes(), 1, '+ is a new entry')
    T.eq(edit.changes()[1].op, 'append', 'added at the end when replayed')
    T.raises('+ adds an entry by setting it, or one key of it', edit.set, 'networks.+.socket.type', 'tcp')
    T.raises('+ adds an entry by setting it, or one key of it', edit.set, 'networks.test.hide.+.+', 'x')
    T.raises('plugins.custom.mine.+.foo: set the new entry whole, as plugins.custom.mine.+', edit.set,
        'plugins.custom.mine.+.foo', 1)
    T.eq(#edit.changes(), 1, 'nothing more staged')
    T.raises('+ names an entry to add, as /set does', edit.unset, 'networks.test.buffers.+')
    T.eq(edit.unset('networks.test.buffers.$'), 'networks.test.buffers.1', '$ is the last')
    T.eq(edit.changes(), {}, 'and unsetting it leaves nothing to save')
    T.raises('no entry in networks.test.buffers for $ to name', edit.set, 'networks.test.buffers.$.name', '#x')
end)

T.case('/set fills in a setting of several forms a setting at a time, the key saying the form', function()
    local edit = edit_on(idle_network_toml)
    local function preview() return edit.view().preview.networks[1] end
    edit.unset('networks.test.socket')
    T.raises('networks.test.socket is not given, and host is in several of its forms, tcp, sctp: '
        .. 'give its type first', edit.set, 'networks.test.socket.host', 'h')
    edit.set('networks.test.socket.type', 'sctp')
    T.eq(preview().socket, {type = 'sctp'}, 'its type says which form it is')
    edit.set('networks.test.socket.host', 'h')
    edit.set('networks.test.socket.port', 6697)
    T.eq(preview().socket, {type = 'sctp', host = 'h', port = 6697}, 'and then its host and port')
    T.raises('networks.test.socket is sctp, which has no path: remove it first to make it unix',
        edit.set, 'networks.test.socket.path', '/run/irc')
    edit.unset('networks.test.socket')
    edit.set('networks.test.socket.path', '/run/irc')
    T.eq(preview().socket, {type = 'unix', path = '/run/irc'}, 'a key only one form has makes it that form')
    edit.unset('networks.test.socket')
    T.raises('networks.test.socket is not given, and no one of its forms, tcp, sctp, unix, has nope',
        edit.set, 'networks.test.socket.nope', 1)
    T.raises('networks.test.socket is not given: its type is one of tcp, sctp, unix',
        edit.set, 'networks.test.socket.type', 'udp')
    T.eq(T.complete_args('set networks.test.socket.type ', ''), {'tcp', 'sctp', 'unix'},
        'Tab offers the types a socket not given can take')
    T.eq(T.complete_args('set ', 'networks.test.soc'),
        {'networks.test.socket.host ', 'networks.test.socket.local_address ', 'networks.test.socket.path ', 'networks.test.socket.port ',
         'networks.test.socket.type '},
        'Tab goes into it, offering the keys of each form')
    T.eq(T.complete_args('set ', 'networks.test.registration.p'), {'networks.test.registration.password '},
        'but a secret, which can be text, is set whole')
    edit.set('networks.test.socket', {path = '/run/irc'})
    T.eq(preview().socket, {path = '/run/irc'}, 'or whole')
    edit.unset('networks.test.socket')
    edit.set('networks.test.socket', {host = 'h'})
    T.eq(preview().socket, {host = 'h'}, 'whole, but for what is required, which the save checks')
    T.raises('Missing field', edit.save)
    edit.discard()

    edit.set('networks.test.registration.password.command', 'pass')
    edit.set('networks.test.registration.password.arguments', {'show', 'irc'})
    T.eq(preview().registration.password, {command = 'pass', arguments = {'show', 'irc'}}, 'a secret by command')
    edit.discard()
    edit.set('networks.test.registration.password.file', '/run/pass')
    T.eq(preview().registration.password, {file = '/run/pass'}, 'or by file')
end)

T.case('a setting of several forms keeps its form when what shows it is removed', function()
    local edit = edit_on((idle_network_toml:gsub('socket = %b{}', "socket = {type = 'unix', path = '/a'}"))
        .. "registration.password = {file = 'x'}\n")
    local nav = T.require 'hub.runtime.config_nav'
    -- what says the form stays with it: a socket's type. given and other
    -- are what the form and the other one hold once key or other is set.
    for _, case in ipairs {
        {path = 'networks.test.socket', key = 'path', label = 'unix', other = 'host', other_type = 'tcp',
         given = {type = 'unix', path = 'again'}, other_given = {type = 'tcp', host = 'x'}},
        {path = 'networks.test.registration.password', key = 'file', label = 'file', other = 'command',
         given = {file = 'again'}, other_given = {command = 'x'}},
    } do
        local path, key, other = case.path, case.key, case.other
        edit.unset(path .. '.' .. key)
        T.eq(nav.choose(edit.target(edit.view().preview, path)).label, case.label, path)
        T.raises('remove it first', edit.set, path .. '.' .. other, 'x')
        edit.set(path .. '.' .. key, 'again')
        T.eq(select(2, edit.target(edit.view().preview, path)), case.given, 'given again')
        -- removed whole, it can be another, its type first where other
        -- is in several forms
        edit.unset(path)
        if case.other_type then edit.set(path .. '.type', case.other_type) end
        edit.set(path .. '.' .. other, 'x')
        T.eq(select(2, edit.target(edit.view().preview, path)), case.other_given, 'another form')
    end
    edit.discard()
    edit.unset('networks.$.registration.password.file')
    T.eq(edit.changes()[1].form, 'file', 'its entry by $ too')
end)

T.case('the way down the schema: what is under each kind of setting', function()
    config_module()
    local nav = T.require 'hub.runtime.config_nav'
    local text = {type = 'string'}
    local a = {type = 'table', label = 'a', fields = {x = text, both = text}}
    local b = {type = 'table', label = 'b', fields = {y = text, both = text}}
    local forms = {oneOf = {a, b}}
    local entry = {type = 'table', fields = {id = text}}
    local named = {type = 'table', elements = entry, name_by = 'id'}

    local function under(s, value, key, expected, what)
        local found, v, unfit = nav.descend(s, value, key)
        T.ok(found == expected[1], what .. ': its schema')
        T.eq({v, unfit}, {expected[2], expected[3]}, what)
    end
    under(a, {x = false}, 'x', {text, false}, 'a field, false kept')
    under(a, nil, 'x', {text}, 'a field of a table not given')
    under(a, {}, 'z', {}, 'no such field')
    under(named, {{id = 'n'}}, 'n', {entry, {id = 'n'}}, 'an entry by name')
    under(named, {{id = 'n'}}, 1, {entry, {id = 'n'}}, 'and by number')
    under(named, {{id = 'n'}, {id = 'n'}}, 'n', {entry}, 'none by a name two have')
    under({type = 'table', elements = text}, {'v'}, 'v', {}, 'entries without names')
    under({type = 'table', assocs = text}, {k = 'v'}, 'k', {text, 'v'}, 'any key')
    under({type = 'table'}, {k = 1}, 'k', {nav.ANY, 1}, 'an unregulated table')
    under(nav.ANY, 3, 'k', {nav.ANY}, 'past a value in one')
    under(text, 'v', 'k', {}, 'under text')
    under(forms, {y = '1'}, 'y', {text, '1'}, 'the form the value takes')
    under(forms, nil, 'y', {}, 'no form yet')
    under(forms, {z = 1}, 'y', {nil, nil, true}, 'a value that fits no form')

    local value = {}
    T.ok(nav.choose(forms, value) == a, 'the first it could be')
    nav.set_form(value, 'b')
    T.ok(nav.choose(forms, value) == b, 'the form it was given')
    T.ok(#nav.forms_with(forms, 'y') == 1 and nav.forms_with(forms, 'y')[1] == b, 'the one form with a key')
    T.eq(#nav.forms_with(forms, 'both'), 2, 'more than one')
    T.eq(#nav.forms_with(forms, 'nope'), 0, 'none')

    local function only(pattern) return nav.only_value {type = 'string', pattern = pattern} end
    T.eq(only '^tls$', 'tls', 'one word')
    for _, pattern in ipairs {'^t.s$', '^a-$', '^%w$', '^a', '.'} do
        T.eq(only(pattern), nil, pattern .. ' fits more')
    end
end)

T.case('/set adds an entry with +, of the kind the field it sets says, and $ is the last', function()
    local edit = edit_on(idle_network_toml)
    local function preview() return edit.view().preview.networks[1] end
    T.eq(edit.set('networks.test.layers.+.type', 'socks5'), 'networks.test.layers.1.type', 'named by its number')
    T.eq(preview().layers, {{type = 'socks5'}}, 'a socks5 layer, by its type')
    T.eq(#edit.changes(), 1, 'one change, the entry')
    T.eq(edit.set('networks.test.layers.$.host', 'proxy'), 'networks.test.layers.1.host', '$ by its number')
    T.eq(edit.changes()[2].path, 'networks.test.layers.1.host', 'staged by its number too')
    edit.set('networks.test.layers.$.port', 1080)
    T.eq(preview().layers, {{type = 'socks5', host = 'proxy', port = 1080}}, 'filled in')
    T.raises('a new entry in networks.test.layers, and host is in several of its forms, '
        .. 'socks4, socks5, http: give its type first',
        edit.set, 'networks.test.layers.+.host', 'h')
    T.raises('a new entry in networks.test.layers: its type is one of socks4, socks5, http, tls',
        edit.set, 'networks.test.layers.+.type', 'nope')
    T.raises('a new entry in networks.test.layers, and no one of its forms, socks4, socks5, http, tls, '
        .. 'has nope', edit.set, 'networks.test.layers.+.nope', 1)
    T.raises('networks.test.layers.1.type says what kind of entry it is',
        edit.set, 'networks.test.layers.1.type', 'tls')
    T.raises('no entry 2 in', edit.set, 'networks.test.layers.2.type', 'tls')
    edit.set('networks.test.layers.+.type', 'tls')
    T.eq(preview().layers[2], {type = 'tls'}, 'another')

    edit.set('networks.test.oper.credentials.+.mechanism', 'challenge')
    T.eq(preview().oper.credentials, {{mechanism = 'challenge'}}, 'an oper credential by its mechanism')
    edit.set('networks.test.oper.credentials.$.key.file', 'k.pem')
    T.eq(preview().oper.credentials[1].key, {file = 'k.pem'}, 'its key, by the key that says the form')
    edit.discard()

    edit.set('networks.test.buffers.+.name', '#snowcone')
    T.eq(preview().buffers, {{name = '#snowcone'}}, 'a list of one kind, by any field')
    local n = #edit.changes()
    T.raises('Type mismatch', edit.set, 'networks.test.buffers.+.join', 'yes')
    T.eq(#edit.changes(), n, 'nothing staged when the value is refused')
    T.raises('no setting networks.test.buffers.+.nope', edit.set, 'networks.test.buffers.+.nope', 1)
    T.eq(edit.set('mention.patterns.+', 'x'), 'mention.patterns.1', 'a value added to a list')
    T.eq(edit.view().preview.mention.patterns, {'x'}, 'there')
    edit.discard()

    edit.set('networks.test.oper.credentials.+.mechanism', 'challenge')
    T.eq(edit.set('networks.test.oper.credentials.$.key.file', 'k.pem'), 'networks.test.oper.credentials.1.key.file',
        '$ before a setting not given')
    T.eq(edit.set('networks.$.buffers.+.name', '#x'), 'networks.1.buffers.1.name', '$ before +')
    edit.set('networks.test.layers.+.type', 'socks5')
    T.eq(T.complete_args('unset ', 'networks.test.layers.$.t'), {}, 'Tab after $ knows the entry, as /unset does')
    T.eq(T.complete_args('set ', 'networks.test.oper.credentials.$.k'), {'networks.test.oper.credentials.$.key.file '},
        'and what it holds')
end)

T.case('an empty list added to a list with + is saved as a list', function()
    local edit = edit_on(idle_network_toml)
    edit.set('plugins.custom.mine.+', {})
    edit.save()
    local saved = require 'pl.file'.read(HUB.state.config.file)
    T.ok(saved:find 'mine = %[%s*%[%]', 'as [], not {}: ' .. saved)
end)

T.case('an entry is named by its field only when that reads back, and no other has it', function()
    local config = config_module()
    local list = {{id = 'one'}, {id = 'libera'}, {id = '1'}, {id = 'a.b'}, {id = '0x1'}, {id = 'two'}, {id = 'two'},
        {id = '#a=b'}, {id = 'a b'}, {id = ''}}
    local keys = {}
    local schema = T.require 'hub.lib.schema'
    for i = 1, #list do keys[i] = schema.entry_key(list, 'id', i) end
    T.eq(keys, {'one', 'libera', 3, 4, '0x1', 6, 7, 8, 9, 10}, 'by id when it reads back and is the only one')
    T.raises('= or a space in a key in a.#a=b', config.path_keys, 'a.#a=b', 'a.#a=b')
    T.raises('= or a space in a key in a.x y', config.path_keys, 'a.x y', 'a.x y')
    T.eq(schema.entry_key(list, nil, 2), 2, 'by number in a list that names none')
end)

T.case('a buffer is named by its name, as a network is by its id', function()
    local config = config_module()
    local raw = assert(mytoml.parse_toml(idle_network_toml .. [==[
[[networks.buffers]]
name = '#snowcone'
[[networks.buffers]]
name = 'nick.with.dots'
]==]))
    config.apply_override(raw, 'networks.test.buffers.#snowcone.join=true')
    T.eq(raw.networks[1].buffers[1].join, true, 'an override by name')
    T.raises('no entry #other in networks.test.buffers', config.apply_override, raw,
        'networks.test.buffers.#other.join=true')
    T.raises('no entry #SNOWCONE in', config.apply_override, raw, 'networks.test.buffers.#SNOWCONE.join=true')
    table.insert(raw.networks[1].buffers, {name = '#snowcone'})
    T.raises('more than one entry is #snowcone in networks.test.buffers', config.apply_override, raw,
        'networks.test.buffers.#snowcone.join=true')

    local edit = edit_on(idle_network_toml .. [==[
[[networks.buffers]]
name = '#snowcone'
[[networks.buffers]]
name = 'nick.with.dots'
]==])
    edit.set('networks.test.buffers.#snowcone.label', 's')
    edit.set('networks.test.buffers.2.hidden', true)
    T.eq(edit.differences(), {'networks.test.buffers.#snowcone.label', 'networks.test.buffers.2.hidden'},
        'differences name it the same way, by number when its name has a dot')
    T.eq(T.complete_args('set ', 'networks.test.buffers.'),
        {'networks.test.buffers.#snowcone.', 'networks.test.buffers.2.', 'networks.test.buffers.+.'},
        'and so does Tab')
    edit.unset('networks.test.buffers.#snowcone')
    T.eq(#edit.view().preview.networks[1].buffers, 1, 'removed by name')
end)

T.case('only the save of the staged changes writes the file while they are staged', function()
    local edit, file = edit_on(idle_network_toml)
    local config = T.require 'hub.runtime.config'
    edit.set('ui.theme', 'classic')
    T.raises('changes to the configuration file are staged: /config save or /config discard them first',
        config.save, function(raw) raw.ui = {theme = 'modern'} end)
    T.eq(require 'pl.file'.read(file), idle_network_toml, 'the file left alone')
    T.eq(edit.view().error, nil, 'and the changes still fit it')
    edit.discard()
    local generation = HUB.current.id
    config.save(function(raw) raw.ui = {theme = 'modern'} end)
    T.eq(mytoml.parse_toml(require 'pl.file'.read(file)).ui.theme, 'modern', 'once there are none')
    T.wait_until(function() return HUB.current.id ~= generation end, 'reloaded')
end)

T.case('the command-line overrides that cover a setting are found as a load applies them', function()
    local edit = edit_on(idle_network_toml)
    local saved = HUB.boot.args
    T.cleanup(function() HUB.boot.args = saved end)
    HUB.boot.args = {'ui.theme=modern', 'networks.test.id=renamed', 'networks.renamed.quit_message=bye'}
    T.eq(edit.overrides 'ui.theme', {over = {'ui.theme=modern'}, under = {}}, 'one that sets it')
    T.eq(edit.overrides 'ui', {over = {}, under = {'ui.theme=modern'}}, 'one inside it')
    T.eq(edit.overrides 'ui.profile', {over = {}, under = {}}, 'none')
    T.eq(edit.overrides 'networks.test.quit_message', {over = {'networks.renamed.quit_message=bye'}, under = {}},
        'named as it is once the overrides before it apply')
    T.eq(edit.overrides 'networks.test.id', {over = {'networks.test.id=renamed'}, under = {}}, 'and the one before')
    T.eq(edit.overrides 'networks.nope', {over = {}, under = {}}, 'nothing for what is not there')

    local function said()
        local lines = T.log_lines 'config'
        return lines[#lines]
    end
    T.command 'set ui.theme classic'
    T.eq(said(), 'the command-line override ui.theme=modern loads in place of ui.theme while snowcone runs with it',
        '/set says so')
    T.command 'unset ui'
    T.eq(said(), 'the command-line override ui.theme=modern loads in place of part of ui while snowcone runs with it',
        'and /unset, of part of it')
    T.command 'set ui.profile chat'
    T.eq(said(), 'set ui.profile; 1 change staged, /config shows them', 'and nothing when none covers it')
    T.command 'unset networks.$'
    T.eq(said(), 'the command-line override networks.test.id=renamed, networks.renamed.quit_message=bye loads in '
        .. 'place of part of networks.1 while snowcone runs with it', 'an entry taken out, as it was')
end)

T.case('a save the command-line overrides would not load on names them', function()
    local edit = edit_on(idle_network_toml)
    local saved = HUB.boot.args
    T.cleanup(function() HUB.boot.args = saved end)
    HUB.boot.args = {'networks.test.quit_message=bye'}
    edit.set('networks.test.id', 'other')
    T.eq(edit.overrides 'networks.other.quit_message', {over = {}, under = {}}, 'one that no longer applies')
    T.raises('command-line override: no entry test in networks: networks.test.quit_message=bye', edit.save)
    T.eq(#edit.changes(), 1, 'still staged')
end)

T.case('the changes are compared with the file entry by entry, wherever each moved', function()
    local edit = edit_on(idle_network_toml .. [==[
[[networks.hide]]
nick = 'a'
[[networks.hide]]
nick = 'b'
[[networks]]
id = 'other'
socket = {type = 'tcp', host = 'other.example', port = 6667}
identity = {nick = 'me'}
autoconnect = false
]==])
    edit.unset('networks.test')
    local differences = edit.differences()
    T.ok(#differences > 0, 'a difference')
    for _, path in ipairs(differences) do
        T.ok(path:find('^networks%.test%.'), 'only the network taken out: ' .. path)
    end
    local v = edit.view()
    T.eq({edit.pair_entries(v.base.networks, v.preview.networks)}, {{2}, {1}},
        'the one left is the file\'s second, and the first is gone')
    edit.discard()

    edit.move('networks.test.hide', 1, 2)
    T.eq(edit.differences(), {'networks.test.hide'}, 'a move changes the order, and nothing in the entries')
    edit.move('networks.test.hide', 2, 1)
    T.eq(#edit.changes(), 0, 'and moving back changes nothing')

    edit.set('networks.test.hide', {{nick = 'a'}, {nick = 'b'}})
    T.eq(#edit.changes(), 0, 'a list set whole as it is changes nothing')
    edit.set('networks.test.hide.2', {nick = 'c'})
    T.eq(edit.differences(), {'networks.test.hide.2.nick'}, 'an entry set whole, against the one at its place')
    edit.discard()

    edit.unset('networks.test.hide.1')
    edit.append('networks.test.hide', '')
    T.eq(edit.differences(), {'networks.test.hide.1.nick', 'networks.test.hide.2'},
        'one taken out and one added, not the one after it changed')
end)

T.case("the diff hides a secret's text, saying whether it changed", function()
    local edit = edit_on(idle_network_toml .. "registration.password = 'hunter2'\nquit_message = 'bye'\n")
    edit.set('networks.test.quit_message', 'later')
    local text = {}
    for _, line in ipairs(assert(edit.diff())) do text[#text + 1] = (line[1] .. ' ' .. (line[2] or '')) end
    ---@diagnostic disable-next-line: cast-local-type, param-type-mismatch the lines, then their text
    text = table.concat(text, '\n')
    T.ok(text:find("password = '(hidden)'", 1, true) and not text:find('hunter2', 1, true), 'the same: ' .. text)
    edit.set('networks.test.registration.password', 'swordfish')
    text = {}
    for _, line in ipairs(assert(edit.diff())) do text[#text + 1] = (line[1] .. ' ' .. (line[2] or '')) end
    ---@diagnostic disable-next-line: cast-local-type, param-type-mismatch the lines, then their text
    text = table.concat(text, '\n')
    T.ok(text:find("- registration.password = '(hidden)'", 1, true)
        and text:find("+ registration.password = '(hidden, changed)'", 1, true),
        'changed: ' .. text)
    T.ok(not text:find('hunter2', 1, true) and not text:find('swordfish', 1, true), 'neither shown: ' .. text)
end)

T.case('a table a change made goes when what it holds is taken out, however the path names its entry', function()
    local edit, file = edit_on(idle_network_toml)
    edit.set('networks.test.sasl.automatic', {})
    edit.unset('networks.1.sasl.automatic')
    T.eq(#edit.changes(), 0, 'by number after by name: nothing left')
    edit.set('networks.1.sasl.automatic', {})
    edit.unset('networks.test.sasl.automatic')
    T.eq(#edit.changes(), 0, 'by name after by number')
    T.eq(require 'pl.file'.read(file), idle_network_toml, 'the file untouched')
end)

T.case('a save that would not load keeps its changes and says why', function()
    local edit, file = edit_on(idle_network_toml)
    edit.append('networks.test.layers', 'socks5')
    T.raises('Missing field', edit.save)
    T.ok(edit.error():find('Missing field', 1, true), edit.error())
    T.eq(#edit.changes(), 1, 'still staged')
    T.eq(require 'pl.file'.read(file), idle_network_toml, 'file unchanged')
    edit.discard()
    T.eq({#edit.changes(), edit.error()}, {0, nil}, 'discarded, and the error with them')
end)

-- The error for TOML that must not parse
local function toml_error(text, what)
    local value, err = mytoml.parse_toml(text)
    T.eq(value, nil, what)
    return assert(err, what)
end

T.case('a secret given in another form keeps the comment above it', function()
    local edit, file = edit_on(idle_network_toml .. "[networks.registration]\n# mine\npassword = 'x'\n")
    edit.unset('networks.test.registration.password')
    edit.add_form('networks.test.registration.password', 'command')
    edit.set('networks.test.registration.password.command', 'pass')
    edit.save()
    T.ok(require 'pl.file'.read(file):find('# mine\n[networks.registration.password]\ncommand = "pass"\n', 1, true),
        require 'pl.file'.read(file))
    T.wait_until(function() return HUB.state.config.networks[1].registration.password.command end, 'reloaded')
    edit = T.require 'hub.runtime.config_edit'
    edit.unset('networks.test.registration.password')
    edit.set('networks.test.registration.password', 'y')
    edit.save()
    T.ok(require 'pl.file'.read(file):find('# mine\npassword = "y"\n', 1, true), require 'pl.file'.read(file))
end)

T.case('the diff shows the lines changed, with two around each', function()
    local lines = {idle_network_toml}
    for i = 1, 40 do lines[#lines + 1] = string.format("[[networks.watches]]\npattern = 'p%d'\n", i) end
    local edit = edit_on(table.concat(lines))
    edit.set('networks.test.watches.20.pattern', 'changed')
    edit.set('networks.test.watches.40.pattern', 'last')
    T.eq(edit.diff(), {
        {' ', ''}, {' ', '[[networks.watches]]'}, {'-', "pattern = 'p20'"}, {'+', "pattern = 'changed'"},
        {' ', ''}, {' ', '[[networks.watches]]'}, {'…'},
        {' ', ''}, {' ', '[[networks.watches]]'}, {'-', "pattern = 'p40'"}, {'+', "pattern = 'last'"},
    }, 'each change, the lines alike at both ends cut')
end)

T.case('the diff of a large file with changes far apart is quick', function()
    local lines = {idle_network_toml}
    for i = 1, 3000 do lines[#lines + 1] = string.format("[[networks.watches]]\npattern = 'p%d'\n", i) end
    local edit = edit_on(table.concat(lines))
    edit.set('networks.test.watches.1.pattern', 'first')
    edit.set('networks.test.watches.3000.pattern', 'last')
    local started = os.clock()
    local diff = edit.diff()
    ---@cast diff -nil the edit has a preview
    T.ok(os.clock() - started < 0.5, string.format('took %.2f s', os.clock() - started))
    local marked = {}
    for _, entry in ipairs(diff) do
        if entry[1] == '-' or entry[1] == '+' then table.insert(marked, entry[1] .. entry[2]) end
    end
    T.eq(marked, {"-pattern = 'p1'", "+pattern = 'first'", "-pattern = 'p3000'", "+pattern = 'last'"},
        'only the two changes')

    -- past 500 lines changed the changed part is shown whole
    edit = edit_on(table.concat(lines))
    edit.unset 'networks.test.watches'
    started = os.clock()
    diff = edit.diff()
    ---@cast diff -nil
    T.ok(os.clock() - started < 0.5, string.format('past the limit took %.2f s', os.clock() - started))
    local removed = 0
    for _, entry in ipairs(diff) do
        T.ok(entry[1] ~= '+', 'nothing added')
        if entry[1] == '-' then removed = removed + 1 end
    end
    T.eq(removed, 9000, 'every line of the watches removed')
end)

T.case('TOML errors give positions, not the text of the file', function()
    local err = toml_error('a = 1\npassword = "hunter2\n', 'rejected')
    T.ok(err:find('line 2, column', 1, true), err)
    T.ok(not err:find('hunter2', 1, true), err)
    T.ok(not err:find('parse_toml', 1, true), err)
    T.ok(not err:find('toml::', 1, true), err)

    -- a type TOML has and Lua doesn't
    err = toml_error('a = 1\nb = 1979-05-27\n', 'date rejected')
    T.ok(err:find('line 2, column 5: local_date', 1, true), err)

    -- many mistakes make a bounded message
    err = toml_error(string.rep('x\n', 100), 'all rejected')
    T.ok(err:find('and %d+ more$'), err)
    T.eq(select(2, err:gsub('\n', '')), 5, 'five errors and the count')

    -- each error is one line, though this one's note holds a line break
    err = toml_error('[a] b = 1\n', 'text after a table rejected')
    T.ok(not err:find '%c', err)

    -- one mistake reported at two levels of nesting reads once
    err = toml_error('a = [\n[1 [ # c\n]]\n]\n', 'nesting rejected')
    local first, second = err:match '^([^\n]*)\n([^\n]*)'
    T.ok(first and first ~= second, err)
end)

T.case('TOML binary integers use the whole range', function()
    local function v(text) return (mytoml.parse_toml('v = ' .. text) or {}).v end
    T.eq(v('0b' .. string.rep('1', 63)), math.maxinteger, 'the largest')
    T.eq(v('0b' .. string.rep('0', 100) .. '101'), 5, 'leading zeros do not count')
    T.eq(v('0b0000_0000'), 0, 'zero')
    T.eq(v('0b1' .. string.rep('0', 63)), nil, 'one past the largest')
    T.eq(v('0b' .. string.rep('1', 64)), nil, 'too many digits')
end)

T.case('TOML floats out of range', function()
    local function v(text) return (mytoml.parse_toml('v = ' .. text) or {}).v end
    T.eq(v('1e-310'), 1e-310, 'subnormal')
    T.eq(v('5e-324'), 5e-324, 'the smallest subnormal')
    T.eq(v('-1e-310'), -1e-310, 'negative subnormal')
    T.eq(v('1e-999'), 0.0, 'too small rounds to zero')
    T.eq(v('1.7976931348623157e308'), 1.7976931348623157e308, 'the largest')
    T.eq(v('-1.7976931348623157e308'), -1.7976931348623157e308, 'the lowest')
    T.eq(v('1e999'), nil, 'too large')
    T.eq(v('-1e999'), nil, 'too large and negative')
    T.eq(v('1.8e308'), nil, 'just too large')

    local err = toml_error('v = 1e999', 'too large')
    T.ok(err:find('too large', 1, true), err)
end)

T.case('a name is refused in a list of any values, which TOML could not hold', function()
    local edit = edit_on(idle_network_toml)
    edit.set('plugins.custom.mine.+', 1)
    T.raises('plugins.custom.mine is a list, whose entries go by number, not foo', edit.set,
        'plugins.custom.mine.foo', 2)
    T.eq(#edit.changes(), 1, 'nothing more staged')
end)

T.run()
