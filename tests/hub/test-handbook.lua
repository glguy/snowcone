-- The handbook's examples, run as they are in its pages
-- (docs/modules/ROOT/pages/internals/handbook.adoc, The examples). An error
-- in one names the page and its line there.
--
-- Run with:  snowcone tests/hub/test-handbook.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local V = dofile(here .. '/viewlib.lua')(T, here)
local handbook = dofile(here .. '/../handbook.lua')
local path = require 'pl.path'
local dir = require 'pl.dir'
local file = require 'pl.file'

local function where(example) return example.page .. ':' .. example.line end

-- Those to run
local function runnable(examples)
    local result = {}
    for _, example in ipairs(examples) do
        if not example.skip then table.insert(result, example) end
    end
    return result
end

-- The names of functions a program defines at its top level
local function functions_of(code)
    local names = {}
    for name in ('\n' .. code):gmatch '\nlocal function ([%w_]+)' do table.insert(names, name) end
    return names
end

-- Fail when a function the code defines is named nowhere else in it or in
-- extra, as nothing would run its body
local function check_called(example, code, extra)
    for _, name in ipairs(functions_of(code)) do
        local uses = select(2, (code .. '\n' .. extra):gsub('%f[%w_]' .. name .. '%f[^%w_]', ''))
        if uses < 2 then
            error(string.format('%s: nothing calls %s: add a call in test-handbook.lua', where(example), name), 0)
        end
    end
end

------------------------------------------------------------------------
-- Libraries: each page is one program

-- A program's globals: misspelled ones raise an error, and its own don't
-- outlive it
local optional = {mystringprep = true, mygeoip = true, myhunspell = true}
local function environment(extra)
    return setmetatable(extra or {}, {__index = function(_, name)
        local value = _G[name]
        if value == nil and not optional[name] then error('no global ' .. name, 2) end
        return value
    end})
end

-- By page: needs, the optional library it can't run without; edit, for
-- what is different on every machine; after, code that ends the program
-- and sees its locals, to call what the page only defines and to check
-- what the page says; env, a function that returns more globals for it.
local libraries = {
    ['index.adoc'] = {
        env = function()
            local input = os.tmpname()
            T.cleanup(function() os.remove(input) end)
            assert(file.write(input, 'abc'))
            return {
                arg = {[0] = 'dir/sha256.lua', input},
                package = {path = 'old'},
                print = function(digest, name)
                    T.eq(digest, 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
                    T.eq(name, input)
                end,
            }
        end,
        after = [[
            assert(package.path == 'dir/?.lua;old')
        ]],
    },
    ['snowcone.adoc'] = {
        env = function()
            local printed = {}
            -- no network: the connection's and listener's functions are
            -- called at the end
            local sent, given = {}, {}
            local fake = {
                connect = function(_, _, fn)
                    given.connection = fn
                    return {
                        send = function(_, line) table.insert(sent, line) end,
                        close = function() fn('END', nil) end,
                    }
                end,
                start_httpd = function(_, _, fn)
                    given.request = fn
                    return {close = function() end}
                end,
            }
            return {
                snowcone = setmetatable(fake, {__index = snowcone}),
                T = T, sent = sent, given = given, printed = printed,
                print = function(...) table.insert(printed, table.concat({...}, ' ')) end,
            }
        end,
        after = [[
            local function has(pattern)
                for _, line in ipairs(printed) do
                    if line:find(pattern) then return true end
                end
            end
            timer:cancel()
            assert(has '^0 s$')
            T.wait_until(function() return has '^b\na\n$' end, 'the child process')
            T.wait_until(function() return has '^localhost .' end, 'the lookup')

            local event = given.connection
            event('CON')
            event('MSG', snowcone.parse_irc 'PING :x', true)
            T.eq(sent, {'NICK checker\r\nUSER checker 0 * :a check\r\n', 'PONG :x\r\n'})
            event('MSG', snowcone.parse_irc ':irc.example.net 001 checker :Welcome', true)
            assert(has '^welcomed by irc.example.net$' and has '^ended: closed here$')

            assert(given.request('GET', '/', '', {}) == 200)
            given.request(nil, 'bind', 'in use')
            assert(has '^http error: bind: in use$')
        ]],
    },
    ['mybase64.adoc'] = {},
    ['mytoml.adoc'] = {
        env = function()
            local printed = {}
            return {
                TOML = handbook.read 'libraries/mytoml.adoc'.toml,
                printed = printed,
                print = function(...) table.insert(printed, table.concat({...}, ' ')) end,
            }
        end,
        after = [[
            assert(printed[1] == '#snowcone 2' and printed[2] == '#help 0')
            assert(text == TOML[1].code .. '\n', text)
            local name = os.tmpname()
            local file <close> = assert(io.open(name, 'w'))
            file:write 'a = 1'
            file:flush()
            local result = assert(read_toml(name))
            file:write 'b'
            file:flush()
            local bad, why = read_toml(name)
            os.remove(name)
            assert(result.a == 1 and bad == nil and why:find(name, 1, true))
            assert(read_toml(name) == nil)
        ]],
    },
    ['myopenssl.adoc'] = {
        after = [[
            local body = 'the body'
            local good = 'sha256=' .. hex(sha256:hmac(body, 'secret'))
            assert(signed(body, {['x-hub-signature-256'] = good}, 'secret'))
            assert(not signed(body, {['x-hub-signature-256'] = good}, 'another'))
            assert(not signed(body, {}, 'secret'))
            assert(cert:verify(key))
        ]],
    },
    ['mystringprep.adoc'] = {
        needs = 'mystringprep',
        after = [[
            assert(prepare 'e\u{301}' == '\u{e9}')
        ]],
    },
    ['mygeoip.adoc'] = {
        after = [[
            local name = provider '192.0.2.1'
            assert(name == nil or type(name) == 'string')
        ]],
    },
    ['myhunspell.adoc'] = {
        needs = 'myhunspell',
        -- the dictionary the handbook's screenshots are drawn with
        edit = {"'/usr/share/hunspell/en_US'", string.format('%q', here .. '/../../docs/gen/spell/en')},
    },
    ['ncurses.adoc'] = {elsewhere = 'tests/terminal/handbook.lua'},
}

local function run_library(name, more)
    local spec = libraries[name]
    local examples = runnable(handbook.read('libraries/' .. name).lua)
    if spec.edit then
        local edits = 0
        for _, example in ipairs(examples) do
            local at, to = example.code:find(spec.edit[1], 1, true)
            if at then
                example.code = example.code:sub(1, at - 1) .. spec.edit[2] .. example.code:sub(to + 1)
                edits = edits + 1
            end
        end
        T.eq(edits, 1, 'places with ' .. spec.edit[1])
    end
    local after = spec.after or ''
    check_called(examples[1], handbook.source(examples), after)
    local env = spec.env and spec.env() or {}
    for k, v in pairs(more or {}) do env[k] = v end
    handbook.load(examples, environment(env), after)()
end

for name, spec in pairs(libraries) do
    if spec.needs and not _G[spec.needs] then
        print(string.format('# skipping %s: snowcone was built without %s', name, spec.needs))
    elseif not spec.elsewhere then
        T.case('libraries/' .. name, function() run_library(name) end)
    end
end

T.case('libraries/mygeoip.adoc, with a database', function()
    -- few machines have libGeoIP and a database of providers
    local asked = {}
    local db = {get_name_by_addr = function(_, addr)
        table.insert(asked, addr)
        return 'Example Networks'
    end}
    run_library('mygeoip.adoc', {mygeoip = {
        GEOIP_ISP_EDITION = 4,
        open_db = function(edition)
            T.eq(edition, 4, 'the edition')
            return db
        end,
    }})
    T.eq(asked, {'192.0.2.1'})
end)

T.case('the page on snowcone has everything in it, and nothing else', function()
    local text = assert(file.read(path.join(handbook.pages, 'libraries/snowcone.adoc')))
    local rows = {}
    for name in ('\n' .. text):gmatch '\n|%+snowcone%.([%w_]+)%(' do table.insert(rows, name) end
    table.sort(rows)

    local functions = {}
    for name, value in pairs(snowcone) do
        if type(value) == 'function' then
            table.insert(functions, name)
        else
            T.ok(text:find('`snowcone.' .. name .. '`', 1, true), 'snowcone.' .. name .. ' is described')
        end
    end
    table.sort(functions)
    T.eq(rows, functions, 'the functions in its tables, by name')
end)

------------------------------------------------------------------------
-- Plugins: each example is loaded as one

-- Names a page's examples share, for those that aren't whole plugins
local shared = "local net, channel, text, name, ms = 'test', '#snowcone', 'some text', 'example', 1000 "
    .. "local function fn() end "
    .. "local function join_channels() api.send(net, 'JOIN', channel) end "
    .. "local function show_events() return 'none' end "
    .. "local function drop() end "
    .. "local projects = {snowcone = {events = {'push'}}} "
    .. "local seen = {alice = {at = 0, where = '#snowcone', net = 'test'}} "
    .. "local down = 1 "

-- How to call the functions some examples only define, in a view
local calls = {
    orange = "ncurses.colorset(orange(), nil, win)",
    styled = "styled(win, 'text', ncurses.COLOR_RED, ncurses.WA_BOLD)",
    link = "link(ctx, win, 'text', function() end)",
}

-- What commands are given, by the placeholders of their usage
local arguments = {nick = 'alice', repo = 'snowcone', server = 'irc.example', action = 'list'}

-- The page whose first example is the seen plugin, which others use
local first_page = 'plugins/writing-plugins.adoc'

local plugin_pages = {
    [first_page] = {},
    ['plugins/settings-and-data.adoc'] = {},
    ['plugins/commands.adoc'] = {},
    ['plugins/networks-and-messages.adoc'] = {},
    ['plugins/views.adoc'] = {},
    ['plugins/tasks-and-connections.adoc'] = {},
    ['plugins/errors-and-testing.adoc'] = {},
    ['plugins/drawing.adoc'] = {},
    ['plugins/events.adoc'] = {
        net = 'libera',
        traffic = {':a.example NOTICE * :*** Notice -- Received KILL message for v!u@h.example. From killer Path: x!killer (go away)'},
        check = function(log) T.eq(log, {'v was killed by killer: go away'}) end,
    },
}

local traffic = {
    ':alice!a@h.example PRIVMSG me :hello there',
    ':alice!a@h.example PRIVMSG me :limit snowcone 3',
    ':alice!a@h.example PRIVMSG me :limit',
}

-- An example as the source of a plugin
local function plugin_source(example)
    local code = example.code
    if load(code) and code:find '^[^\n]*\n?return function%(api%)' then
        return handbook.source {example}
    end
    if load('return {' .. code .. '}') then
        -- fields of a view; a render of its own comes later, and wins
        return handbook.source({example}, 'return function(api) ' .. shared
            .. "api.view('example', {render = function() end,", '}) end')
    end
    local used = {}
    for _, name in ipairs(functions_of(code)) do table.insert(used, calls[name]) end
    local after = table.concat(used, '\n')
    check_called(example, code, after)
    return handbook.source({example}, 'return function(api, ...) ' .. shared,
        "\napi.view('calls', {render = function(ctx, win) " .. after .. ' end}) end')
end

-- The settings an example asks for that have no default
local function settings_for(example)
    if example.code:find('-- ~/.config/snowcone/plugins/seen.lua', 1, true) then
        -- the page's configuration for its first plugin
        for _, toml in ipairs(handbook.read(example.page).toml) do
            local seen = assert(mytoml.parse_toml(toml.code)).plugins.custom.seen
            if seen then return seen end
        end
        error('no [plugins.custom.seen] on the page', 0)
    end
    local settings = {}
    if example.code:find 'network *= {' then settings.network = 'test' end
    if example.code:find 'password *= {' then settings.password = 'a password' end
    return settings
end

local function run_plugin(example, page)
    local where_kept = os.tmpname()
    os.remove(where_kept)
    assert(path.mkdir(where_kept))
    T.cleanup(function() dir.rmtree(where_kept) end)

    -- no listener: the handler is called below
    local handler
    local real = snowcone.start_httpd
    snowcone.start_httpd = function(_, _, fn)
        handler = fn
        return {close = function() end}
    end
    T.cleanup(function() snowcone.start_httpd = real end)

    local function check(what)
        T.eq(T.log_lines 'error', {}, what .. ': errors')
    end
    local function draw() HUB.current.routes['ui.draw']() end

    -- registered first, so an example can send as it loads
    local net = T.network(page.net or 'test', {features = T.features(T.feature_names)})
    local plugins = {directory = where_kept, modules = {}}
    local fake = T.boot_networks({net}, {ui = true})
    local server = fake.last()
    T.register(server)
    local commands, views = {}, {}
    for name in pairs(HUB.current.commands) do commands[name] = true end
    for name in pairs(HUB.current.views) do views[name] = true end

    assert(file.write(path.join(where_kept, 'example.lua'), plugin_source(example)))
    plugins.modules = {'example'}
    plugins.custom = {example = settings_for(example)}
    if example.code:find "show_view 'seen'" then
        -- the view of the first plugin
        assert(file.write(path.join(where_kept, 'seen.lua'),
            handbook.source {handbook.read(first_page).lua[1]}))
        table.insert(plugins.modules, 'seen')
    end
    local before = #fake.conns
    T.ok(T.reload {config = {networks = {net}, plugins = plugins, ui = {theme = 'classic'}}})
    check 'loading it'
    local loaded = T.require 'hub.features.plugins'.loaded
    T.eq(#loaded, #plugins.modules, 'plugins loaded')
    for _, plugin in ipairs(loaded) do T.eq(plugin.error, nil, plugin.name) end

    for i = before + 1, #fake.conns do
        local conn = fake.conns[i]
        conn:con()
        conn:recv 'PING :x'
        conn:finish 'reset'
        check 'its connection'
    end
    if handler then
        local status = handler('GET', '/', '', {})
        T.ok(math.type(status) == 'integer', 'a status from its HTTP handler')
        handler(nil, 'accept', 'refused')
        check 'its HTTP handler'
    end
    for _, line in ipairs(page.traffic or traffic) do server:recv(line) end
    T.sleep(5) -- its tasks start
    check 'messages'

    for name, view in pairs(HUB.current.views) do
        if not views[name] then
            T.require 'hub.ui.control'.set_view(name)
            draw()
            for _, binding in ipairs(view.keys or {}) do
                local keys = type(binding.key) == 'table' and binding.key or {binding.key}
                for _, key in ipairs(keys) do V.key(key) end
            end
            draw()
            check('the view ' .. name)
        end
    end
    for name, command in pairs(HUB.current.commands) do
        if not commands[name] and not HUB.current.views[name] then
            local words = {name}
            for word in (command.usage or ''):gmatch '[%w_]+' do
                if not arguments[word] then
                    error(string.format("/%s takes '%s': add one to arguments in test-handbook.lua", name, word), 0)
                end
                table.insert(words, arguments[word])
            end
            if command.complete then T.complete_args(name .. ' ', '') end
            T.command(table.concat(words, ' '))
            T.sleep(5)
            draw()
            check('/' .. name)
            T.command('help ' .. name)
            draw()
            check('/help ' .. name)
        end
    end
    if page.check then page.check(T.log_lines 'example') end

    server:recv ':srv PING x'
    server:finish 'reset'
    check 'disconnecting'
end

-- The handbook's test of its first plugin adds its cases to these
local function add_seen_test(example, plugin)
    local copy = os.tmpname()
    assert(file.write(copy, plugin.code))
    local harness = setmetatable({
        run = function() end,
        case = function(name, fn) T.case(where(example) .. ', ' .. name, fn) end,
    }, {__index = T})
    local paths = setmetatable({expanduser = function(name)
        T.eq(name, '~/.config/snowcone/plugins/seen.lua')
        T.ok(plugin.code:find('-- ~/.config/snowcone/plugins/seen.lua', 1, true), 'the first plugin is seen.lua')
        return copy
    end}, {__index = path})
    handbook.load({example}, environment {
        arg = {[0] = here .. '/test-seen.lua'},
        dofile = function(name)
            T.eq(name, here .. '/lib.lua')
            return harness
        end,
        require = function(name) return name == 'pl.path' and paths or require(name) end,
    })()
    os.remove(copy) -- it has made a copy of its own
end

for name, page in pairs(plugin_pages) do
    local examples = handbook.read(name).lua
    for _, example in ipairs(runnable(examples)) do
        if example.code:find('T.run()', 1, true) then
            add_seen_test(example, handbook.read(first_page).lua[1])
        else
            T.case(where(example), function() run_plugin(example, page) end)
        end
    end
end

T.case('the index of the api has everything in it, and nothing else', function()
    local directory = os.tmpname()
    os.remove(directory)
    assert(path.mkdir(directory))
    T.cleanup(function() dir.rmtree(directory) end)
    assert(file.write(path.join(directory, 'names.lua'), [[
        return function(api)
            api.state.names = {}
            for name in pairs(api) do table.insert(api.state.names, name) end
        end
    ]]))
    T.boot {config = {plugins = {directory = directory, modules = {'names'}}}}
    T.eq(T.log_lines 'error', {}, 'errors')
    local names = HUB.state.features.plugins.names.names
    table.sort(names)

    local listed = {}
    for line in io.lines(path.join(handbook.pages, first_page)) do
        local name, page, anchor = line:match '^|`%+api%.([%w_]+).-xref:([^#]+)#([^%[]+)%['
        if name then
            table.insert(listed, name)
            -- in the section it leads to
            local found, inside = false, false
            for text in io.lines(path.join(handbook.pages, page)) do
                local heading = text:match '^==+ (.*)$'
                if heading then
                    inside = heading:lower():gsub('[^%w]+', '-') == anchor
                elseif inside and text:find('api%.' .. name .. '%f[^%w_]') then
                    found = true
                end
            end
            T.ok(found, 'api.' .. name .. ' is described in ' .. page .. '#' .. anchor)
        end
    end
    T.eq(listed, names, 'the api, by name')
end)

------------------------------------------------------------------------
-- Views of snowcone's own, each in place of one it has

local view_page = 'internals/adding-a-view.adoc'
for _, example in ipairs(runnable(handbook.read(view_page).lua)) do
    T.case(where(example), function()
        local replaced = 'hub.ui.views.netcount'
        for _, connected in ipairs {true, false} do
            local networks = connected and {T.network('test', {features = T.features(T.feature_names)})} or {}
            local fake = T.boot_networks(networks, {ui = true,
                overrides = {[replaced] = handbook.source {example}}})
            if connected then
                local server = fake.last()
                T.register(server)
                server:recv ':me!m@h JOIN #snowcone'
                server:recv ':srv 332 me #snowcone :the topic'
                server:recv ':srv 353 me = #snowcone :me alice'
                server:recv ':srv 366 me #snowcone :End'
                server:recv ':srv NOTICE me :a notice'
            end
            local id = example.code:match "\n    id = '([^']*)'"
            T.require 'hub.ui.control'.set_view(id)
            HUB.current.routes['ui.draw']()
            T.eq(T.log_lines 'error', {}, 'errors')
        end
    end)
end

------------------------------------------------------------------------
-- TOML: each example is loaded as a configuration, unless its page is here

local function parse(text)
    local value, why = mytoml.parse_toml(text)
    return value or error(why, 0)
end

-- Load a configuration as starting snowcone does, up to its last check
local function check_config(raw)
    local cfg = T.require 'hub.runtime.config'.load({}, raw)
    for _, entry in ipairs(HUB.current.modules) do
        local m = entry.module
        if type(m) == 'table' and m.check_config then m.check_config(cfg) end
    end
end

-- The network an example is part of, with what it leaves out
local function complete(net)
    net.id = net.id or 'example'
    net.socket = net.socket or {type = 'tcp', host = 'irc.example', port = 6697}
    net.identity = net.identity or {nick = 'me'}
    return net
end

local function check_example(code)
    local raw = parse(code)
    if raw.networks then
        -- [networks.sasl] follows a [[networks]] that isn't shown
        if #raw.networks == 0 then raw.networks = {raw.networks} end
        for _, net in ipairs(raw.networks) do complete(net) end
    end
    check_config(raw)
end

local toml_pages = {
    ['config/servers-file.adoc'] = function(code)
        T.require 'hub.lib.schema'.check(T.require 'hub.runtime.config_schema'.servers_file, parse(code), {})
    end,
    -- each line is a setting of a credential, and those of one example
    -- are other ways to write the same one
    ['config/secrets.adoc'] = function(code)
        for line in code:gmatch '[^\n]+' do
            local credential = parse(line)
            credential.mechanism = credential.key and 'challenge' or 'password'
            credential.username = 'me'
            check_config {networks = {complete {oper = {credentials = {credential}}}}}
        end
    end,
    -- not a configuration: its program checks it
    ['libraries/mytoml.adoc'] = parse,
}

------------------------------------------------------------------------
-- Every page

T.case('every Lua example is run, and every TOML one loads', function()
    T.boot()
    -- the example of a socket for SCTP is for Linux
    local sctp = snowcone.sctp
    snowcone.sctp = true
    T.cleanup(function() snowcone.sctp = sctp end)

    local problems = {}
    for _, found in ipairs(dir.getallfiles(handbook.pages, '*.adoc')) do
        local name = path.relpath(found, handbook.pages)
        local page = handbook.read(name)
        local known = plugin_pages[name] or name == view_page or libraries[name:match '^libraries/(.*)$']
        if not known then
            for _, example in ipairs(runnable(page.lua)) do
                table.insert(problems, where(example) .. ': no way to run it in test-handbook.lua')
            end
        end
        for _, example in ipairs(runnable(page.toml)) do
            local ok, why = pcall(toml_pages[name] or check_example, example.code)
            if not ok then table.insert(problems, where(example) .. ': ' .. why) end
        end
    end
    T.eq(problems, {}, 'problems')
end)

------------------------------------------------------------------------
-- Voice

local first_person = {we = true, us = true, our = true, ours = true, ourselves = true}

-- The first word that makes snowcone or its writers we, or nil. US is the
-- country.
local function find_we(text)
    for word in text:gmatch "%a[%a']*" do
        local stem = word:match "^%a+"
        if stem ~= 'US' and (first_person[stem:lower()] or word:lower() == "let's") then return word end
    end
end

T.case('we is found as a word only', function()
    for _, text in ipairs {'We joined', 'a line to us.', "if we're on it", "'ours'", "let's join"} do
        T.ok(find_we(text), text)
    end
    for _, text in ipairs {'the user went', 'a US server', 'your hours', 'it lets you'} do
        T.eq(find_we(text), nil, text)
    end
end)

T.case('the handbook, settings and command help never say we', function()
    T.boot {ui = true}
    local problems = {}
    local function check(at, text)
        local word = text and find_we(text)
        if word then table.insert(problems, at .. ': "' .. word .. '"') end
    end

    local root = path.dirname(handbook.pages)
    for _, part in ipairs {'pages', 'partials/config-notes', 'partials/command-notes'} do
        local files = dir.getallfiles(path.join(root, part), '*.adoc')
        T.ok(#files > 0, part)
        for _, found in ipairs(files) do
            for line, text in handbook.prose(found) do
                check(path.relpath(found, root) .. ':' .. line, text)
            end
        end
    end

    local commands = 0
    for name, command in pairs(HUB.current.commands) do
        commands = commands + 1
        check('/' .. name .. ' help', command.help)
        check('/' .. name .. ' usage', command.usage)
        local manual = command.manual or {}
        for _, paragraph in ipairs(manual.text or {}) do check('/' .. name .. ' manual', paragraph) end
        for _, section in ipairs(manual.sections or {}) do
            check('/' .. name .. ' manual', section.title)
            for _, row in ipairs(section) do check('/' .. name .. ' manual', row[2]) end
        end
        for _, row in ipairs(manual.examples or {}) do check('/' .. name .. ' examples', row[2]) end
    end
    T.ok(commands > 0, 'commands')

    local seen, docs = {}, 0
    local function walk(node, at)
        if type(node) ~= 'table' or seen[node] then return end
        seen[node] = true
        if type(node.doc) == 'string' then
            docs = docs + 1
            check(at .. ' doc', node.doc)
        end
        for key, value in pairs(node) do walk(value, at .. '.' .. tostring(key)) end
    end
    walk(T.require 'hub.runtime.config_schema', 'config_schema')
    T.ok(docs > 0, 'setting docs')

    table.sort(problems)
    T.eq(problems, {}, 'problems')
end)

T.run()
