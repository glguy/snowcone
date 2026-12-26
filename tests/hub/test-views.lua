-- Every view draws, with a fake ncurses, after real traffic: the notice
-- fixtures and some chat; and what views show as they follow it.
--
-- Run with:  snowcone tests/hub/test-views.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local V = dofile(here .. '/viewlib.lua')(T, here)
local FakeTransport, fake_ncurses, path, ncurses = V.FakeTransport, V.fake_ncurses, V.path, V.ncurses
local boot, key, type_text, detail_pad, rows_of = V.boot, V.key, V.type_text, V.detail_pad, V.rows_of
local has_row, status_bar = V.has_row, V.status_bar

T.case('the UI loads with every module', function()
    boot()
    T.ok(HUB.current.views.cliconn and HUB.current.views.buffer, 'views')
    T.ok(HUB.current.commands.list, 'chat /list, not the view command')
end)

T.case('every built-in key map is well formed', function()
    boot()
    local bindings = T.require 'hub.lib.bindings'
    local keymap = T.require 'hub.ui.keymap'
    local maps = {input = keymap.input, global = keymap.global}
    local typing = {input = true}
    for _, layer in ipairs(keymap.layers) do
        maps[layer.name] = layer.keys
        typing[layer.name] = true
    end
    for id, view in pairs(HUB.current.views) do
        if view.keys then maps['view ' .. id] = view.keys end
    end
    for name, kind in pairs(T.require 'hub.ui.details'.kinds) do
        if kind.keys then maps['detail ' .. name] = kind.keys end
    end
    for name, map in pairs(maps) do
        local ok, err = pcall(bindings.index, map)
        T.ok(ok, name .. ': ' .. tostring(err))
    end

    -- a view or detail pane leaves the global keys as they are everywhere;
    -- only typing takes some of them, to edit the line
    local global = bindings.index(keymap.global)
    for name, map in pairs(maps) do
        if not typing[name] and name ~= 'global' then
            for bound in pairs(bindings.index(map)) do
                T.ok(not global[bound], name .. ' rebinds the global ' .. bound)
            end
        end
    end
end)

T.case('C-s and /filter are refused in a view that takes no filter', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local input = HUB.state.ui.input
    local without = {}
    for id, view in pairs(HUB.current.views) do
        control.set_view(id)
        local before = #T.log_lines()
        key('C-s')
        if view.filter then
            T.eq({input.mode, input.filter_target}, {'filter', id}, id .. ' takes C-s')
            key('esc')
        else
            table.insert(without, id)
            T.eq(input.mode, nil, id .. ' refuses C-s')
            cmdline.execute 'filter x'
            T.eq(control.view_state(id).filter, nil, id .. ' refuses /filter')
            local lines = T.log_lines()
            T.eq(#lines, before + 2, id .. ' says so each time')
            T.ok(lines[#lines]:find('view has no filter', 1, true), lines[#lines])
        end
    end
    table.sort(without)
    T.eq(without, {'client', 'netcount', 'plugins', 'session', 'watches'}, 'the views without one')

    -- the refusal leaves a command being typed as it was
    control.set_view 'session'
    key('/')
    for _, letter in ipairs {'k', 'l', 'i', 'n', 'e'} do key(letter) end
    key('C-s')
    T.eq({input.mode, T.require 'hub.ui.editor'.content(control.editor())}, {'command', 'kline'}, 'still typed')
    key('esc')

    -- a pane that filters takes it over such a view
    control.open_detail('bindings', nil, {})
    key('C-s')
    T.eq(input.filter_target, 'detail', 'the pane')
end)

T.case('every view that takes the filter reads it', function()
    local c = boot()
    c:recv ':me!u@h JOIN #chan'
    c:recv ':alice!a@h PRIVMSG #chan :hello'
    T.require 'hub.ui.talk'.set_target('test', '#chan')
    local control = T.require 'hub.ui.control'
    local filter = control.filter
    local read
    ---@diagnostic disable-next-line: duplicate-set-field
    control.filter = function(id)
        read[id] = true
        return filter(id)
    end
    for id, view in pairs(HUB.current.views) do
        control.set_view(id)
        read = {}
        HUB.current.routes['ui.draw']()
        if view.filter then T.ok(read[id], id .. ' reads its filter') end
    end
    control.filter = filter
end)

T.case('every view draws after real traffic', function()
    local c = boot()
    for line in io.lines(here .. '/fixtures/snotes-live.log') do
        c:recv(line, false)
    end
    for line in io.lines(here .. '/fixtures/snotes-synthetic.log') do
        if line:sub(1, 1) ~= '#' then c:recv(line, false) end
    end
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me +alice bob'
    c:recv ':alice!a@h PRIVMSG #chan :hello \x02bold\x02 \x0304red'
    c:recv ':alice!a@h PRIVMSG #chan :\x01ACTION waves\x01'
    c:recv ':bob!b@h PRIVMSG me :private'
    c:recv ':srv 015 me :alpha.example[01A] ---- | Users:   100 (10%)'
    c:recv ':srv 017 me :End of /MAP'
    c:recv ':srv 322 me #a 12 :topic a'
    HUB.current.routes['app.tick']()

    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    talk.set_target('test', '#chan')
    local ids = {}
    for id in pairs(HUB.current.views) do table.insert(ids, id) end
    table.sort(ids)
    for _, id in ipairs(ids) do
        control.set_view(id)
        HUB.current.routes['ui.draw']()
        -- scrolled back, too
        control.view_state(id).scroll = 3
        HUB.current.routes['ui.draw']()
        control.view_state(id).scroll = 0
    end
    T.eq(T.log_lines 'error', {}, 'no drawing errors')
end)

T.case("the handbook's example views work as it gives them", function()
    local page = assert(io.open(T.root .. '/../docs/modules/ROOT/pages/internals/adding-a-view.adoc'))
    local text = page:read 'a'
    page:close()
    local views = {}
    for id, code in text:gmatch '\n%.hub/ui/views/(%w+)%.lua\n%[source,lua%]\n%-%-%-%-\n(.-)\n%-%-%-%-\n' do
        views[id] = code
    end
    local c = boot()
    for id, code in pairs(views) do
        local env = setmetatable({require = T.require}, {__index = _G})
        local view = assert(load(code, '@' .. id, 't', env))()
        T.eq(view.id, id, 'named as its file is')
        HUB.current.views[id] = view
    end
    T.ok(views.topics and views.notices, 'both read')
    local control = T.require 'hub.ui.control'
    -- the screen's rows as text
    local function screen()
        HUB.current.routes['ui.draw']()
        local rows = {}
        for y = 0, tty_height - 2 do
            local cells = {}
            for x = 0, tty_width - 1 do
                local cell = (fake_ncurses.screen[y] or {})[x]
                cells[x + 1] = cell and cell[1] or ' '
            end
            rows[y] = table.concat(cells):gsub('%s+$', '')
        end
        return rows
    end

    control.set_view 'topics'
    T.eq(screen()[1], 'No channels', 'nothing to list')
    c:recv ':me!u@h JOIN #b'
    c:recv ':srv 332 me #b :\x02bold\x02 topic'
    c:recv ':me!u@h JOIN #a'
    c:recv ':alice!a@h JOIN #a'
    local rows = screen()
    T.eq({rows[0], rows[1], rows[2]},
        {'channel▲users topic', '#a          2 -', '#b          1 bold topic'}, 'by name')
    HUB.current.routes['ui.entry']('on_mouse', 0, 9, false)
    T.eq(screen()[1], '#b          1 bold topic', 'by users, clicked')
    HUB.current.routes['ui.entry']('on_mouse', 1, 0, false)
    T.eq(control.detail().data.name, '#b', 'a channel opens its pane')
    control.close_detail()
    control.view_state 'topics'.filter = 'bold'
    T.eq(screen()[2], '', 'filtered')

    control.set_view 'notices'
    c:recv ':alice!a@h NOTICE me :a notice'
    c:recv ':alice!a@h NOTICE me :another'
    c:recv ':alice!a@h PRIVMSG me :not one'
    local shown = table.concat(screen(), '\n', 0)
    T.ok(shown:find('alice            a notice', 1, true), 'a notice')
    T.ok(not shown:find('not one', 1, true), 'nothing else')
    control.view_state 'notices'.filter = 'another'
    T.ok(not table.concat(screen(), '\n', 0):find('a notice', 1, true), 'filtered')

    -- and with no network at all
    HUB.state.ui.current_net = nil
    local nets = HUB.state.nets
    HUB.state.nets = {}
    for id in pairs(views) do
        control.set_view(id)
        screen()
    end
    HUB.state.nets = nets
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('every view draws with no networks configured', function()
    T.boot {ui = true, config = {networks = {}}}
    HUB.current.routes['app.tick']()
    local control = T.require 'hub.ui.control'
    local ids = {}
    for id in pairs(HUB.current.views) do table.insert(ids, id) end
    table.sort(ids)
    for _, id in ipairs(ids) do
        control.set_view(id)
        HUB.current.routes['ui.draw']()
        key('pagedown')
        key('esc')
        HUB.current.routes['ui.draw']()
    end
    T.eq(T.log_lines 'error', {}, 'no drawing errors')
end)

T.case('the first view is one the network has the features for', function()
    T.boot {ui = true, transport = FakeTransport.new(), config = {networks = {{
        id = 'chatty',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
        features = {snotice = false, oper = false, admin = false, topology = false},
    }}}}
    T.eq(HUB.state.ui.view, 'buffer', 'not a dashboard view')
    local control = T.require 'hub.ui.control'
    T.eq(control.rotation(), {'console', 'buffer', 'networks', 'status'}, 'no dashboard views to step through')
    key('f1')
    T.eq(HUB.state.ui.view, 'console', 'F1 is the first left')

    T.boot {ui = true, transport = FakeTransport.new(), config = {networks = {{
        id = 'plain',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
        features = {snotice = false, oper = false, admin = false, topology = false, chat = false},
    }}}}
    T.eq(HUB.state.ui.view, 'console', 'no features: the first general view')
end)

T.case('a view the network lacks the feature for gives way to its first view', function()
    local function config(chatty_features)
        return {networks = {
            {id = 'full', socket = {type = 'tcp', host = 'a.example', port = 6667}, identity = {nick = 'me'}},
            {id = 'chatty', socket = {type = 'tcp', host = 'b.example', port = 6667}, identity = {nick = 'me'},
             features = T.features(chatty_features)},
        }}
    end
    T.boot {ui = true, transport = FakeTransport.new(), config = config {'chat'}}
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    T.eq(HUB.state.ui.view, 'cliconn', 'the first network has notices')

    control.set_current_net 'chatty'
    T.eq(HUB.state.ui.view, 'buffer', 'switching networks leaves cliconn')

    cmdline.execute 'cliconn'
    T.eq(HUB.state.ui.view, 'buffer', 'not shown for a network without notices')
    T.eq(#T.log_lines 'error', 1, 'and says why')
    T.ok(not cmdline.available(HUB.current.commands.cliconn), 'nor offered')

    cmdline.execute 'cliconn@full'
    T.eq({control.current_net(), HUB.state.ui.view}, {'full', 'cliconn'}, 'shown with its network')

    control.set_view 'console'
    control.set_current_net 'chatty'
    T.eq(HUB.state.ui.view, 'console', 'a general view stays')

    control.set_view 'buffer'
    T.reload {config = config {}}
    T.eq(HUB.state.ui.view, 'console', 'a reload that drops the feature moves on')
end)

T.case('/addwatch filter takes the filter of the cliconn view', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local watches = T.require 'hub.features.snotice.stores'.get('test').watches
    local before = #watches

    cmdline.execute 'addwatch filter'
    T.eq(#watches, before, 'nothing without a filter')
    local errors = T.log_lines 'error'
    T.ok(errors[#errors]:find 'cliconn filter', 'and says why')

    control.set_filter('cliconn', 'badguy')
    cmdline.execute 'addwatch filter red'
    T.eq({watches[#watches].pattern, watches[#watches].color}, {'badguy', 'red'}, 'added')
end)

T.case('without the oper feature, masks stage nothing when clicked', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test', features = {oper = false, admin = false, topology = false},
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local c = fake.last()
    T.register(c)
    c:recv ':srv 221 me +o'
    c:recv ':a.example NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [g]'
    c:take()
    T.require 'hub.ui.control'.set_view 'cliconn'
    HUB.current.routes['ui.draw']()
    for y = 0, tty_height - 1 do
        HUB.current.routes['ui.entry']('on_mouse', y, 20, false)
    end
    T.eq(c:take(), {}, 'no TESTMASK')
    T.eq(HUB.state.features.oper, nil, 'no oper state')
end)

T.case('a terminal of one row still draws', function()
    boot()
    local height = tty_height
    local made = {}
    rawset(_G, 'tty_height', 1)
    local ok, err = pcall(function()
        HUB.current.routes['ui.entry']('on_resize')
        for _, win in ipairs(fake_ncurses.windows) do
            if win.kind == 'newpad' then table.insert(made, win.h) end
        end
        for _, view in ipairs {'status', 'console', 'cliconn', 'buffer'} do
            T.require 'hub.ui.control'.set_view(view)
            HUB.current.routes['ui.draw']()
        end
    end)
    rawset(_G, 'tty_height', height)
    HUB.current.routes['ui.entry']('on_resize')
    assert(ok, err)
    T.ok(made[#made] >= 1, 'no pad of zero rows')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('times from a server that are not times show as ?', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 332 me #chan :a topic'
    c:recv ':srv 333 me #chan op 99999999999999999999'
    c:recv ':srv 329 me #chan 1.5'
    c:recv ':srv 367 me #chan *!*@x op nonsense'
    c:recv ':srv 368 me #chan :End'
    T.command('chaninfo #chan', 'test', '#chan')
    HUB.current.routes['ui.draw']()
    c:recv ':srv 317 me bob 1e999 1.5 :seconds idle, signon time'
    local log = HUB.state.nets.test.console
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    control.open_detail('message', 'test', OrderedMap.get(log, OrderedMap.last(log)))
    HUB.current.routes['ui.draw']()
    T.eq(T.log_lines 'error', {}, 'drawn')
    local draw = T.require 'hub.ui.draw'
    T.eq({draw.date('%c', 1.5), draw.date('%c', 'x'), draw.duration(1/0), draw.duration(0/0)}, {'?', '?', '?', '?'}, '?')
    T.eq({draw.date('%Y', 0), draw.duration(90)}, {os.date('%Y', 0), '90s'}, 'sane ones as before')
end)

T.case('closing the shown buffer moves to a mention, back, activity, then the next', function()
    local c = boot()
    local chat = T.require 'hub.features.chat'
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    for _, chan in ipairs {'#a', '#b', '#c', '#d'} do
        c:recv(':me!u@h JOIN ' .. chan)
    end
    for _, chan in ipairs {'#a', '#b', '#c', '#d'} do
        chat.look(chat.buffer('test', chan))
    end
    local function shown() return talk.target 'test' end
    local function close() cmdline.execute 'close' end

    cmdline.execute 'talk #b'
    cmdline.execute 'talk #c'
    c:recv ':bob!b@h PRIVMSG #a :hello'
    T.require 'hub.features.chat'.open('test', 'carol')
    c:recv ':carol!c@h PRIVMSG me :psst'

    close()
    T.eq(shown(), 'carol', 'a mention first')
    T.eq(control.view_state 'buffer'.previous.test, '#b', 'M-s still goes back')
    HUB.current.routes['ui.draw']()
    close()
    T.eq(shown(), '#b', 'then back to the previous one')
    T.eq(control.view_state 'buffer'.previous.test, nil, 'which is no longer previous')
    close()
    T.eq(shown(), '#a', 'then activity')
    HUB.current.routes['ui.draw']()
    close()
    T.eq(shown(), '#d', 'then the next by name')
    close()
    T.eq(shown(), nil, 'none left')

    -- closing another buffer leaves the shown one
    c:recv ':me!u@h JOIN #f'
    c:recv ':me!u@h JOIN #g'
    cmdline.execute 'talk #f'
    cmdline.execute 'close #g'
    T.eq(shown(), '#f', 'unchanged')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('closing a query visited with M-a goes back to the channel', function()
    local c = boot()
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':me!u@h JOIN #busy'
    cmdline.execute 'talk #chan'
    HUB.current.routes['ui.draw']()

    T.require 'hub.features.chat'.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :got a minute?'
    key('M-a')
    T.eq(talk.target 'test', 'bob', 'to the query')
    HUB.current.routes['ui.draw']()
    c:recv ':alice!a@h PRIVMSG #busy :chatter'
    c:recv ':alice!a@h PRIVMSG #chan :chatter'
    cmdline.execute 'close'
    T.eq(talk.target 'test', '#chan', 'back where I was')
end)

T.case('M-a leaves the shown buffer, its activity not drawn yet', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    T.require 'hub.runtime.pace'.interval = 60
    c:recv ':me!u@h JOIN #busy'
    cmdline.execute 'talk bob'
    HUB.current.routes['ui.draw']()
    HUB.drawn_at = T.require 'hub.runtime.clock'.now()

    c:recv ':alice!a@h PRIVMSG #busy :chatter'
    c:recv ':bob!b@h PRIVMSG me :hello'
    local bob = T.require 'hub.features.chat'.buffer('test', 'bob')
    T.eq(bob.mention, true, 'not drawn yet')
    key('M-a')
    T.eq(talk.target 'test', '#busy', 'to the other buffer')

    -- from another view, the mention goes first, in the target too
    talk.set_target('test', 'bob')
    control.set_view 'console'
    key('M-a')
    T.eq({HUB.state.ui.view, talk.target 'test'}, {'buffer', 'bob'}, 'to the mention')
end)

T.case('views follow their events once, after a reload too', function()
    local c = boot()
    T.ok(T.reload(), 'reloaded')
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    for _, topic in ipairs {'chat.focus', 'chat.buffer', 'chat.show_channel'} do
        local n = 0
        for _, s in ipairs(HUB.current.bus.topics[topic]) do
            if s.owner == 'hub.ui' then n = n + 1 end
        end
        T.eq(n, 1, topic .. ': one subscription')
    end

    c:recv ':me!u@h JOIN #a'
    c:recv ':me!u@h JOIN #b'
    control.set_view 'console'
    cmdline.execute 'talk #a'
    T.eq({HUB.state.ui.view, talk.target 'test'}, {'buffer', '#a'}, '/talk shows the buffer')
    cmdline.execute 'close'
    T.eq(talk.target 'test', '#b', 'closing the shown buffer moves on')
end)

T.case('the shown buffer is marked seen only while the terminal has focus', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    local tty = T.require 'hub.runtime.tty'
    T.require 'hub.features.chat'.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :first'
    talk.set_target('test', 'bob')
    control.set_view 'buffer'
    HUB.current.routes['ui.draw']()
    local buffer = chat.buffer('test', 'bob')
    T.eq(buffer.activity, 0, 'seen when shown with focus')

    -- as the terminal reports it
    HUB.current.routes['ui.entry']('on_focus', false)
    T.eq(tty.focused(), false, 'unfocused')
    c:recv ':bob!b@h PRIVMSG me :while away'
    HUB.current.routes['ui.draw']()
    T.eq({buffer.activity, buffer.mention}, {1, true}, 'unseen while unfocused')
    HUB.current.routes['ui.entry']('on_focus', true)
    HUB.current.routes['ui.draw']()
    T.eq({buffer.activity, buffer.mention}, {0, false}, 'seen on return')
end)

T.case('the terminal title names the view and marks unseen chat', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local tty = T.require 'hub.runtime.tty'
    local function draw()
        HUB.current.routes['ui.draw']()
        return HUB.tty_title
    end

    control.set_view 'status'
    T.eq(draw(), 'snowcone - test status', 'a view by its title')

    c:recv ':me!u@h JOIN #chan'
    T.require 'hub.features.chat'.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :hi'
    talk.set_target('test', 'bob')
    control.set_view 'buffer'
    T.eq(draw(), 'snowcone - test bob', 'the buffer view by its target')

    tty.set_focus(false)
    c:recv ':alice!a@h PRIVMSG #chan :hello'
    T.eq(draw(), '+ snowcone - test bob', 'unseen activity first')
    c:recv ':bob!b@h PRIVMSG me :still there?'
    T.eq(draw(), '! snowcone - test bob', 'a mention outranks activity')
    tty.set_focus(true)
    T.eq(draw(), '+ snowcone - test bob', 'the shown buffer is seen, the channel is not')

    talk.set_target('test', '#chan')
    T.eq(draw(), 'snowcone - test #chan', 'all seen')
end)

T.case('the paging keys scroll any rolling view within its log', function()
    boot()
    local control = T.require 'hub.ui.control'
    local log = T.require 'hub.runtime.log'
    for i = 1, 100 do log.add('test', 'line %d', i) end
    control.set_view 'status'
    HUB.current.routes['ui.draw']()
    local vs = control.view_state 'status'
    local size = T.require 'hub.lib.OrderedMap'.size(HUB.state.log)
    -- 40 rows: the title, 38 rows of log (one the divider), the input line
    key('pageup')
    T.eq(vs.scroll, 36, 'a page keeps one entry in view')
    for _ = 1, 5 do key('pageup') end
    T.eq(vs.scroll, size - 37, 'stops with the oldest entry in view')
    key('down')
    T.eq(vs.scroll, size - 38, 'a line')
    for _ = 1, 5 do key('pagedown') end
    T.eq(vs.scroll, 0, 'back to the newest')
    key('home')
    T.eq(vs.scroll, size - 37, 'Home goes to the oldest')
    key('end')
    T.eq(vs.scroll, 0, 'End to the newest')
end)

-- What a rotating log of {text} entries shows, newest first, drawn into
-- a window of `rows` rows
local function rotation(vs, om, rows, show)
    local win = ncurses.newwin(rows, 80)
    T.require 'hub.ui.draw'.draw_rotation(win, vs, 0, rows, om, show, function(w, entry)
        w:waddstr('|' .. entry.text)
    end)
    -- rows from the divider up, wrapping round
    local divider
    for y = 0, rows - 1 do
        if not fake_ncurses.row(win, y):find('|', 1, true) then divider = y end
    end
    local list = {}
    for i = 1, rows - 1 do
        local text = fake_ncurses.row(win, (divider - i) % rows):match '|([^·]*)'
        if text then table.insert(list, text) end
    end
    return list
end

-- The text on each row of a rolling log as drawn, '-' for the divider,
-- '' for an empty row
local function rolling_screen(vs, om, rows, show)
    -- as wide as the divider, which a view's pad holds unwrapped
    local win = ncurses.newwin(rows, 1000)
    T.require 'hub.ui.draw'.draw_rotation(win, vs, 0, rows, om, show, function(w, entry)
        w:waddstr('|' .. entry.text)
    end)
    local out = {}
    for y = 0, rows - 1 do
        local row = fake_ncurses.row(win, y)
        out[y + 1] = row:match '|([^·]*)' or (row:find('·', 1, true) and '-') or ''
    end
    return out
end

T.case('a scrolled rolling view stays put, counting the entries it shows', function()
    boot()
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local om = OrderedMap.new(100)
    local function add(text) OrderedMap.insert(om, nil, {text = text, epoch = 0, timestamp = 0}) end
    for i = 1, 40 do add((i % 2 == 0 and 'foo ' or 'bar ') .. i) end
    local vs = {scroll = 0}
    local foo = function(entry) return entry.text:find 'foo' ~= nil end

    T.eq(rotation(vs, om, 5, foo), {'foo 40', 'foo 38', 'foo 36', 'foo 34'}, 'the newest matches')
    T.eq(vs.max_scroll, 16, 'the limit counts matches: 20 less a window of 4')
    vs.scroll = 4
    T.eq(rotation(vs, om, 5, foo), {'foo 32', 'foo 30', 'foo 28', 'foo 26'}, 'a page back is four matches')
    for i = 41, 60 do add('bar ' .. i) end
    T.eq(rotation(vs, om, 5, foo), {'foo 32', 'foo 30', 'foo 28', 'foo 26'}, 'unmoved by others')
    add 'foo 61'
    T.eq(rotation(vs, om, 5, foo), {'foo 32', 'foo 30', 'foo 28', 'foo 26'}, 'and by matches')

    -- emptied and refilled while scrolled
    OrderedMap.reset(om)
    for i = 1, 8 do add('new ' .. i) end
    T.eq(rotation(vs, om, 5), {'new 4', 'new 3', 'new 2', 'new 1'}, 'from the newest, once each')
    vs.scroll = 0
    T.eq(rotation(vs, om, 5), {'new 8', 'new 7', 'new 6', 'new 5'}, 'and unscrolled')
end)

T.case('scrolled back, a full map keeps the screen full as it drops entries', function()
    boot()
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local om = OrderedMap.new(10)
    local function add(text) OrderedMap.insert(om, nil, {text = text, epoch = 0, timestamp = 0}) end
    for i = 1, 10 do add('m' .. i) end
    local vs = {scroll = 0}
    local function screen() return rolling_screen(vs, om, 5) end

    screen()
    vs.scroll = vs.max_scroll
    T.eq(screen(), {'m1', 'm2', 'm3', 'm4', '-'}, 'the oldest page')
    add 'm11'
    add 'm12'
    T.eq(screen(), {'m3', 'm4', 'm5', 'm6', '-'}, 'still the oldest page')
    T.eq({vs.scroll, vs.pin}, {6, 12}, 'pinned afresh')
    for i = 13, 30 do add('m' .. i) end
    T.eq(screen(), {'m21', 'm22', 'm23', 'm24', '-'}, 'its pin dropped too')

    -- fewer matches than a screen: back at the newest
    local function fives(entry) return tonumber(entry.text:sub(2)) % 5 == 0 end
    vs.scroll, vs.pin = 1, 30
    T.eq(rolling_screen(vs, om, 5, fives), {'m25', 'm30', '-', '', ''}, 'unscrolled, aligned')
    T.eq({vs.scroll, vs.pin}, {0}, 'and unpinned')
end)

T.case('bringing an entry into view among the newest realigns', function()
    boot()
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local draw = T.require 'hub.ui.draw'
    local om = OrderedMap.new(100)
    local function add(text) OrderedMap.insert(om, nil, {text = text, epoch = 0, timestamp = 0}) end
    for i = 1, 20 do add('m' .. i) end
    local vs = {scroll = 0}
    local function screen() return rolling_screen(vs, om, 5) end
    vs.realign = true
    screen()
    add 'm21'
    T.eq(screen(), {'-', 'm18', 'm19', 'm20', 'm21'}, 'rolled on')
    vs.scroll = 10
    screen()
    local target = OrderedMap.get(om, 20)
    draw.scroll_to(vs, 5, om, nil, function(entry) return entry == target end)
    T.eq(screen(), {'m18', 'm19', 'm20', 'm21', '-'}, 'laid out from the top')
end)

T.case('C-l lays a rolling view out from the top', function()
    boot()
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local om = OrderedMap.new(100)
    local function add(text) OrderedMap.insert(om, nil, {text = text, epoch = 0, timestamp = 0}) end
    local function screen(vs) return rolling_screen(vs, om, 5) end
    for i = 1, 7 do add('m' .. i) end
    local vs = {scroll = 3}

    vs.scroll, vs.realign = 0, true
    T.eq(screen(vs), {'m4', 'm5', 'm6', 'm7', '-'}, 'oldest at the top, newest above the divider')
    T.eq(vs.realign, nil, 'once')
    add 'm8'
    T.eq(screen(vs), {'-', 'm5', 'm6', 'm7', 'm8'}, 'the next finishes the screen')
    add 'm9'
    T.eq(screen(vs), {'m9', '-', 'm6', 'm7', 'm8'}, 'then they start from the top')

    -- with too few to fill it, they start at the top
    OrderedMap.reset(om)
    add 'a'
    add 'b'
    vs.realign = true
    T.eq(screen(vs), {'a', 'b', '-', '', ''}, 'a short log')
    add 'c'
    T.eq(screen(vs), {'a', 'b', 'c', '-', ''}, 'continues below')

    -- leaving the scrollback lays the screen out as C-l does
    OrderedMap.reset(om)
    for i = 1, 9 do add('m' .. i) end
    vs.realign = true
    T.eq(screen(vs), {'m6', 'm7', 'm8', 'm9', '-'}, 'aligned')
    add 'm10'
    add 'm11'
    T.eq(screen(vs), {'m11', '-', 'm8', 'm9', 'm10'}, 'rolled on')
    vs.scroll = 1
    T.eq(screen(vs), {'m7', 'm8', 'm9', 'm10', '-'}, 'scrolled back a line')
    add 'm12'
    vs.scroll = 0
    T.eq(screen(vs), {'m9', 'm10', 'm11', 'm12', '-'}, 'down to the newest: up a line, divider kept at the bottom')
    add 'm13'
    T.eq(screen(vs), {'-', 'm10', 'm11', 'm12', 'm13'}, 'and rolling from there')
end)

T.case('the time column tells the day of entries from before today', function()
    boot()
    local draw = T.require 'hub.ui.draw'
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local day <const> = 86400
    local midnight <const> = 1798156800 -- Friday 2026-12-25
    local now <const> = midnight + 9 * 3600
    local afternoon <const> = 14 * 3600 + 3 * 60 + 22

    for _, case in ipairs {
        {midnight, nil, 'the first second of today'},
        {now + day, nil, 'ahead of our clock'},
        {midnight - 1, 'Th 23:59', 'the last second of yesterday'},
        {midnight - 6 * day, 'Sa 00:00', 'six days ago'},
        {midnight - 7 * day + afternoon, 'Dec 18  ', 'a week ago'},
        {midnight - 364 * day, 'Dec 26  ', 'most of a year ago'},
        {midnight - 365 * day, 'Dec 2025', 'a year ago'},
    } do
        T.eq(draw.day_time(case[1], now), case[2], case[3])
    end

    local time = os.time
    ---@diagnostic disable-next-line: duplicate-set-field
    os.time = function(t) return t and time(t) or now end -- luacheck: ignore 122
    T.cleanup(function() os.time = time end) -- luacheck: ignore 122
    local om = OrderedMap.new(100)
    local function add(epoch)
        OrderedMap.insert(om, nil, {text = 'x', epoch = epoch, timestamp = -100})
    end
    add(midnight - 2 * day + 60)
    add(midnight - day + 60) -- the same time of the next day
    add(midnight - day + 60)
    add(midnight - day + 61)
    add(midnight + 60)
    add(nil) -- kept from before entries had one
    local win = ncurses.newwin(8, 1000)
    draw.draw_rotation(win, {scroll = 0}, 0, 8, om, nil, function(w) w:waddstr '|' end)
    local column = {}
    for y = 0, 5 do column[y + 1] = fake_ncurses.row(win, y):match '^(.-)|' end
    T.eq(column, {'We 00:01', 'Th 00:01', '        ', 'Th 00:01', '00:01:00', '?       '},
        'blank only for the same second of the same day')

    -- an earlier day's is dim on the classic theme, muted on the modern
    local function style(y) return win.style[y][1] end
    T.eq({fake_ncurses.has(style(0)[3], 'dim'), fake_ncurses.has(style(4)[3], 'dim')}, {true, false}, 'classic')
    HUB.state.config.ui.theme = 'modern'
    draw.draw_rotation(win, {scroll = 0}, 0, 8, om, nil, function(w) w:waddstr '|' end)
    T.eq({style(0)[1], style(4)[1]}, {T.require 'hub.ui.theme'.text 'muted', ncurses.COLOR_CYAN}, 'modern')
end)

T.case('a rolling view realigns when the rows or what it shows change', function()
    boot()
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local om, other = OrderedMap.new(100), OrderedMap.new(100)
    local function add(text, map) OrderedMap.insert(map or om, nil, {text = text, epoch = 0, timestamp = 0}) end
    local vs = {scroll = 0}
    local even
    local function screen(rows, map)
        -- a new closure each frame, as views make them
        local show = even and function(entry) return tonumber(entry.text:sub(2)) % 2 == 0 end
        return rolling_screen(vs, map or om, rows or 5, show)
    end
    for i = 1, 9 do add('m' .. i) end
    T.eq(screen(), {'m6', 'm7', 'm8', 'm9', '-'}, 'first drawn: aligned')
    add 'm10'
    add 'm11'
    T.eq(screen(), {'m11', '-', 'm8', 'm9', 'm10'}, 'rolled on')

    T.eq(screen(6), {'m7', 'm8', 'm9', 'm10', 'm11', '-'}, 'taller')
    T.eq(screen(), {'m8', 'm9', 'm10', 'm11', '-'}, 'and back')
    add 'm12'
    T.eq(screen(), {'-', 'm9', 'm10', 'm11', 'm12'}, 'rolled on')

    even = true
    T.eq(screen(), {'m6', 'm8', 'm10', 'm12', '-'}, 'filtered')
    add 'm13'
    T.eq(screen(), {'m6', 'm8', 'm10', 'm12', '-'}, 'unshown, unmoved')
    add 'm14'
    T.eq(screen(), {'-', 'm8', 'm10', 'm12', 'm14'}, 'shown, rolled on')

    -- another map drawn meanwhile keeps its own
    add('x2', other)
    T.eq(screen(5, other), {'x2', '-', '', '', ''}, 'another map')
    add 'm16'
    T.eq(screen(), {'m16', '-', 'm10', 'm12', 'm14'}, 'this one rolls on')

    for i = 17, 30 do add('m' .. i) end
    T.eq(screen(), {'m24', 'm26', 'm28', 'm30', '-'}, 'a screen at once: aligned')

    even = nil
    OrderedMap.reset(om)
    add 'm1'
    T.eq(screen(), {'m1', '-', '', '', ''}, 'emptied: aligned')

    -- drawn empty in between: nothing to carry on from
    for i = 2, 7 do add('m' .. i) end
    T.eq(screen(), {'m4', 'm5', 'm6', 'm7', '-'}, 'aligned')
    OrderedMap.reset(om)
    T.eq(screen(), {'-', '', '', '', ''}, 'drawn empty')
    add 'm1'
    T.eq(screen(), {'m1', '-', '', '', ''}, 'the next starts at the top')
    add 'm2'
    T.eq(screen(), {'m1', 'm2', '-', '', ''}, 'and continues below')

    -- a filter changed as matching entries arrived
    add 'm3'
    add 'm5'
    T.eq(screen(), {'m1', 'm2', 'm3', 'm5', '-'}, 'aligned')
    add 'm6'
    add 'm8'
    even = true
    T.eq(screen(), {'m2', 'm6', 'm8', '-', ''}, 'the old entries lost: aligned')
end)

T.case('choosing another network unscrolls its views', function()
    boot()
    local control = T.require 'hub.ui.control'
    local vs = control.view_state 'console'
    vs.scroll, vs.pin = 3, 10
    local status = control.view_state 'status'
    status.scroll = 2
    control.set_current_net 'test'
    T.eq({vs.scroll, vs.pin}, {3, 10}, 'the same network: kept')
    HUB.state.ui.current_net = 'other'
    control.set_current_net 'test'
    T.eq({vs.scroll, vs.pin}, {0}, 'a network view unscrolled')
    T.eq(status.scroll, 2, 'a global view kept')
end)

T.case('choosing another buffer or view unscrolls it', function()
    boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local vs = control.view_state 'buffer'
    talk.set_target('test', '#a')
    vs.scroll, vs.pin = 3, 10
    talk.set_target('test', '#a')
    T.eq({vs.scroll, vs.pin}, {3, 10}, 'the same buffer: kept')
    talk.set_target('test', '#b')
    T.eq({vs.scroll, vs.pin}, {0}, 'another buffer: unscrolled')

    control.set_view 'console'
    local console = control.view_state 'console'
    console.scroll, console.pin = 3, 10
    control.set_view 'console'
    T.eq({console.scroll, console.pin}, {3, 10}, 'the same view: kept')
    control.set_view 'status'
    control.set_view 'console'
    T.eq({console.scroll, console.pin}, {0}, 'back to it: unscrolled')
end)

-- The pad document views draw into: the newest one as wide as the screen,
-- or for a wide view as the main pad (the detail pane's and the main pad
-- are made before it)
local function document_pad()
    local wide = T.require 'hub.ui.pads'.width
    for i = #fake_ncurses.windows, 1, -1 do
        local win = fake_ncurses.windows[i]
        if win.kind == 'newpad' and (win.w == tty_width or win.w == wide) then return win end
    end
end

T.case('a shown query follows its nick, and M-s still goes back', function()
    local c = boot()
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':bob!b@h PRIVMSG me :hi'
    cmdline.execute 'talk #chan'
    cmdline.execute 'talk bob'
    c:recv ':bob!b@h NICK zed'
    T.eq(talk.target 'test', 'zed', 'still shown')
    T.ok(status_bar():find('zed', 1, true), 'by its new name')
    key('M-s')
    T.eq(talk.target 'test', '#chan', 'back')
    key('M-s')
    T.eq(talk.target 'test', 'zed', 'and back to it by its new name')
end)

T.case('i opens the shown buffer\'s information; a server\'s buffer takes no lines', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':bob!b@h PRIVMSG me :hi'
    c:recv ':irc.example WALLOPS :hello'
    control.set_view 'buffer'
    local function opened(target)
        talk.set_target('test', target)
        control.close_detail()
        key('i')
        local detail = control.detail()
        return {detail and detail.kind, detail and detail.data.name}
    end
    T.eq(opened '#chan', {'channel', '#chan'}, 'a channel')
    T.eq(opened 'bob', {'nick', 'bob'}, 'a nick')
    T.eq(opened 'irc.example', {'server', 'irc.example'}, 'a server')

    for _, k in ipairs {'t', 'a', 'T', 'M-t'} do
        key(k)
        T.eq(HUB.state.ui.input.mode, nil, 'no input mode')
    end
    T.eq(#T.log_lines 'error', 4, 'each refused')
    T.ok(T.log_lines 'error'[1]:find('irc.example is a server', 1, true), T.log_lines 'error'[1])
    T.eq(opened '*inbox*', {nil, nil}, 'the inbox has no pane')
    key('t')
    T.eq(HUB.state.ui.input.mode, nil, 'nor takes lines')
    T.ok(T.log_lines 'error'[5]:find('the inbox takes no messages', 1, true), T.log_lines 'error'[5])
    talk.set_target('test', 'bob')
    key('t')
    T.eq(HUB.state.ui.input.mode, 'talk', 'a nick takes lines')
end)

T.case('j lists the buffers to jump to by labels they keep', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    for _, chan in ipairs {'#a', '#b', '#c'} do
        c:recv(':me!u@h JOIN ' .. chan)
    end
    T.require 'hub.features.chat'.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :hi'
    cmdline.execute 'talk #a'
    cmdline.execute 'talk #c'
    control.set_view 'buffer'
    local function pane()
        HUB.current.routes['ui.draw']()
        return rows_of(detail_pad())
    end

    key('j')
    T.eq(control.detail().kind, 'jump', 'opened')
    local rows = pane()
    -- M-a goes to bob, the one with a mention; M-s back to #a
    T.ok(has_row(rows, '^0←#a  1 #b  2 #c  3→bob$'), table.concat(rows, '\n', 0, #rows))

    -- an unassigned label is taken and does nothing
    key('z')
    T.eq({control.detail().kind, HUB.state.ui.input.mode}, {'jump', nil}, 'swallowed')

    -- closing #b frees its label for the next buffer; the rest keep theirs,
    -- a rename too
    cmdline.execute 'close #b'
    c:recv ':bob!b@h NICK zed'
    c:recv ':me!u@h JOIN #new'
    rows = pane()
    T.ok(has_row(rows, '^0←#a  2 #c  1 #new  3→zed$'), table.concat(rows, '\n', 0, #rows))

    -- a label jumps there and closes the pane
    key('3')
    T.eq({control.detail(), talk.target 'test', HUB.state.ui.view}, {nil, 'zed', 'buffer'}, 'jumped')

    -- the columns are as wide as their widest names
    control.open_detail('jump', 'test', {})
    for i = 1, 40 do c:recv(string.format(':me!u@h JOIN #chan%02d', i)) end
    c:recv(':me!u@h JOIN #' .. string.rep('x', 40))
    rows = pane()
    T.ok(has_row(rows, ' I #' .. string.rep('x', 22) .. '…$'), table.concat(rows, '\n', 0, #rows))
    T.ok(#rows < 10, 'in columns')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('configured buffers keep their labels, have none, or are left out of the jump pane', function()
    local c = boot {
        {name = '#pinned', label = '0'}, {name = '#later', label = '1'},
        {name = '#nolabel', label = false}, {name = '#hidden', hidden = true},
    }
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    for _, chan in ipairs {'#a', '#hidden', '#nolabel', '#pinned'} do
        c:recv(':me!u@h JOIN ' .. chan)
    end
    control.set_view 'buffer'
    control.open_detail('jump', 'test', {})
    local function pane()
        HUB.current.routes['ui.draw']()
        return rows_of(detail_pad())
    end

    -- #a skips 1, kept for #later, which isn't open
    local rows = pane()
    T.ok(has_row(rows, '^2 #a  ' .. '  #nolabel  0 #pinned$'), table.concat(rows, '\n', 0, #rows))
    c:recv ':me!u@h JOIN #later'
    rows = pane()
    T.ok(has_row(rows, '1 #later'), table.concat(rows, '\n', 0, #rows))

    key('0')
    T.eq(talk.target 'test', '#pinned', 'jumped by the configured label')

    -- a hidden buffer isn't shown, but its label, 3 after #a's, works
    control.open_detail('jump', 'test', {})
    key('3')
    T.eq({control.detail(), talk.target 'test'}, {nil, '#hidden'}, 'jumped to the hidden buffer')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('a reload moves labels to newly configured buffers, and others take free ones', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    for _, chan in ipairs {'#a', '#b', '#c'} do
        c:recv(':me!u@h JOIN ' .. chan)
    end
    control.set_view 'buffer'
    control.open_detail('jump', 'test', {})
    local function pane()
        HUB.current.routes['ui.draw']()
        return rows_of(detail_pad())
    end
    local function reload(buffers)
        T.ok(T.reload {config = {networks = {{
            id = 'test',
            socket = {type = 'tcp', host = 'test.example', port = 6667},
            identity = {nick = 'me'},
            servers_file = path.abspath(here .. '/fixtures/servers.toml'),
            buffers = buffers,
        }}}}, 'reloaded')
    end
    local rows = pane()
    T.ok(has_row(rows, '^0 #a  1 #b  2 #c$'), table.concat(rows, '\n', 0, #rows))

    -- #c takes 0 from #a, and #a takes 3, as 1 and 2 are #b's and the
    -- unopened #d's
    reload {{name = '#c', label = '0'}, {name = '#d', label = '2'}}
    rows = pane()
    T.ok(has_row(rows, '^3 #a  1 #b  0 #c$'), table.concat(rows, '\n', 0, #rows))

    -- a hidden buffer keeps its label, so no other takes it
    reload {{name = '#c', hidden = true}}
    c:recv ':me!u@h JOIN #e'
    rows = pane()
    T.ok(has_row(rows, '^3 #a  1 #b  2 #e$'), table.concat(rows, '\n', 0, #rows))
    reload {}
    rows = pane()
    T.ok(has_row(rows, '^3 #a  1 #b  0 #c  2 #e$'), table.concat(rows, '\n', 0, #rows))
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('a document view grows to its whole length and pages down from the top', function()
    boot()
    local control = T.require 'hub.ui.control'
    control.set_view 'help'
    key('M-g') -- every feature's commands: longer than a screen
    HUB.current.routes['ui.draw']()
    local vs = control.view_state 'help'
    local pad = document_pad()
    T.ok(pad.h > tty_height, 'the pad grew past the screen')
    T.ok(pad.y < pad.h - 1, 'and holds every row')
    T.eq(vs.max_scroll, pad.y - (tty_height - 1), 'scrolls until the last row shows')

    T.ok(not status_bar():find 'scroll', 'no position at the top')

    key('pagedown')
    -- its group headings are kept, which takes a row from the page
    T.eq(vs.scroll, math.min(tty_height - 3, vs.max_scroll), 'PgDn moves down a page less a row')
    T.ok(status_bar():find(string.format('scroll %d/%d', vs.scroll, vs.max_scroll), 1, true), 'position once down')
    HUB.current.routes['ui.draw']()
    T.eq(pad.top, vs.scroll + 1, 'shown from the row after, the heading over that one')
    local held = pad.shown[0]
    T.ok(held < vs.scroll and pad.shown[1] == vs.scroll + 1, 'under a heading from above')
    local text = rows_of(pad)
    T.ok(text[held]:find '^%S' and text[held - 1] == '', 'a group heading, after its blank row: ' .. text[held])
    for _ = 1, 50 do key('pagedown') end
    T.eq(vs.scroll, vs.max_scroll, 'stops at the end')
    key('home')
    T.eq(vs.scroll, 0, 'Home goes to the top')
    key('end')
    T.eq(vs.scroll, vs.max_scroll, 'End to the bottom')
    key('up')
    T.eq(vs.scroll, vs.max_scroll - 1, 'up a line')
    key('esc')
    T.eq(vs.scroll, 0, 'Esc returns to the top')
end)

T.case('the status bar names the two who last started typing', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local advance = T.stop_clock()
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    T.ok(not status_bar():find('…', 1, true), 'nobody typing')

    c:recv '@+typing=active :alice!a@h TAGMSG #chan'
    advance(1)
    c:recv '@+typing=active :bob!b@h TAGMSG #chan'
    advance(1)
    c:recv '@+typing=active :carol!c@h TAGMSG #chan'
    c:recv '@+typing=active :alice!a@h TAGMSG #chan'
    T.ok(status_bar():find(' carol, bob… ', 1, true), 'the latest two; a refresh is no change')

    advance(1)
    c:recv '@+typing=paused :carol!c@h TAGMSG #chan'
    T.ok(status_bar():find(' bob, alice… ', 1, true), 'not those who paused')

    advance(6)
    T.ok(not status_bar():find('…', 1, true), 'gone once they lapse')
end)

T.case('the buffer view with none chosen shows one with activity, else the first', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #a'
    c:recv ':me!u@h JOIN #b'
    c:recv ':me!u@h JOIN #c'
    c:recv ':alice!a@h PRIVMSG #b :hello'
    T.eq(talk.target 'test', nil, 'joining chooses none')
    control.set_view 'buffer'
    HUB.current.routes['ui.draw']()
    T.eq(talk.target 'test', '#b', 'the one with activity')

    talk.set_target('test', nil)
    HUB.current.routes['ui.draw']()
    T.eq(talk.target 'test', '#a', 'with none active, the first by name')

    talk.set_target('test', '#gone')
    HUB.current.routes['ui.draw']()
    T.eq(talk.target 'test', '#gone', 'one chosen is kept, open or not')
end)

T.case('the status bar shows the modes of the view as one fragment', function()
    local c = boot()
    -- enough to scroll back through
    for i = 1, 60 do c:recv(':irc.test NOTICE * :x ' .. i) end
    local control = T.require 'hub.ui.control'
    local sep = T.require 'hub.ui.statusbar'.thin_separator
    control.set_view 'console'
    T.ok(not status_bar():find 'show', 'none by default')

    key('M-h')
    control.view_state 'console'.scroll = 3
    control.view_state 'console'.filter = 'x'
    T.ok(status_bar():find(' show scroll 3 filter "x" ' .. sep, 1, true), 'in order, together')

    control.view_state 'console'.hscroll = 16
    T.ok(status_bar():find(' scroll 3,+16 ', 1, true), 'horizontal scroll')
end)

T.case('[ui] theme and separators choose the status bar band and glyphs', function()
    boot()
    local control = T.require 'hub.ui.control'
    local powerline = utf8.char(0xE0B0)
    control.set_view 'console'
    HUB.state.config.ui = {}

    local bar = status_bar()
    T.eq(utf8.len(bar), tty_width, 'the band runs to the end of the row')
    T.ok(bar:find(powerline, 1, true), 'triangles by default')

    HUB.state.config.ui = {theme = 'classic', separators = 'plain'}
    bar = status_bar()
    T.ok(utf8.len(bar) < tty_width and not bar:find ' $', 'classic: no band')
    T.ok(not bar:find(powerline, 1, true), 'plain: no font glyphs')
    T.eq(T.require 'hub.ui.statusbar'.thin_separator, '│', 'plain: a bar between fragments of one background')
end)

T.case('chips and segments: padded when modern, capped when rounded, bracketed when classic', function()
    boot()
    local clicks = T.require 'hub.ui.clicks'
    local cap_l, cap_r = utf8.char(0xE0B6), utf8.char(0xE0B4)
    local hits = {}
    local function drawn(ui, f)
        HUB.state.config.ui = ui
        local win = ncurses.newwin(1, 40)
        clicks.reset()
        f(win)
        clicks.place(0, 1, 0)
        return V.fake_ncurses.row(win, 0)
    end
    local function chip(win) clicks.chip(win, 'x', function() end) end
    T.eq(drawn({}, chip), ' x ', 'modern: padded')
    T.eq(drawn({separators = 'rounded'}, chip), cap_l .. 'x' .. cap_r, 'rounded: between caps')
    T.eq(drawn({theme = 'classic'}, chip), '[x]', 'classic: in brackets')

    local function segments(win)
        clicks.segments(win, {
            {label = 'a', action = function() table.insert(hits, 'a') end},
            {label = 'b', on = true, action = function() table.insert(hits, 'b') end},
        })
    end
    T.eq(drawn({}, segments), ' a  b ', 'modern: adjacent chips')
    clicks.hit(0, 4, false)
    T.eq(drawn({separators = 'rounded'}, segments), cap_l .. 'a  b' .. cap_r, 'rounded: caps at the ends')
    clicks.hit(0, 0, false)
    T.eq(drawn({theme = 'classic'}, segments), '[a|b]', 'classic: one bracketed control')
    clicks.hit(0, 3, false)
    clicks.hit(0, 0, false)
    T.eq(hits, {'b', 'a', 'b'}, 'each segment clicks as its own, its brackets not')

    local function pair(win)
        clicks.chip(win, 'x', function() end)
        clicks.chip_gap(win)
        clicks.chip(win, 'y', function() end)
    end
    T.eq(drawn({}, pair), ' x   y ', 'modern: a space between chips')
    T.eq(drawn({separators = 'rounded'}, pair), cap_l .. 'x' .. cap_r .. cap_l .. 'y' .. cap_r,
        'rounded: the caps part them')
    T.eq(drawn({theme = 'classic', separators = 'rounded'}, pair), '[x] [y]', 'classic: a space, rounded or not')

    -- a disabled chip takes its place but no click
    local pressed = false
    local function disabled(win) clicks.chip(win, 'x', function() pressed = true end, 'disabled') end
    T.eq(drawn({}, disabled), ' x ', 'modern: in its place')
    T.eq(clicks.hit(0, 1, false), false, 'no click')
    T.eq(drawn({theme = 'classic'}, disabled), '[x]', 'classic: in brackets')
    T.eq(clicks.hit(0, 1, false), false, 'no click there either')
    T.eq(pressed, false, 'never pressed')
end)

T.case('IRC colors on a band of color keep the band, and stay readable on it', function()
    boot()
    local draw = T.require 'hub.ui.draw'
    local addircstr = T.require 'hub.ui.irc_formatting'
    local colors = T.require 'hub.ui.colors'
    local set = {}
    rawset(ncurses, 'colorset', function(fore, back) table.insert(set, fore .. ',' .. back) end)
    local win = ncurses.newwin(1, 40)
    -- a band in the very color IRC 91 comes out as
    local band = colors.irc(91, ncurses.COLORS)
    draw.set_base(win, 200, band)
    addircstr(win, '\x0391hidden\x0304,99reset')
    rawset(ncurses, 'colorset', nil)
    local seen = {}
    for _, pair in ipairs(set) do seen[pair] = true end
    T.ok(seen['200,' .. band] and not seen[band .. ',' .. band], 'the band\'s color drawn in its text color')
    T.ok(seen[colors.irc(4, ncurses.COLORS) .. ',' .. band], 'a default background (99) is the band')
end)

T.case('the status bar names a few buffers with unseen messages, mentions first', function()
    local c = boot()
    local chat = T.require 'hub.features.chat'
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    for _, chan in ipairs {'#a', '#b', '#c', '#d', '#e', '#f'} do
        c:recv(':me!u@h JOIN ' .. chan)
        chat.look(chat.buffer('test', chan))
    end
    cmdline.execute 'talk #a'
    control.set_view 'buffer'
    for _, chan in ipairs {'#b', '#c', '#d', '#e', '#f'} do
        c:recv(':bob!b@h PRIVMSG ' .. chan .. ' :hello')
    end
    T.require 'hub.features.chat'.open('test', 'carol')
    c:recv ':carol!c@h PRIVMSG me :psst'

    local bar = status_bar()
    T.ok(bar:find(' carol #b #c #d %+2 *$'),
        'the mention, then by name, then how many more, in one fragment')
    T.ok(not bar:find('#e', 1, true) and not bar:find('#f', 1, true), 'the rest only counted')
end)

T.case('a list wraps under its value column, even when a word ends at the edge', function()
    boot()
    local fields = T.require 'hub.ui.fields'
    -- 32 columns: the label takes 12, so four words and their spaces end
    -- in the last column, which moves the cursor to the next row
    local win = ncurses.newpad(10, 32)
    local ctx = {cols = 32, vs = {expanded = {w = true}}, add_chip = function(w, text) w:waddstr('[', text, ']') end}
    fields.label(win, 'words')
    fields.words(ctx, win, 'w', {'aaaa', 'bbbb', 'cccc', 'dddd', 'eeee', 'ffff', 'gggg', 'hhhh'})
    T.eq(fake_ncurses.row(win, 0), '     words: aaaa bbbb cccc ', 'the fourth word goes to the next row')
    for y = 1, win.y - 1 do
        T.ok(fake_ncurses.row(win, y):find '^            %S', 'row ' .. y .. ' under the values')
    end
end)

T.case('wide characters take two cells and combining marks none', function()
    boot()
    local draw = T.require 'hub.ui.draw'
    for text, cells in pairs {
        ['日本語'] = 6, ['한국어'] = 6, ['😀 hi'] = 5, ['e\u{301}te\u{301}'] = 3,
        ['a\u{300}\u{301}\u{302}'] = 1, ['❤\u{fe0f}'] = 1, ['👩\u{200d}💻'] = 4,
    } do
        T.eq(draw.width(text), cells, text)
        for _, right in ipairs {false, true} do
            local win = ncurses.newpad(1, 20)
            win:waddstr(draw.cell(text, 8, right), '|')
            T.eq(select(2, ncurses.getyx(win)), 9, text .. ' fills its column')
        end
    end
    T.eq(draw.cut('日本語', 5), '日本…', 'cut between characters')
    T.eq(draw.cut('日本語', 4), '日…', 'a cell short, as 本 would straddle the cut')
    T.eq(draw.cell('日本語', 4), '日… ', 'which a cell fills')
    T.eq(draw.cut('日本語', 6), '日本語', 'no wider than its cells')
    T.eq({draw.clip('日本語', 3), draw.clip('abc', 2), draw.clip('ab', 2)}, {'日', 'ab', 'ab'}, 'clipped without …')
    T.eq(draw.cut('日本語', 1), '…', 'no room for one')
    T.eq(draw.cut('ae\u{301}bc', 3), 'ae\u{301}…', 'a mark stays with its letter')
    T.eq(draw.cut('abe\u{301}', 3), 'abe\u{301}', 'and takes no cell at the end')
end)

T.case('text wraps by the cells of wide characters and combining marks', function()
    boot()
    local draw = T.require 'hub.ui.draw'
    local function wrapped(text, cols, indent)
        local win = ncurses.newpad(10, cols)
        draw.wrap_text(win, text, cols, indent)
        local rows = {}
        for y = 0, win.y do table.insert(rows, fake_ncurses.row(win, y)) end
        return rows
    end
    T.eq(wrapped('日本 日本 日本 日本', 16, 2), {'日本 日本 日本', '  日本'}, 'words')
    T.eq(wrapped('日本語日本語日本語', 10, 2), {'日本語日', '  本語日', '  本語'}, 'a long word, between characters')
    T.eq(wrapped(('e\u{301}'):rep(12), 10, 2), {('e\u{301}'):rep(9), '  ' .. ('e\u{301}'):rep(3)},
        'marks take no room and stay with their letters')
    T.eq(wrapped('日本', 4, 2), {'日', '  本', ''}, 'and ends where no row has room for a character')
    T.eq(draw.wrap_breaks(' ', 20, 20, 2), {{from = 1, to = 1, newline = false}}, 'a space past the row')
    -- text in another encoding, as a topic can be
    local scrub = T.require 'hub.lib.scrub'
    T.eq(wrapped(scrub(('\xcf\xf0\xe8 '):rep(4)), 13, 2),
        {'\u{fffd}\u{fffd}\u{fffd} \u{fffd}\u{fffd}\u{fffd} \u{fffd}\u{fffd}\u{fffd}', '  \u{fffd}\u{fffd}\u{fffd} '},
        'bytes that are not UTF-8')
end)

T.case('a cell counts cells, not bytes, cutting and padding', function()
    boot()
    local draw = T.require 'hub.ui.draw'
    local scrub = T.require 'hub.lib.scrub'
    -- ␛ is three bytes: %-4.4s would split it and pad short
    local text = scrub 'ab\27cd'
    T.eq(draw.width(text), 5, 'five characters')
    T.eq(draw.cell(text, 4), 'ab␛…', 'cut to four cells, ending in …')
    T.eq(draw.cell('ab␛', 5), 'ab␛  ', 'padded on the right')
    T.eq(draw.cell('ab␛', 5, true), '  ab␛', 'and on the left')
    T.eq(draw.width '\xff\xfe', 2, 'a byte a cell of text that is not UTF-8')
    -- stray continuation bytes are cells too, not part of a character
    T.eq(draw.cut('ab\x80\x80\x80\x80cd', 4), 'ab\x80…', 'cut by bytes, to its cells')
    T.eq(draw.cell('ab\x80\x80\x80\x80cd', 4), 'ab\x80…', 'and as a cell')
    T.eq({draw.cut('abc', 0), draw.cut('\xffabc', 0), draw.cut('abc', -1)}, {'', '', ''}, 'no cells, no text')

    local win = ncurses.newpad(2, 20)
    win:waddstr '>'
    local _, x = ncurses.getyx(win)
    win:waddstr('é', '␛')
    draw.pad_from(win, x, 5)
    win:waddstr '|'
    T.eq(fake_ncurses.row(win, 0), '>é␛   |', 'padded from where the pieces began')
end)

T.case('a chip after wrapped text stays under the value column, even when the text ends at the edge', function()
    boot()
    local fields = T.require 'hub.ui.fields'
    local ctx = {cols = 32}
    local function chip_after(text)
        local win = ncurses.newpad(10, 32)
        fields.label(win, 'topic')
        fields.text(ctx, win, text)
        fields.fit(ctx, win, 3)
        win:waddstr '[x]'
        local rows = {}
        for y = 0, win.y do table.insert(rows, fake_ncurses.row(win, y)) end
        return rows
    end
    -- 31 columns a row: the label takes 12, so 19 cells of text end a
    -- column before the last, where a space would move to the next row
    T.eq(chip_after(string.rep('a', 19)), {'     topic: ' .. string.rep('a', 19), '            [x]'},
        'text ending a column before the last')
    T.eq(chip_after(string.rep('a', 15)), {'     topic: ' .. string.rep('a', 15) .. ' [x]'},
        'a chip that fits stays on the row')
    T.eq(chip_after(string.rep('a', 16)), {'     topic: ' .. string.rep('a', 16), '            [x]'},
        'one that would reach the last column does not')
end)

T.case('wrapped text continues under its column, breaking a word too long for a row', function()
    boot()
    local draw = T.require 'hub.ui.draw'
    local addircstr = T.require 'hub.ui.irc_formatting'
    local win = ncurses.newpad(10, 20)
    win:waddstr 'label: '
    -- 19 columns a row: "label: aaaa bbbb " is 17, so cccc goes on
    draw.wrap_text(win, 'aaaa bbbb cccc dddddddddddddddddddd e', 20, 7)
    T.eq({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1), fake_ncurses.row(win, 2), fake_ncurses.row(win, 3)},
        {'label: aaaa bbbb', '       cccc', '       dddddddddddd', '       dddddddd e'},
        'under the values, the long word broken')

    win = ncurses.newpad(10, 20)
    win:waddstr 'label: '
    addircstr(win, 'aaaa \x02bbbb\x02 cccc', nil, {cols = 20, indent = 7})
    T.eq({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1)},
        {'label: aaaa bbbb', '       cccc'}, 'through the formatting')

    -- spaces that fill the first row still end it
    win = ncurses.newpad(10, 20)
    win:waddstr 'label: '
    draw.wrap_text(win, (' '):rep(30) .. 'aaaa bbbb', 20, 7)
    T.eq({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1)},
        {'label: ' .. (' '):rep(12), '       aaaa bbbb'}, 'the word starts the next row')

    -- a code inside a word at the end of a row doesn't break it there
    win = ncurses.newpad(10, 20)
    win:waddstr 'label: '
    addircstr(win, 'aaaa bbbb cc\x02cc dd\x0304,05dd\x03 \x01', nil, {cols = 20, indent = 7})
    T.eq({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1)},
        {'label: aaaa bbbb', '       cccc dddd ␁'}, 'the word moves whole, its codes taking no cells')

    -- ^D not followed by a color takes nothing, so ^C after it is a code
    -- and what follows is text
    win = ncurses.newpad(10, 20)
    win:waddstr 'label: '
    addircstr(win, 'aaaa \x04\x03abcdef gggggggg', nil, {cols = 20, indent = 7})
    T.eq({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1)},
        {'label: aaaa abcdef', '       gggggggg'}, 'measured as drawn')

    -- the marks for monospace take cells: with them ccc doesn't fit
    win = ncurses.newpad(10, 20)
    win:waddstr 'label: '
    addircstr(win, 'aaaa bb \x11ccc\x11', nil, {cols = 20, indent = 7})
    T.eq({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1)},
        {'label: aaaa bb', '       `ccc`'}, 'marks measured too')

    -- zero-width spaces, left out, move no break
    win = ncurses.newpad(10, 20)
    addircstr(win, 'aaaa\u{200b} \x02\u{200b}bbbb\u{200b}\x02 cccc dddd eeee', nil, {cols = 20, indent = 2})
    T.eq({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1)},
        {'aaaa bbbb cccc dddd', '  eeee'}, 'without zero-width spaces')

    -- bytes that would be one character without the code between them
    win = ncurses.newpad(10, 20)
    addircstr(win, '\x02\xdf\x0f\xbb aaaa bbbb cccc dddd eeee', nil, {cols = 20, indent = 2})
    T.eq({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1)},
        {'\u{fffd}\u{fffd} aaaa bbbb cccc', '  dddd eeee'}, 'measured apart, as drawn')
end)

-- The text the current view drew: a document view's pad, or the main
-- pad, which the layout makes just before the detail pane's (a wide
-- document's pad is as wide as it, but made after)
local function view_text()
    HUB.current.routes['ui.draw']()
    local win
    if T.require 'hub.ui.control'.current_view().document then
        win = document_pad()
    else
        local wide = T.require 'hub.ui.pads'.width
        for i = #fake_ncurses.windows - 1, 1, -1 do
            local w, after = fake_ncurses.windows[i], fake_ncurses.windows[i + 1]
            if w.kind == 'newpad' and w.w == wide and after.kind == 'newpad' and after.w == tty_width then
                win = w
                break
            end
        end
    end
    if win then
        local rows = rows_of(win)
        return table.concat(rows, '\n', 0, #rows)
    end
    error 'no main pad'
end

T.case('a network that is down says why in /session and /networks', function()
    local c = boot()
    c:recv 'ERROR :Closing Link: 192.0.2.1 (Excess Flood)'
    c:finish 'end of stream'
    local control = T.require 'hub.ui.control'
    for _, view in ipairs {'session', 'networks'} do
        control.set_view(view)
        local text = view_text()
        T.ok(text:find('server: Closing Link: 192.0.2.1 (Excess Flood)', 1, true), view .. ' shows the reason')
        T.ok(not text:find('server server:', 1, true), view .. ' without its kind')
    end
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('a connecting network shows its step in /session and /networks', function()
    boot()
    local control = T.require 'hub.ui.control'
    HUB.state.nets.test.step = 'TLS with irc.example'
    for _, view in ipairs {'session', 'networks'} do
        control.set_view(view)
        T.ok(view_text():find('TLS with irc.example', 1, true), view .. ' shows the step')
    end
end)

T.case('/networks: the filter matches a network\'s name, phase or nick', function()
    T.boot {ui = true, transport = FakeTransport.new(), config = {networks = {
        {id = 'alpha', socket = {type = 'tcp', host = 'a.example', port = 6667}, identity = {nick = 'me'}},
        {id = 'beta', socket = {type = 'tcp', host = 'b.example', port = 6667}, identity = {nick = 'me'}, autoconnect = false},
    }}}
    local control = T.require 'hub.ui.control'
    control.set_view 'networks'
    local function shown()
        local text = view_text()
        return {text:find('alpha ', 1, true) ~= nil, text:find('beta ', 1, true) ~= nil}
    end
    T.eq(shown(), {true, true}, 'both, unfiltered')
    T.ok(view_text():find('Network', 1, true), 'under the heading')
    control.set_filter('networks', 'beta')
    T.eq(shown(), {false, true}, 'by name')
    control.set_filter('networks', 'shelved')
    T.eq(shown(), {false, true}, 'by phase')
    control.set_filter('networks', 'nothing')
    T.eq(shown(), {false, false}, 'none')
    T.ok(view_text():find('Nothing matches the filter', 1, true), 'which it says')

    -- a phase headed elsewhere has a →, padded by cells, not bytes
    control.set_filter('networks', nil)
    HUB.state.nets.alpha.target = 'idle'
    local rows = {}
    for line in (view_text() .. '\n'):gmatch '(.-)\n' do table.insert(rows, line) end
    local function ends(row, text)
        local i = row:find(text, 1, true)
        return i and utf8.len(row, 1, i + #text - 1)
    end
    local row
    for _, r in ipairs(rows) do if r:find('connecting→idle', 1, true) then row = r end end
    T.ok(row, 'the phase shown')
    T.eq(ends(row, ' 0s'), ends(rows[1], 'For'), 'the next column under its heading')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('/session opens the pane of a channel clicked', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv ':me!u@h JOIN #chan'
    control.set_view 'session'
    HUB.current.routes['ui.draw']()
    local rows = rows_of(document_pad())
    for y = 0, #rows do
        local x = rows[y]:find('channels: #chan', 1, true)
        if x then
            HUB.current.routes['ui.entry']('on_mouse', y, utf8.len(rows[y], 1, x) + #'channels: ', false)
            break
        end
    end
    local detail = control.detail()
    T.eq({detail and detail.kind, detail and detail.data.name}, {'channel', '#chan'}, 'a channel')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('/session says which local address the connection is made from', function()
    boot()
    local rec = HUB.state.nets.test
    T.require 'hub.ui.control'.set_view 'session'
    local function text()
        HUB.current.routes['ui.draw']()
        return table.concat(rows_of(document_pad()), '\n')
    end
    T.ok(not text():find(' from 192.0.2.9', 1, true), 'nothing without one')
    local socket = (rec.attempt_cfg or rec.cfg).socket
    socket.local_address = '192.0.2.9'
    T.ok(text():find(socket.host .. ':' .. socket.port .. ' from 192.0.2.9', 1, true), 'after the host and port')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case("/session lists a bouncer's networks, the one this connection is bound to, and why there are none", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    control.set_view 'session'
    local function text()
        HUB.current.routes['ui.draw']()
        return table.concat(rows_of(document_pad()), '\n')
    end
    T.ok(not text():find('Bouncer networks', 1, true), 'none without a bouncer')

    -- the bouncer's capability without notifications: no list comes
    local irc = HUB.state.nets.test.irc --[[@as hub.Irc]]
    irc.caps_enabled['soju.im/bouncer-networks'] = true
    local shown = text()
    T.ok(shown:find('bound: none: this connection reaches only the bouncer', 1, true), 'not bound')
    T.ok(shown:find('networks: not sent: soju.im/bouncer-networks-notify is not enabled', 1, true), 'why no list')
    irc.caps_enabled['soju.im/bouncer-networks-notify'] = true
    T.ok(text():find('networks: not sent yet', 1, true), 'or not yet')

    c:recv ':srv 005 me BOUNCER_NETID=1 :are supported'
    c:recv ':srv BATCH +b soju.im/bouncer-networks'
    c:recv '@batch=b :srv BOUNCER NETWORK 1 :name=libera;state=connected;host=irc.libera.chat;port=6697;tls=1;nickname=me;pass=secret'
    c:recv '@batch=b :srv BOUNCER NETWORK 2 :name=oftc;state=disconnected;host=irc.oftc.net;port=6667;tls=0;realname=Me;error=Connection\\srefused'
    c:recv ':srv BATCH -b'
    shown = text()
    T.ok(shown:find('bound: libera  id 1', 1, true), 'bound to one')
    T.ok(shown:find('1: libera  (this connection)  state connected  host irc.libera.chat:6697 tls  nick me', 1, true),
        'marked')
    T.ok(shown:find('2: oftc  state disconnected  host irc.oftc.net:6667 cleartext  realname Me', 1, true),
        'cleartext, other attributes after')
    T.ok(shown:find('error: Connection refused', 1, true), 'its error under it')
    T.ok(not shown:find('secret', 1, true), 'never the password')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('session lists show one row and expand on a click', function()
    local c = boot()
    local tokens = {}
    for i = 1, 60 do table.insert(tokens, string.format('TOKEN%02d=value', i)) end
    c:recv(':srv 005 me ' .. table.concat(tokens, ' ') .. ' :are supported')
    local control = T.require 'hub.ui.control'
    control.set_view 'session'

    local function isupport()
        HUB.current.routes['ui.draw']()
        local rows, found = rows_of(document_pad()), {}
        for y = 0, #rows do
            if rows[y]:find '^%s*isupport: ' then
                found[1] = y
            elseif found[1] and rows[y]:find '^%s*%w+: ' then
                break
            end
            if found[1] then table.insert(found, rows[y]) end
        end
        return found
    end

    local folded = isupport()
    T.eq(#folded, 2, 'one row')
    local text = folded[2]
    local more = text:match '%[%+(%d+) more%]%s*$'
    T.ok(more, 'ends in an expand button: ' .. text)
    T.ok(#text <= tty_width, 'within the screen')

    -- click the button
    local x = text:find('[+', 1, true) - 1
    HUB.current.routes['ui.entry']('on_mouse', folded[1], x, false)
    local open = isupport()
    T.ok(#open > 2, 'several rows')
    T.ok(open[#open]:find '%[less%]%s*$', 'ends in a fold button')
    T.ok(open[#open]:find 'TOKEN60', 'shows the last token')

    key('esc')
    T.eq(#isupport(), 2, 'Esc folds it again')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('an expanded list indents every row, even after one that fills the width', function()
    boot()
    local fields = T.require 'hub.ui.fields'
    -- three 4-letter words and their spaces fill a 26-column row exactly
    local cols = fields.width + 2 + 3 * 5 - 1
    for _, n in ipairs {7, 8} do
        local win = ncurses.newpad(20, cols)
        local ctx = {cols = cols, vs = {expanded = {t = true}}, add_chip = function(w, text) w:waddstr('[', text, ']') end}
        local list = {}
        for i = 1, n do table.insert(list, string.rep(string.char(96 + i), 4)) end
        fields.label(win, 't')
        fields.words(ctx, win, 't', list)
        local rows = rows_of(win)
        T.ok(#rows > 1, 'wrapped')
        for y = 1, #rows - 1 do
            T.ok(rows[y]:find('^' .. string.rep(' ', fields.width + 2) .. '[%w%[]'), 'row ' .. y .. ' indented: ' .. rows[y])
        end
    end
end)

T.case("Esc resets the view's own filters too", function()
    boot()
    local control = T.require 'hub.ui.control'
    control.set_view 'cliconn'
    local vs = control.view_state 'cliconn'
    vs.scroll, vs.filter, vs.server_filter, vs.conn_filter = 2, 'x', 'srv', true
    key('esc')
    T.eq({vs.scroll, vs.filter, vs.server_filter, vs.conn_filter}, {0}, 'cleared')
    T.ok(HUB.current.commands.prefilter, 'the connection views bring /prefilter')
end)

T.case('a private message shown in a channel is marked > after its sender, ours < after its recipient', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    c:recv '@+draft/channel-context=#chan :alice!a@h PRIVMSG me :psst'
    c:recv '@+draft/channel-context=#chan :me!u@h PRIVMSG bob :back'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    HUB.current.routes['ui.draw']()
    local rows = {}
    for i = #fake_ncurses.windows, 1, -1 do
        local win = fake_ncurses.windows[i]
        if win.kind == 'newpad' and win.h == tty_height - 1 and win.w ~= tty_width then
            for y = 0, win.h - 1 do table.insert(rows, fake_ncurses.row(win, y)) end
            break
        end
    end
    local text = table.concat(rows, '\n')
    T.ok(text:find('alice>psst', 1, true), 'theirs: ' .. text)
    T.ok(text:find('bob<back', 1, true), 'ours: ' .. text)
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

-- The rows of the main pad: as tall as the screen less the input line
local function main_rows()
    HUB.current.routes['ui.draw']()
    for i = #fake_ncurses.windows, 1, -1 do
        local win = fake_ncurses.windows[i]
        if win.kind == 'newpad' and win.h == tty_height - 1 and win.w ~= tty_width then
            local rows = {}
            for y = 0, win.h - 1 do rows[y] = fake_ncurses.row(win, y) end
            return rows
        end
    end
    error 'no main pad'
end

T.case('CLEAR FILTER keeps its place in the action bar, disabled with no filter', function()
    boot()
    local control = T.require 'hub.ui.control'
    local clicks = T.require 'hub.ui.clicks'
    control.set_view 'cliconn'
    local vs = control.view_state 'cliconn'
    -- where it is drawn, and whether a click there hits anything
    local function find()
        for y, row in pairs(main_rows()) do
            local x = row:find('CLEAR FILTER', 1, true)
            if x then return y, utf8.len(row, 1, x) end
        end
        error 'no CLEAR FILTER'
    end
    local y1, x1 = find()
    T.eq(clicks.hit(y1, x1, false), false, 'disabled: no click')
    vs.filter = 'x'
    local y2, x2 = find()
    T.eq({y2, x2}, {y1, x1}, 'in the same place')
    T.eq(clicks.hit(y2, x2, false), true, 'enabled')
    T.eq(vs.filter, nil, 'cleared by the click')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

-- The action bar, the main pad's last row, and its row number
local function action_bar()
    local rows = main_rows()
    return rows[#rows], #rows
end

-- Click the action bar's chip labeled text, shifted or not
local function bar_click(text, shifted)
    local row, y = action_bar()
    local x = row:find('[' .. text .. ']', 1, true)
    T.ok(x, 'a chip ' .. text .. ' in ' .. row)
    T.ok(T.require 'hub.ui.clicks'.hit(y, utf8.len(row, 1, x) --[[@as integer]], shifted or false), 'clicked ' .. text)
end

-- Click the user drawn as nick!user@host in the main pad
local function click_user(mask)
    for y, row in pairs(main_rows()) do
        local x = row:find(mask, 1, true)
        if x then
            T.ok(T.require 'hub.ui.clicks'.hit(y, utf8.len(row, 1, x) --[[@as integer]], false), 'clicked ' .. mask)
            return
        end
    end
    error('no user ' .. mask)
end

T.case('the action bar stages a K-Line from a click, sets it, and sends it', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local oper = T.require 'hub.features.oper'
    local settings = oper.get('test').settings
    c:recv ':a.example NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <acct> [g]'
    control.set_view 'cliconn'
    c:take()

    click_user 'n!u@h.example'
    T.eq(c:take(), {'TESTMASK u@192.0.2.1'}, 'staged and counted')
    T.eq(control.view_state('cliconn').highlight, 'n!u@h.example#g', 'the user highlighted')
    T.ok(action_bar():find('[KLINE ? n u@192.0.2.1]', 1, true), 'uncounted yet')

    -- each setting is a chip; shifted steps back
    bar_click '1d'
    T.eq(settings.duration, '3d', 'the next duration')
    bar_click('3d', true)
    T.eq(settings.duration, '1d', 'shifted, back')
    bar_click '='
    T.eq(settings.trust_uname, true, 'the username trusted')
    T.eq(c:take(), {'TESTMASK u@192.0.2.1'}, 'and the K-Line restaged, the same for an idented user')
    bar_click '~'
    c:take()
    bar_click 'spam   '
    T.eq(settings.reason, 2, 'the next reason')
    bar_click 'no tag '
    T.eq(settings.tag, 'tagged', 'a tag')
    bar_click '  '
    T.eq(settings.add_freeze, true, 'freezing')
    T.ok(action_bar():find('[KLINE ? n u@192.0.2.1 FREEZE acct]', 1, true), 'the account it freezes')
    bar_click 'REASON'
    T.eq(control.view_state('cliconn').show_reasons, 'org', 'the reason column shows the organization')

    bar_click 'TRACE'
    T.eq(c:take(), {'MASKTRACE u@192.0.2.1'}, 'who it would hit')
    bar_click 'KLINE ? n u@192.0.2.1 FREEZE acct'
    T.eq(c:take(), {'KLINE 1440 u@192.0.2.1 :Abuse|ticket %tagged', 'NS FREEZE acct ON %tagged'}, 'sent')
    T.eq(oper.get('test').staged, nil, 'nothing staged')
    T.eq(action_bar():find('KLINE', 1, true), nil, 'and nothing to send')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

-- Whether the action bar has a chip starting with text, and it takes a click
local function bar_enabled(text)
    local row, y = action_bar()
    local x = row:find('[' .. text, 1, true)
    T.ok(x, 'a chip ' .. text .. ' in ' .. row)
    return T.require 'hub.ui.clicks'.hit(y, utf8.len(row, 1, x) --[[@as integer]], false)
end

T.case('while the network is down the action bar keeps a staged K-Line, but does not send or trace it', function()
    local c = boot()
    local oper = T.require 'hub.features.oper'
    c:recv ':a.example NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [g]'
    T.require 'hub.ui.control'.set_view 'cliconn'
    click_user 'n!u@h.example'
    c:finish 'reset'
    T.eq({bar_enabled 'KLINE ? n u@192.0.2.1', bar_enabled 'TRACE'}, {false, false}, 'shown, disabled')
    T.ok(oper.get('test').staged, 'still staged')
    bar_click 'CANCEL KLINE'
    T.eq(oper.get('test').staged, nil, 'and can be dropped')
end)

T.case('without operator status the action bar does not send or trace a staged K-Line', function()
    local c = boot()
    local oper = T.require 'hub.features.oper'
    T.require 'hub.ui.control'.set_view 'cliconn'
    oper.stage_kline('test', '*@192.0.2.0/24')
    c:recv ':srv 221 me +i'
    c:take()
    T.eq({bar_enabled 'KLINE ? * *@192.0.2.0/24', bar_enabled 'TRACE'}, {false, false}, 'shown, disabled')
    c:recv ':srv 221 me +o'
    c:take() -- TESTMASKs, sent on becoming one
    T.eq(bar_enabled 'TRACE', true, 'enabled once an operator')
    T.eq(c:take(), {'MASKTRACE *@192.0.2.0/24'}, 'traced')
    T.eq(bar_enabled 'KLINE ? * *@192.0.2.0/24', true, 'and so is sending')
end)

T.case('on OFTC hybrid the action bar has no TRACE to click', function()
    boot(nil, nil, 'oftc-hybrid')
    T.require 'hub.ui.control'.set_view 'cliconn'
    T.require 'hub.features.oper'.stage_kline('test', '*@192.0.2.0/24')
    T.eq(bar_enabled 'TRACE', false, 'disabled')
end)

T.case('the action bar cancels a K-Line, and shows no unban; a K-Lined user shows the ban', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local oper = T.require 'hub.features.oper'
    c:recv ':a.example NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [g]'
    control.set_view 'cliconn'
    click_user 'n!u@h.example'
    bar_click 'CANCEL KLINE'
    T.eq(oper.get('test').staged, nil, 'canceled')
    T.eq(control.view_state('cliconn').highlight, nil, 'and unhighlighted')

    -- a user K-Lined whose ban the store doesn't hold: TESTKLINE finds the
    -- K-Line, shown in its pane, where it is removed
    c:recv ':a.example NOTICE * :*** Notice -- Client exiting: n (u@h.example) [K-Lined] [192.0.2.1]'
    c:take()
    click_user 'n!u@h.example'
    T.eq(c:take(), {'TESTKLINE u@192.0.2.1'}, 'looked up')
    c:recv ':srv 725 me k 1440 *@192.0.2.0/24 :spam'
    local detail = HUB.state.ui.detail
    ---@diagnostic disable-next-line: need-check-nil a nil fails the test anyway
    T.eq({detail.kind, detail.data.entry.mask}, {'ban', '*@192.0.2.0/24'}, 'its pane')
    T.eq(oper.get('test').staged, nil, 'nothing staged')

    -- a user a ban in the store disconnected shows it, asking nothing
    local function notice(text) c:recv(':a.example NOTICE * :*** Notice -- ' .. text) end
    notice 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.2] [spam]'
    notice 'Client connecting: m (u@h2.example) [192.0.2.2] {users} <*> [g]'
    notice 'Disconnecting K-Lined user m[u@h2.example] (*@192.0.2.2)'
    notice 'Client exiting: m (u@h2.example) [K-Lined] [192.0.2.2]'
    c:take()
    control.close_detail()
    click_user 'm!u@h2.example'
    T.eq(c:take(), {}, 'nothing asked')
    local S = T.require 'hub.features.snotice.stores'.get 'test'
    T.ok(HUB.state.ui.detail.data.entry == T.require 'hub.lib.OrderedMap'.lookup(S.klines, 'kline *@192.0.2.2'),
        "the store's entry")
    control.set_view 'cliexit'
    control.close_detail()
    click_user 'm!u@h2.example'
    T.eq(HUB.state.ui.detail.data.entry.mask, '*@192.0.2.2', 'from cliexit too')
    control.close_detail()
    control.set_view 'cliconn'

    -- an unban is its ban pane's to show and send
    oper.stage_undline('test', '198.51.100.0/24')
    T.eq(action_bar():find('UNDLINE', 1, true), nil, 'not in the action bar')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

-- Whether a row of the main view, not its divider, has `text`
local function on_main(text)
    for _, row in pairs(main_rows()) do
        if not row:find('····', 1, true) and row:find(text, 1, true) then return true end
    end
    return false
end

T.case('cliconn: a heading over its columns, naming what the info column shows; clicks on what is drawn', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local clicks = T.require 'hub.ui.clicks'
    c:recv ':alpha.example NOTICE * :*** Notice -- Client connecting: alice (a@a.example) [192.0.2.1] {users} <*> [A]'
    c:recv ':beta.example NOTICE * :*** Notice -- Client connecting: bob (b@b.example) [198.51.100.1] {users} <*> [B]'
    control.set_view 'cliconn'
    local rows = main_rows()
    local function at(y, text)
        local x = rows[y]:find(text, 1, true)
        return x and utf8.len(rows[y], 1, x) - 1
    end
    local ya, yb
    for y, row in pairs(rows) do
        if row:find('alice!', 1, true) then ya = y end
        if row:find('bob!', 1, true) then yb = y end
    end
    T.ok(rows[0]:find('^Time +# User'), 'the heading first: ' .. rows[0])
    T.eq(at(ya, 'alice!'), at(0, 'User'), 'a mask under User')
    T.eq(at(ya, '192.0.2.1'), at(0, 'Reason, organization or address'), 'an address under the info heading')
    T.eq(at(ya, 'al '), at(0, 'Srv'), 'the alias under Srv')

    bar_click 'REASON'
    rows = main_rows()
    T.eq(at(0, 'Organization or address'), at(ya, '192.0.2.1'), 'the heading follows the chip')

    -- the mask clicks over its cells, not the padding after it
    local mask_end = at(ya, 'alice!') + utf8.len 'alice!a@a.example'
    T.eq(clicks.hit(ya, mask_end + 2, false), false, 'the padding takes no click')
    T.eq(clicks.hit(ya, at(ya, 'al '), false), true, 'the server does')
    T.eq(control.view_state 'cliconn'.server_filter, 'alpha.example', 'and shows only its entries')
    T.ok(on_main 'alice!' and not on_main 'bob!', 'only alpha')
    T.ok(yb, 'bob was shown before')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('cliconn on a terminal too short for its heading leaves it out, and keeps the bar off its rows', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv ':alpha.example NOTICE * :*** Notice -- Client connecting: alice (a@a.example) [192.0.2.1] {users} <*> [A]'
    control.set_view 'cliconn'
    local height = tty_height
    local ok, err = pcall(function()
        -- two rows: the stream's one, its divider, then the bar on its own
        rawset(_G, 'tty_height', 3)
        HUB.current.routes['ui.entry']('on_resize')
        local rows = main_rows()
        T.ok(not rows[0]:find('Time', 1, true), 'no heading')
        T.ok(rows[1]:find('[REASON]', 1, true) and not rows[1]:find('····', 1, true), 'the bar not drawn over a row')
        -- three: an entry and the divider, then the bar
        rawset(_G, 'tty_height', 4)
        HUB.current.routes['ui.entry']('on_resize')
        rows = main_rows()
        T.ok((rows[0] .. rows[1]):find('alice!', 1, true), 'an entry shown')
        T.ok(not rows[0]:find('Time', 1, true), 'still no heading')
    end)
    rawset(_G, 'tty_height', height)
    HUB.current.routes['ui.entry']('on_resize')
    assert(ok, err)
    T.ok(main_rows()[0]:find('^Time'), 'the heading back with room for it')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('/prefilter keeps a query for cliconn and cliexit, and a mark shows its own', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    T.command "addwatch 'alice'"
    c:recv ':a.example NOTICE * :*** Notice -- Client connecting: alice (a@a.example) [192.0.2.1] {users} <*> [A]'
    c:recv ':a.example NOTICE * :*** Notice -- Client connecting: bob (b@b.example) [198.51.100.1] {users} <*> [B]'
    control.set_view 'cliconn'
    T.ok(on_main 'alice!' and on_main 'bob!', 'both shown')

    T.command 'prefilter ip 192.0.2.0/24'
    T.eq(control.view_state('cliconn').prefilter, 'ip 192.0.2.0/24', 'kept')
    T.ok(on_main 'alice!' and not on_main 'bob!', 'only what it matches')
    T.command 'prefilter'
    T.eq(control.view_state('cliconn').prefilter, nil, 'none clears it')

    -- from another view, cliconn's; from cliexit, its own
    control.set_view 'console'
    T.command "prefilter nick 'bob'"
    T.eq(control.view_state('cliconn').prefilter, "nick 'bob'", "from elsewhere, cliconn's")
    control.set_view 'cliexit'
    T.command "prefilter nick 'alice'"
    T.eq(control.view_state('cliexit').prefilter, "nick 'alice'", "cliexit's own")
    T.command 'prefilter nick'
    T.eq(control.view_state('cliexit').prefilter, "nick 'alice'", 'a query that does not parse is refused')
    T.eq(#T.log_lines 'error', 1, 'and says so')
    T.ok(T.log_lines 'error'[1]:find('^/prefilter: got '), T.log_lines 'error'[1])
    T.eq(T.require 'hub.runtime.log'.errors().total, 0, 'a failure, not an error')

    -- a click on a mark shows only the entries with it
    control.set_view 'cliconn'
    T.command 'prefilter'
    for y, row in pairs(main_rows()) do
        local x = row:find('◆', 1, true)
        if x then
            T.ok(T.require 'hub.ui.clicks'.hit(y, utf8.len(row, 1, x) - 1, false), 'the mark clicked')
            break
        end
    end
    T.eq(control.view_state('cliconn').mark_filter, 'red', 'its mark')
    T.ok(on_main 'alice!' and not on_main 'bob!', 'only the marked')
end)

-- The divider's row of the main view
local function divider_row()
    for _, row in pairs(main_rows()) do
        if row:find('····', 1, true) then return row end
    end
end

T.case('the divider cuts a long hidden message short, by cells', function()
    local c = boot()
    local talk = T.require 'hub.ui.talk'
    local control = T.require 'hub.ui.control'
    c:recv ':me!u@h JOIN #a'
    c:recv ':alice!a@h JOIN #a'
    c:recv(':alice!a@h QUIT :' .. string.rep('é', 300))
    talk.set_target('test', '#a')
    control.set_view 'buffer'
    local row = divider_row()
    T.ok(row:find('alice quit ' .. string.rep('é', 100) .. '… +1 ··', 1, true),
        'cut at 100 cells')
end)

T.case('the divider tells a hidden message while it would be on screen were it shown', function()
    local c = boot()
    local talk = T.require 'hub.ui.talk'
    local control = T.require 'hub.ui.control'
    c:recv ':me!u@h JOIN #a'
    c:recv ':alice!a@h JOIN #a'
    talk.set_target('test', '#a')
    control.set_view 'buffer'
    T.ok(on_main 'join u@h' and divider_row():find('alice join', 1, true), 'told')
    -- our join, just before it, scrolls off as more are shown
    local lines = 0
    repeat
        lines = lines + 1
        c:recv(':bob!b@h PRIVMSG #a :line ' .. lines)
        local told = divider_row():find('alice join', 1, true) ~= nil
        T.eq(told, on_main 'join u@h', 'told while the shown message before it is on screen')
    until not told or lines > 100
    T.ok(lines > 1 and lines <= 100, 'gone after a screenful')
end)

T.case('the divider says what a hidden message would in its row', function()
    boot({}, {})
    local line = T.require 'hub.ui.message_line'
    for _, case in ipairs {
        {':a!u@h PRIVMSG #c :\x02bold\x02 text', nil, 'bold text'},
        {':a!u@h PRIVMSG #c :\x01ACTION waves\x01', nil, 'waves'},
        {':a!u@h WALLOPS :to all', nil, 'to all'},
        {':a!u@h JOIN #c', 'join', 'u@h'},
        {':a!u@h JOIN #c acct :\x0304Real', 'join', 'u@h a:acct r:Real'},
        {':a!u@h JOIN #c * :Real', 'join', 'u@h r:Real'},
        {':a!u@h KICK #c bob :bye', 'kick', 'bob: bye'},
        {':a!u@h ACCOUNT *', 'log-out', ''},
        {':srv 341 me bob #c', 'invited', 'bob'},
        {':srv 482 me #c :not an operator', 'refused', 'not an operator'},
        {':srv 443 me bob #c :is already on channel', 'refused', 'bob is already on channel'},
        {':srv 470 me #c ##c :Forwarding', 'forward', '#c → ##c'},
        {':srv 401 me bob :No such nick', 'refused', 'bob No such nick'},
        {':srv 301 me bob :gone', 'away', 'bob gone'},
    } do
        local msg = assert(snowcone.parse_irc(case[1])) --[[@as hub.Message]]
        msg.nick, msg.user, msg.host = msg.source:match '^([^!]*)!([^@]*)@(.*)$'
        local verb, rest = line.plain(msg)
        T.eq({verb = verb, rest = rest}, {verb = case[2], rest = case[3]}, case[1])
        -- and the row says the same
        local win = ncurses.newpad(2, 200)
        line.draw(win, msg)
        T.eq(fake_ncurses.row(win, 0):gsub(' +$', ''), ((verb and verb .. ' ' or '') .. rest):gsub(' +$', ''), 'its row')
    end
end)

T.case('hide rules leave messages out of the buffer view until M-h shows them there', function()
    local c = boot({}, {
        {buffer = '#audit', nick = 'OperServ', pattern = '^KLINE:EXPIRE:'},
        {buffer = '#small', command = 'JOIN', action = 'show'},
    })
    local chat = T.require 'hub.features.chat'
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #audit'
    c:recv ':me!u@h JOIN #small'
    c:recv ':OperServ!s@services PRIVMSG #audit :KLINE:EXPIRE: \x02*@192.0.2.1\x02'
    c:recv ':operserv!s@services PRIVMSG #audit :\x0304KLINE:EXPIRE:\x03 *@192.0.2.2'
    c:recv ':OperServ!s@services PRIVMSG #audit :KLINE:ADD: *@192.0.2.3'
    c:recv ':alice!a@h JOIN #audit'
    c:recv ':alice!a@h JOIN #small'
    T.eq(chat.buffer('test', '#audit').activity, 1, 'only the shown message counts')

    talk.set_target('test', '#audit')
    control.set_view 'buffer'
    T.ok(on_main 'KLINE:ADD:', 'a message no rule hides')
    T.ok(not on_main '192.0.2.1', 'hidden, bold in the text')
    T.ok(not on_main '192.0.2.2', 'hidden, the nick in any case and the text colored')
    T.ok(not on_main 'alice', 'a join, by the built-in rule')
    T.ok(on_main 'join', 'our own join is shown')
    T.ok(not status_bar():find('show', 1, true), 'no mode while hiding')
    T.ok(divider_row():find('^%d%d:%d%d:%d%d··········· alice join a@h ··'),
        'the divider tells the newest hidden, aligned as shown messages are')

    key('M-h')
    T.ok(on_main '192.0.2.1' and on_main 'alice', 'M-h shows them')
    T.ok(not divider_row():find('alice', 1, true), 'and the divider no longer tells it')
    T.ok(status_bar():find('show', 1, true), 'the mode reads show')

    -- each buffer keeps its own
    talk.set_target('test', '#small')
    T.ok(not status_bar():find('show', 1, true), 'another buffer hides')
    T.ok(on_main 'alice', "a show rule overrides the built-in one")
    talk.set_target('test', '#audit')
    T.ok(on_main '192.0.2.1', 'kept while switching')
    key('M-h')
    T.ok(not on_main '192.0.2.1', 'hidden again')

    -- only what is shown moves the view's divider
    local buffer = chat.buffer('test', '#audit')
    local function divider_at()
        local rows = main_rows()
        for y, row in pairs(rows) do
            if row:find('····', 1, true) then return y, #rows + 1 end
        end
    end
    local at, height = divider_at()
    c:recv ':bob!b@h JOIN #audit'
    c:recv ':OperServ!s@services PRIVMSG #audit :KLINE:EXPIRE: *@192.0.2.4'
    T.eq(divider_at(), at, 'hidden messages leave it')
    T.ok(divider_row():find('OperServ KLINE:EXPIRE: *@192.0.2.4 +2 ', 1, true),
        'the divider counts the others hidden since the newest shown')
    c:recv ':bob!b@h PRIVMSG #audit :hello'
    T.eq(divider_at(), (at + 1) % height, 'a shown one moves it')

    -- the detail pane names the rule
    local hidden
    for line in T.require 'hub.lib.OrderedMap'.each(buffer.lines) do
        local msg = line.msg
        if (msg[2] or ''):find '192.0.2.1' then hidden = msg end
    end
    control.open_detail('message', 'test', hidden)
    HUB.current.routes['ui.draw']()
    T.ok(has_row(rows_of(detail_pad()), 'hidden in #audit by networks.test.hide.1'), 'the rule named')

    -- bringing a hidden message into view shows the buffer's hidden ones
    control.view_state 'buffer'.reveal = hidden
    main_rows()
    T.ok(on_main '192.0.2.1', 'revealed')
    T.ok(status_bar():find('show', 1, true), 'and showing')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('a click on a reply inspects the message it answers, scrolled into view', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    c:recv '@msgid=parent :alice!a@h PRIVMSG #chan :the question'
    for i = 1, 60 do c:recv(':bob!b@h PRIVMSG #chan :filler ' .. i) end
    c:recv '@+reply=parent :carol!c@h PRIVMSG #chan :the answer'
    c:recv '@+reply=gone :carol!c@h PRIVMSG #chan :about something old'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    local vs = control.view_state 'buffer'

    -- the main pad: as tall as the screen less the input line
    local function screen()
        HUB.current.routes['ui.draw']()
        for i = #fake_ncurses.windows, 1, -1 do
            local win = fake_ncurses.windows[i]
            if win.kind == 'newpad' and win.h == tty_height - 1 and win.w ~= tty_width then
                local rows = {}
                for y = 0, win.h - 1 do rows[y] = fake_ncurses.row(win, y) end
                return rows
            end
        end
    end
    local function click_reply(text)
        local rows = screen()
        for y = 0, #rows do
            local at = rows[y]:find(text, 1, true)
            if at then
                local arrow = rows[y]:find('↩', 1, true)
                HUB.current.routes['ui.entry']('on_mouse', y, utf8.len(rows[y]:sub(1, arrow - 1)), false)
                return
            end
        end
        error('not shown: ' .. text)
    end
    local function shown(text)
        for _, row in pairs(screen()) do
            if row:find(text, 1, true) then return true end
        end
        return false
    end

    T.ok(not shown 'the question', 'the parent is off the screen')
    vs.filter = 'answer'
    click_reply 'the answer'
    -- the scroll is worked out on the next frame
    screen()
    T.eq(vs.filter, nil, 'the filter is cleared')
    T.ok(vs.scroll > 0, 'scrolled')
    local detail = control.detail()
    T.eq({detail and detail.kind, detail and detail.data[2]}, {'message', 'the question'}, 'inspected')
    T.ok(shown 'the question', 'the parent is on the screen')

    key('esc')
    T.eq(control.detail(), nil, 'Esc closes the pane')
    key('esc')
    T.eq(vs.scroll, 0, 'and then scrolls back')
    T.eq(T.log_lines 'error', {}, 'no errors')
    click_reply 'about something old'
    T.eq(T.log_lines 'error', {'the message replied to is not in this buffer'}, 'reported')
    T.eq({vs.scroll, control.detail()}, {0, nil}, 'not scrolled, nothing inspected')
end)

T.case('scrolled back, the shown buffer goes unseen until its newest messages are back in sight', function()
    local c = boot({{name = '#chan'}})
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #chan'
    for i = 1, 60 do c:recv(':bob!b@h PRIVMSG #chan :filler ' .. i) end
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    local vs = control.view_state 'buffer'
    local buffer = chat.buffer('test', '#chan')
    local function draw() HUB.current.routes['ui.draw']() end
    local function marked()
        local line = vs.unseen[buffer]
        return line and line.msg[2]
    end
    draw()
    T.eq(buffer.activity, 0, 'seen at the newest')

    key 'pageup'
    draw()
    c:recv ':bob!b@h PRIVMSG #chan :missed'
    c:recv ':bob!b@h PRIVMSG #chan :missed too'
    draw()
    T.eq(buffer.activity, 2, 'out of sight, so unseen')
    T.eq(chat.unseen 'test', 'activity', 'and its network')
    T.ok(marked() ~= 'missed', 'not marked yet')
    key 'end'
    draw()
    T.eq({vs.scroll, buffer.activity, marked()}, {0, 0, 'missed'}, 'seen, the first missed marked')

    -- its name among the unseen in the status bar goes to the newest
    key 'pageup'
    draw()
    c:recv ':bob!b@h PRIVMSG #chan :missed again'
    draw()
    local bar = tty_height - 1
    local cells = {}
    for x = 0, tty_width - 1 do
        local cell = (fake_ncurses.screen[bar] or {})[x]
        cells[x + 1] = cell and #cell[1] == 1 and cell[1] or ' '
    end
    local text = table.concat(cells)
    local _, first = text:find('#chan', 1, true)
    local at = text:find('#chan', first + 1, true)
    T.ok(at, 'listed among the unseen')
    HUB.current.routes['ui.entry']('on_mouse', bar, at - 1, false)
    draw()
    T.eq({vs.scroll, buffer.activity, marked()}, {0, 0, 'missed again'}, 'clicked')

    -- and so does every other way of choosing it
    for name, choose in pairs {
        ['M-a'] = function() key 'M-a' end,
        ['/talk'] = function() T.require 'hub.ui.cmdline'.execute 'talk #chan' end,
        ['the jump pane'] = function()
            key 'j'
            draw()
            key(vs.labels[buffer])
        end,
    } do
        key 'pageup'
        draw()
        c:recv(':bob!b@h PRIVMSG #chan :before ' .. name)
        draw()
        T.eq(buffer.activity, 1, name .. ': unseen')
        choose()
        draw()
        T.eq({vs.scroll, buffer.activity}, {0, 0}, name .. ' goes to the newest')
    end
end)

T.case('u scrolls to the message that made the buffer unseen', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    local vs = control.view_state 'buffer'
    local buffer = chat.buffer('test', '#chan')
    HUB.current.routes['ui.draw']()
    for i = 1, 60 do c:recv(':bob!b@h PRIVMSG #chan :old ' .. i) end
    HUB.current.routes['ui.draw']()
    key 'u'
    HUB.current.routes['ui.draw']()
    T.eq({vs.scroll, control.detail()}, {0, nil}, 'nothing marked, nothing done')

    control.set_view 'status'
    HUB.current.routes['ui.draw']()
    c:recv ':bob!b@h PRIVMSG #chan :first-new'
    for i = 1, 60 do c:recv(':bob!b@h PRIVMSG #chan :new ' .. i) end
    control.set_view 'buffer'
    T.ok(not on_main 'first-new', 'off the screen')
    T.eq({vs.scroll, buffer.activity}, {0, 0}, 'come to at the newest, seen')
    vs.filter = 'new 60'
    key 'u'
    T.ok(on_main 'first-new', 'on the screen')
    T.ok(vs.scroll > 0, 'scrolled')
    T.eq({vs.filter, control.detail()}, {}, 'the filter that hid it cleared, nothing inspected')
    key 'end'
    HUB.current.routes['ui.draw']()
    T.eq(vs.scroll, 0, 'End, back to the newest')
    key 'u'
    T.ok(on_main 'first-new', 'and there again: the mark stays')
    for i = 1, 60 do c:recv(':bob!b@h PRIVMSG #chan :later ' .. i .. ';') end
    T.ok(not on_main 'later 1;', 'come while scrolled back')
    key 'u'
    T.ok(on_main 'later 1;', 'the first of those')
end)

T.case('a message clicked stays in sight when the pane it opens takes its row', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    for i = 1, 60 do c:recv(':bob!b@h PRIVMSG #chan :filler ' .. i .. ';') end
    talk.set_target('test', '#chan')

    -- the screen row showing text, below the pane's rule when it is open
    local function row_of(text)
        HUB.current.routes['ui.draw']()
        for y = tty_height - 2, 0, -1 do
            local cells = {}
            for x = 0, tty_width - 1 do
                local cell = (fake_ncurses.screen[y] or {})[x]
                cells[x + 1] = cell and cell[1] or ' '
            end
            local row = table.concat(cells)
            if row:find('×', 1, true) then return nil end
            if row:find(text, 1, true) then return y end
        end
    end
    local function click(text)
        HUB.current.routes['ui.entry']('on_mouse', assert(row_of(text), text), 20, false)
        T.ok(control.detail().data[2]:find(text, 1, true), 'inspected ' .. text)
    end

    for _, view in ipairs {'buffer', 'console'} do
        control.set_view(view)
        local vs = control.view_state(view)
        local top
        for i = 60, 1, -1 do
            if not row_of('filler ' .. i .. ';') then break end
            top = 'filler ' .. i .. ';'
        end
        click 'filler 60;'
        T.ok(row_of 'filler 60;', view .. ': in sight')
        T.eq(vs.scroll, 0, view .. ': not scrolled for one the rows left show')
        key 'esc'
        click(top)
        T.ok(row_of(top), view .. ': the oldest shown still in sight')
        T.ok(vs.scroll > 0, view .. ': scrolled to')
        local scroll = vs.scroll
        click(top)
        T.ok(row_of(top), view .. ': clicked while scrolled')
        T.eq(vs.scroll, scroll, view .. ': where it was')
        key 'esc'
        key 'esc'
    end
end)

T.case('▸ marks mentions, and the message that made the buffer unseen when it came into sight', function()
    local c = boot({{name = '#chan', mention = {patterns = {'ping'}}}})
    HUB.state.config.mention = {patterns = {'^me:'}}
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv BATCH +h chathistory #chan'
    c:recv '@batch=h;msgid=h1;time=2026-01-01T00:00:00.000Z :alice!a@h PRIVMSG #chan :from-history'
    c:recv ':srv BATCH -h'
    c:recv ':alice!a@h PRIVMSG #chan :before'
    T.require 'hub.features.chat'.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :elsewhere'
    c:recv ':bob!b@h PRIVMSG me :me: called'
    control.set_view 'buffer'
    local chat = T.require 'hub.features.chat'
    T.ok(chat.buffer('test', 'bob').mention, 'a private message is a mention of its buffer')
    local history = chat.find(chat.buffer('test', '#chan'), 'h1')
    T.ok(history and history.msg.replayed, 'the history is in the buffer, as history')

    -- the messages the main pad shows that are marked, by their text
    local function marked(target)
        if target then talk.set_target('test', target) end
        HUB.current.routes['ui.draw']()
        for i = #fake_ncurses.windows, 1, -1 do
            local win = fake_ncurses.windows[i]
            if win.kind == 'newpad' and win.h == tty_height - 1 and win.w ~= tty_width then
                local list = {}
                for y = 0, win.h - 1 do
                    local row = fake_ncurses.row(win, y)
                    if row:sub(9, 11) == '▸' then table.insert(list, row:match '(%S+)%s*$') end
                end
                table.sort(list)
                return list
            end
        end
    end

    T.eq(marked '#chan', {'before'}, 'never seen: the message that made it unseen, not the history before it')
    T.eq(marked 'bob', {'called', 'elsewhere'}, 'the private message that made it unseen, and the one whose text matches')
    c:recv ':carol!c@h JOIN #chan'
    c:recv ':alice!a@h PRIVMSG #chan :first-new'
    c:recv ':alice!a@h PRIVMSG #chan :ping-second'
    T.eq(marked '#chan', {'first-new', 'ping-second'}, 'the first unseen, not the hidden JOIN before it, and the mention')
    c:recv ':alice!a@h PRIVMSG #chan :while-shown'
    c:recv ':alice!a@h PRIVMSG #chan :ping-shown'
    T.eq(marked(), {'first-new', 'ping-second', 'ping-shown'}, 'the mark stays while shown')
    marked 'bob'
    T.eq(marked '#chan', {'ping-second', 'ping-shown'}, 'switching back: all seen, mentions still marked')

    local tty = T.require 'hub.runtime.tty'
    tty.set_focus(false)
    c:recv ':alice!a@h PRIVMSG #chan :while-away'
    T.eq(marked(), {'ping-second', 'ping-shown'}, 'drawn unfocused: nothing seen, the mark unchanged')
    c:recv ':alice!a@h PRIVMSG #chan :later'
    tty.set_focus(true)
    T.eq(marked(), {'ping-second', 'ping-shown', 'while-away'}, 'focused again: the first that came meanwhile')

    local function away_and_back()
        control.set_view 'status'
        HUB.current.routes['ui.draw']()
        control.set_view 'buffer'
    end
    away_and_back()
    T.eq(marked(), {'ping-second', 'ping-shown', 'while-away'}, 'back with nothing new: the mark stays')
    control.set_view 'status'
    HUB.current.routes['ui.draw']()
    c:recv ':alice!a@h PRIVMSG #chan :in-another-view'
    control.set_view 'buffer'
    T.eq(marked(), {'in-another-view', 'ping-second', 'ping-shown'}, 'back from another view: the first that came meanwhile')
end)

T.case('our messages show whether the server confirmed them', function()
    boot()
    local draw = T.require 'hub.ui.draw'
    local function shown(receipt, delivery)
        local msg = {delivery = delivery} --[[@as any]]
        return (draw.outbound(msg, receipt))
    end
    T.eq({shown(), shown 'awaiting', shown 'received'},
        {'>>>', '>>>', '>>>'}, 'plain while awaiting and once received')
    T.eq({shown 'rejected', shown 'unknown'},
        {'refused >>>', 'unconfirmed >>>'}, 'marked otherwise')
    T.eq(shown('awaiting', {state = 'queued'}), 'queued >>>', 'the queue comes first')
end)

T.case('^C and signals quit, then shut down; nothing draws after', function()
    local c = boot()
    c:take()
    key('C-c')
    T.eq(HUB.quitting, true, '^C starts quitting')
    T.ok(c:take()[1]:find('^QUIT'), 'QUIT sent')
    T.eq(HUB.shut_down, nil, 'still waiting for the server')
    HUB.current.routes['ui.entry']('on_signal', 'SIGTERM')
    T.eq(HUB.shut_down, true, 'a second signal shuts down')
    T.eq(T.log_lines 'app'[#T.log_lines 'app'], 'received SIGTERM', 'logged')

    local drew = false
    HUB.current.routes['ui.draw'] = function() drew = true end
    T.require 'hub.runtime.dispatch'.dirty()
    T.require 'hub.runtime.dispatch'.flush()
    T.eq(drew, false, 'no drawing after shutdown')
end)

T.case('a staged K-Line turns the title red', function()
    boot()
    local statusbar = T.require 'hub.ui.statusbar'
    local oper = T.require 'hub.features.oper'
    T.eq(statusbar.title_color(), ncurses.COLOR_WHITE, 'white normally')
    oper.prepare_kline('test', 'n', '~u', 'h.example', '192.0.2.9')
    T.eq(statusbar.title_color(), ncurses.COLOR_RED, 'red with a K-Line staged')
    oper.cancel 'test'
    T.eq(statusbar.title_color(), ncurses.COLOR_WHITE, 'white once canceled')
    oper.stage_undline('test', '198.51.100.0/24')
    T.eq(statusbar.title_color(), ncurses.COLOR_WHITE, 'only K-Lines')
end)

T.case('the status bar shows our oper modes after the network and its marker', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    control.set_view 'console'
    T.ok(status_bar():find(' test o ', 1, true), 'o alone, in the empty marker column')

    c:recv ':me!u@h MODE me :+ph'
    T.ok(status_bar():find(' test hp ', 1, true), 'the ladder in order, o implied')
    c:recv ':me!u@h MODE me :+a'
    T.ok(status_bar():find(' test ahp ', 1, true), 'admin first')

    c:recv ':me!u@h JOIN #chan'
    c:recv ':alice!a@h PRIVMSG #chan :hello'
    T.ok(status_bar():find(' test+ahp ', 1, true), 'right up against the marker')

    c:recv ':me!u@h MODE me :-o'
    T.ok(status_bar():find(' test+ ', 1, true), 'nothing without o')

    c = boot(nil, nil, 'oftc-hybrid')
    control.set_view 'console'
    c:recv ':me!u@h MODE me :+Sph'
    T.ok(status_bar():find(' test S ', 1, true), "OFTC hybrid's ladder: a and S")
end)

T.case('a K-Line staged from another view shows cliconn, where it is sent', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local oper = T.require 'hub.features.oper'
    control.set_view 'console'
    cmdline.execute 'kline *@192.0.2.0/24'
    T.eq(HUB.state.ui.view, 'cliconn', '/kline shows cliconn')

    control.set_view 'bans'
    cmdline.execute 'kline *@192.0.2.0/24'
    T.eq(HUB.state.ui.view, 'cliconn', 'from bans, which has no action bar')

    control.set_view 'bans'
    oper.stage_undline('test', '198.51.100.0/24')
    T.eq(HUB.state.ui.view, 'bans', 'an unban, staged from its pane, shows nothing else')

    control.set_view 'console'
    cmdline.execute 'kline nick!u@h'
    T.eq(HUB.state.ui.view, 'console', 'nothing staged, nothing shown')
end)

-- Server notices of bans and kills, as solanum sends them
local function ban_notices(c)
    local function notice(text) c:recv(':a.example NOTICE * :*** Notice -- ' .. text) end
    notice 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [spam]'
    notice 'Disconnecting K-Lined user n1[~u@h1] (*@192.0.2.9)'
    notice 'Disconnecting K-Lined user n1[~u@h1] (*@192.0.2.9)'
    notice 'Disconnecting K-Lined user n2[~u@h2] (*@192.0.2.9)'
    notice 'op!o@staff/op{op} added global 4320 min. K-Line for [*@192.0.2.10] [bots]'
    for i = 1, 10 do notice('Disconnecting K-Lined user b' .. i .. '[~u@h] (*@192.0.2.10)') end
    notice 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.11] [botnet]'
    for i = 1, 51 do notice('Disconnecting K-Lined user z' .. i .. '[~u@h] (*@192.0.2.11)') end
    notice 'op!o@staff/op{longopername} added D-Line for [198.51.100.0/24] [x]'
    notice 'Received KILL message for v!u@h.example. From services.example Path: x!killer (go away)'
    notice 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.12] [gone]'
    notice 'op!o@staff/op{op} has removed the global K-Line for: [*@192.0.2.12]'
    notice 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.8] [old]'
    notice 'Temporary K-line for [*@192.0.2.8] expired'
    notice 'op!o@staff/op{op} added global 60 min. X-Line for [*bot*] [bots]'
    notice 'Rejecting X-Lined user b1[~b@h1] [192.0.2.1] (*bot*)'
    notice 'op!o@staff/op{op} added RESV for [#spam] [spam]'
    notice 'op!o@staff/op{op} has removed the RESV for: [#spam]'
    c:take()
end

-- The bans view's rows with text, in order, past the time column and
-- trailing spaces dropped; the header first
local function ban_rows()
    local all = main_rows()
    local rows = {(all[0]:gsub('%s+$', ''))}
    for y = 1, #all do
        local row = all[y]
        if row:find '%S' and not row:find('····', 1, true) then
            table.insert(rows, (row:sub(10):gsub('%s+$', '')))
        end
    end
    return rows
end

T.case('the bans view draws a row per ban, unban and kill, oldest first', function()
    local c = boot()
    ban_notices(c)
    T.require 'hub.ui.control'.set_view 'bans'
    T.eq(ban_rows(), {
        'Time     Operator     Kind    Duration  Mask                           Affected users and reason',
        'op           K-Line  1.0 h     *@192.0.2.9                    n1:2 n2 spam',
        'op           K-Line  3.0 d     *@192.0.2.10                   10 nicks 10 hits bots',
        'op           K-Line  1.0 h     *@192.0.2.11                   many affected botnet',
        'longopername D-Line  permanent 198.51.100.0/24                x',
        'services     kill              v                              go away',
        'op           K-Line  removed   *@192.0.2.12                   gone',
        'op           unkline           *@192.0.2.12',
        'op           K-Line  expired   *@192.0.2.8                    old',
        'op           X-Line  1.0 h     *bot*                          b1 bots',
        'op           RESV    removed   #spam                          spam',
        'op           unresv            #spam',
    }, 'the rows, and no action bar')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('the bans filter shows the entries it matches', function()
    local c = boot()
    ban_notices(c)
    local control = T.require 'hub.ui.control'
    control.set_view 'bans'
    control.set_filter('bans', '^kill$')
    T.eq(ban_rows(), {
        'Time     Operator     Kind    Duration  Mask                           Affected users and reason',
        'services     kill              v                              go away',
    }, 'the kill alone')
end)

T.case('q, w, e and r choose the kinds of entry the bans view shows', function()
    local c = boot()
    ban_notices(c)
    local control = T.require 'hub.ui.control'
    control.set_view 'bans'
    -- the mask column of each row
    local function masks()
        local xs = {}
        for i, row in ipairs(ban_rows()) do
            if i > 1 then table.insert(xs, (row:sub(32):match '^(%S+)')) end
        end
        return xs
    end

    key 'q'
    T.eq(masks(), {'*@192.0.2.9', '*@192.0.2.10', '*@192.0.2.11', '198.51.100.0/24', '*bot*'}, 'bans in force')
    T.ok(status_bar():find('in force', 1, true), 'its mode')
    key 'w'
    T.eq(masks(), {'*@192.0.2.12', '*@192.0.2.12', '*@192.0.2.8', '#spam', '#spam'}, 'ended bans and removals')
    key 'r'
    T.eq(masks(), {'v'}, 'kills')
    key 'e'
    T.eq(#masks(), 11, 'every kind')
    T.ok(not status_bar():find('kills', 1, true), 'no mode')

    -- with the filter, both
    key 'q'
    control.set_filter('bans', 'bots')
    T.eq(masks(), {'*@192.0.2.10', '*bot*'}, 'in force, and matching')
    key 'esc'
    T.eq(control.view_state 'bans'.kind_filter, nil, 'Esc clears it')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

-- Click the text in the main pad's rows, true when something took it
local function click_text(text)
    for y, row in pairs(main_rows()) do
        local x = row:find(text, 1, true)
        if x then
            return T.require 'hub.ui.clicks'.hit(y, utf8.len(row, 1, x) - 1, false)
        end
    end
    error('no ' .. text)
end

T.case("a click anywhere on a ban's row shows its entry in the pane", function()
    local c = boot()
    ban_notices(c)
    local control = T.require 'hub.ui.control'
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local S = T.require 'hub.features.snotice.stores'.get 'test'
    control.set_view 'bans'

    local function shown() return HUB.state.ui.detail and HUB.state.ui.detail.data.entry end
    for text, ban_key in pairs {
        ['*@192.0.2.9 '] = 'kline *@192.0.2.9',
        ['spam'] = 'kline *@192.0.2.9',
        ['198.51.100.0/24'] = 'dline 198.51.100.0/24',
        ['go away'] = 'kill v',
        -- a removal's row, the ban it removed
        ['unresv'] = 'resv #spam',
        ['unkline'] = 'kline *@192.0.2.12',
    } do
        control.close_detail()
        T.eq(click_text(text), true, 'a click on ' .. text)
        T.eq(HUB.state.ui.detail.kind, 'ban', 'the ban pane')
        T.ok(shown() == OrderedMap.lookup(S.klines, ban_key), 'its entry: ' .. ban_key)
    end

    -- the entry itself, not its ban_key's newest: a ban that ended keeps its own
    control.close_detail()
    T.eq(click_text 'expired', true, 'an expired K-Line')
    T.eq(shown().ended, 'expired', 'that one')

    -- a removal of a ban the store didn't have shows itself
    c:recv ':a.example NOTICE * :*** Notice -- op!o@staff/op{op} has removed the global K-Line for: [*@192.0.2.99]'
    control.close_detail()
    T.eq(click_text 'unkline           *@192.0.2.99', true, 'an unkline of an unknown ban')
    T.ok(shown() == OrderedMap.lookup(S.klines, 'unkline *@192.0.2.99'), 'the removal')
    T.eq(c:take(), {}, 'nothing sent')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

-- The runs in reverse video on the main pad's rows, but for chips
-- ([label]), as the action bar's are
local function main_reversed()
    HUB.current.routes['ui.draw']()
    for i = #fake_ncurses.windows, 1, -1 do
        local win = fake_ncurses.windows[i]
        if win.kind == 'newpad' and win.h == tty_height - 1 and win.w ~= tty_width then
            local runs = {}
            for y = 0, win.h - 1 do
                for _, run in ipairs(fake_ncurses.reversed(win, y)) do
                    run = run:match '^%s*(.-)%s*$'
                    if run ~= '' and not run:find '^%[.*%]$' then table.insert(runs, run) end
                end
            end
            return runs
        end
    end
    error 'no main pad'
end

T.case("a removal's row clicked is the one shown and stepped from, its ban in the pane", function()
    local c = boot()
    local function notice(text) c:recv(':a.example NOTICE * :*** Notice -- ' .. text) end
    for _, mask in ipairs {'*@192.0.2.50', '*@192.0.2.51'} do
        notice('alice!a@staff/alice{alice} added global 60 min. K-Line for [' .. mask .. '] [spam]')
        notice('bob!b@staff/bob{bob} has removed the global K-Line for: [' .. mask .. ']')
    end
    local control = T.require 'hub.ui.control'
    control.set_view 'bans'
    -- the removals alone: the K-Lines, alice's, are hidden
    control.set_filter('bans', 'bob')
    T.eq(click_text 'unkline           *@192.0.2.51', true, 'the newer unkline row')
    T.eq(HUB.state.ui.detail.data.entry.oper, 'alice', 'its K-Line in the pane')
    T.eq(main_reversed(), {'*@192.0.2.51'}, 'the row clicked drawn as shown')
    key '['
    local data = HUB.state.ui.detail.data
    T.eq({data.row.kind, data.row.mask}, {'removed', '*@192.0.2.50'}, 'stepped from it to the older unkline')
    T.eq({data.entry.kind, data.entry.mask}, {'kline', '*@192.0.2.50'}, 'and its K-Line in the pane')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('[ and ] step the ban pane through the rows shown, the shown one drawn as a button', function()
    local c = boot()
    ban_notices(c)
    local control = T.require 'hub.ui.control'
    control.set_view 'bans'
    -- the row shown, and the entry in the pane
    local function shown()
        local data = HUB.state.ui.detail and HUB.state.ui.detail.data
        local row = data and (data.row or data.entry)
        return row and row.kind .. ' ' .. row.mask
    end
    local function pane()
        local entry = HUB.state.ui.detail.data.entry
        return entry.kind .. ' ' .. entry.mask
    end

    key '['
    T.eq(shown(), 'removed #spam', 'the newest first')
    T.eq(pane(), 'resv #spam', 'a removal shows the ban it removed')
    T.eq(main_reversed(), {'#spam'}, 'its mask drawn as a button')
    key ']'
    T.eq(shown(), 'removed #spam', 'nothing after the newest')
    key '['
    T.eq(shown(), 'resv #spam', 'the one before')
    key '['
    T.eq(shown(), 'xline *bot*', 'and before that')
    T.eq(main_reversed(), {'*bot*'}, 'drawn as a button in its turn')
    key ']'
    T.eq(shown(), 'resv #spam', 'and back')

    -- only the rows the filter shows; from one it hides, [ starts at the newest
    control.set_filter('bans', '^kline$')
    key '['
    T.eq(shown(), 'kline *@192.0.2.8', 'the newest K-Line')
    key '['
    T.eq(shown(), 'kline *@192.0.2.12', 'the one before, past the removal between')
    T.eq(control.view_state('bans').scroll, 0, 'on screen: not scrolled')
    T.eq(c:take(), {}, 'nothing sent')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('[ scrolls the bans view to a row off screen', function()
    local c = boot()
    for i = 1, 60 do
        c:recv(':a.example NOTICE * :*** Notice -- op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.'
            .. i .. '] [r' .. i .. ']')
    end
    local control = T.require 'hub.ui.control'
    control.set_view 'bans'
    local S = T.require 'hub.features.snotice.stores'.get 'test'
    control.open_detail('ban', 'test', {entry = T.require 'hub.lib.OrderedMap'.lookup(S.klines, 'kline *@192.0.2.2')})
    main_rows()
    T.eq(main_reversed(), {}, 'off screen')
    key '['
    T.eq(HUB.state.ui.detail.data.entry.mask, '*@192.0.2.1', 'the one before')
    T.eq(main_reversed(), {'*@192.0.2.1'}, 'scrolled to')
    T.ok(control.view_state('bans').scroll > 0, 'scrolled')
end)

T.case("a ban's mask takes its cells, so the columns after it line up", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    -- é is two bytes in one cell
    c:recv ':a.example NOTICE * :*** Notice -- op!o@staff/op{op} added global 60 min. K-Line for [*@é.example] [wide]'
    c:recv ':a.example NOTICE * :*** Notice -- op!o@staff/op{op} added global 60 min. K-Line for [*@e.example] [narrow]'
    control.set_view 'bans'
    local function column(text)
        for _, row in pairs(main_rows()) do
            local x = row:find(text, 1, true)
            if x then return utf8.len(row, 1, x) - 1 end
        end
        error('no ' .. text)
    end
    T.eq(column 'wide', column 'narrow', 'the reason in the same column after either mask')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case("a ban's long mask and reason are cut to their cells", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local mask = '*@' .. string.rep('a', 40) .. '.example'
    local reason = string.rep('r', 2 * tty_width)
    c:recv(':a.example NOTICE * :*** Notice -- op!o@staff/op{op} added global 60 min. K-Line for ['
        .. mask .. '] [' .. reason .. ']')
    control.set_view 'bans'
    local row
    for _, r in pairs(main_rows()) do
        if r:find('*@aaa', 1, true) then row = r end
    end
    ---@diagnostic disable-next-line: need-check-nil
    local shown_mask = row:match '(%*@a+…)'
    T.eq(shown_mask and utf8.len(shown_mask), 30, 'the mask cut to its column')
    ---@diagnostic disable-next-line: need-check-nil
    T.eq(utf8.len(row), tty_width, 'the row as wide as the window')
    ---@diagnostic disable-next-line: need-check-nil
    T.ok(row:find('r…$'), 'the reason cut at its edge')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('the console hides OFTC hybrid server notices until M-h', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test', ircd = 'oftc-hybrid',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local c = fake.last()
    T.register(c)
    c:recv ':a.example NOTICE me :Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real Name]'
    c:recv ':bob!b@h PRIVMSG me :visible line'
    local control = T.require 'hub.ui.control'
    control.set_view 'console'
    local function shown()
        HUB.current.routes['ui.draw']()
        local rows = {}
        for _, win in ipairs(fake_ncurses.windows) do
            for y = 0, win.h - 1 do table.insert(rows, fake_ncurses.row(win, y)) end
        end
        return table.concat(rows, '\n')
    end
    local text = shown()
    T.ok(text:find('visible line', 1, true), 'other lines shown')
    T.ok(not text:find('Client connecting', 1, true), 'the notice hidden')
    key('M-h')
    T.ok(shown():find('Client connecting', 1, true), 'M-h shows it')
    key('M-h')
    T.ok(not shown():find('Client connecting', 1, true), 'and hides it again')
end)

T.case('the console shows a control in a command as its picture, not raw', function()
    local c = boot()
    -- the parser refuses such a command; the console guards itself anyway
    c.cb('MSG', {tags = {}, source = 'a.example', command = '\x1b[2J', 'x'}, true)
    local control = T.require 'hub.ui.control'
    control.set_view 'console'
    HUB.current.routes['ui.draw']()
    local rows = {}
    for _, win in ipairs(fake_ncurses.windows) do
        for y = 0, win.h - 1 do table.insert(rows, fake_ncurses.row(win, y)) end
    end
    local text = table.concat(rows, '\n')
    T.ok(text:find('␛[2J x', 1, true), 'the command as its picture, cut to four')
    T.ok(not text:find('\x1b', 1, true), 'no escape drawn')
end)

T.case('/client counts the stores and what their entries hold', function()
    local c = boot()
    c:recv ':bob!b@h PRIVMSG me :hi'
    c:recv ':a.example NOTICE * :*** Notice -- op!o@staff.example{op} added global 60 min. K-Line for [*@192.0.2.9] [spam]'
    c:recv ':a.example NOTICE * :*** Notice -- Disconnecting K-Lined user n[~u@192.0.2.9] (*@192.0.2.9)'
    T.require 'hub.ui.control'.set_view 'client'
    HUB.current.routes['ui.draw']()
    local text = table.concat(rows_of(document_pad()), '\n', 0, document_pad().y)
    T.ok(text:find('ban nicks', 1, true), 'ban nicks counted')
    T.ok(text:find('awaiting replies', 1, true), 'chat replies counted')
    T.eq(T.log_lines 'error', {}, 'drawn')

    -- a shelved network holds only what it started with, and isn't listed
    T.command 'shelve'
    c:finish()
    T.require 'hub.ui.control'.set_view 'client'
    -- typing and the clock report what we write to every network
    type_text '/client'
    T.require 'hub.runtime.bus'.emit('clock.tick', {now = T.require 'hub.runtime.clock'.now()})
    HUB.current.routes['ui.draw']()
    text = table.concat(rows_of(document_pad()), '\n', 0, document_pad().y)
    T.ok(text:find('status log', 1, true), 'the client row stays')
    T.ok(not text:find('\n  test ', 1, true), 'no rows for the shelved network')

    T.command "addwatch 'by hand'"
    HUB.current.routes['ui.draw']()
    text = table.concat(rows_of(document_pad()), '\n', 0, document_pad().y)
    T.ok(text:find('\n  test ', 1, true), 'until it holds more than at startup')
end)

T.case('a log row cut at the edge of the screen ends in ›', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    -- the text starts after the time, the mark, the sender and a space
    local room = tty_width - 26
    local function row(text)
        return ('x'):rep(room - #text) .. text
    end
    c:recv(':bob!b@h PRIVMSG #chan :' .. row 'FITS')
    c:recv(':bob!b@h PRIVMSG #chan :' .. row 'OVER' .. '!')
    c:recv(':bob!b@h PRIVMSG #chan :' .. ('x'):rep(room % 2 + 1) .. ('漢'):rep(room // 2)) -- one cell over
    -- the characters in the screen's last column, but for blanks, the
    -- divider's and the second cells of wide ones
    local function edge()
        HUB.current.routes['ui.draw']()
        local list = {}
        for y = 0, tty_height - 2 do
            local cell = (fake_ncurses.screen[y] or {})[tty_width - 1]
            if cell and not ('·↓ '):find(cell[1], 1, true) then table.insert(list, cell[1]) end
        end
        return list
    end
    T.eq(edge(), {'S', '›', '›'}, 'one that just fits is whole')
    T.ok(on_main 'OVE›!', 'over the last cell shown only')

    -- scrolled, the edge is further right
    local vs = control.view_state 'buffer'
    vs.hscroll = 1
    T.eq(edge(), {'!'}, 'the end in sight: no mark')
    -- out of range, as after the terminal widens
    vs.hscroll = 10000
    T.eq(edge(), {}, 'nothing past the pad')
    T.eq(vs.hscroll, 550 - tty_width, 'and in range again')
    vs.hscroll = 0

    HUB.state.config.ui = {theme = 'classic'}
    T.eq(edge(), {'S', '›', '›'}, 'on the classic theme')
    HUB.current.routes['ui.draw']()
    for y = 0, tty_height - 2 do
        local cell = (fake_ncurses.screen[y] or {})[tty_width - 1]
        if cell and cell[1] == '›' then T.eq(cell[2], ncurses.COLOR_YELLOW, 'in yellow') end
    end
end)

T.case('a log scrolls right only while a row shown is cut, and never by itself', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    local vs = control.view_state 'buffer'
    local function press(k)
        HUB.current.routes['ui.draw']()
        key(k)
        HUB.current.routes['ui.draw']()
        return vs.hscroll
    end
    local unit = tty_width - 26
    c:recv ':bob!b@h PRIVMSG #chan :short'
    T.eq(press 'right', 0, 'nothing to the right')

    c:recv(':bob!b@h PRIVMSG #chan :' .. ('x'):rep(unit) .. 'TAIL')
    T.eq(press 'right', unit, 'to the rest')
    T.ok(on_main 'TAIL', 'which is shown')
    T.eq(press 'right', unit, 'and no further')

    -- the long row leaves the screen
    for i = 1, 60 do c:recv(':bob!b@h PRIVMSG #chan :filler ' .. i) end
    HUB.current.routes['ui.draw']()
    T.ok(not on_main 'TAIL', 'gone')
    T.eq(vs.hscroll, unit, 'it stays')
    T.eq(press 'right', unit, 'still nothing to the right')
    T.eq(press 'pageup', unit, 'nor does scrolling back move it')
    T.eq(press 'left', 0, 'back')
end)

T.case('cliconn marks what is cut around its log, and no row for the space it ends in', function()
    boot()
    local control = T.require 'hub.ui.control'
    local width = tty_width
    T.cleanup(function()
        tty_width = width
        HUB.current.routes['ui.entry'] 'on_resize'
    end)
    local function resize(cols)
        tty_width = cols
        HUB.current.routes['ui.entry'] 'on_resize'
        HUB.current.routes['ui.draw']()
    end
    local function last_cell(y)
        local cell = (fake_ncurses.screen[y] or {})[tty_width - 1]
        return cell and cell[1]
    end
    control.set_view 'cliconn'
    local vs = control.view_state 'cliconn'
    vs.filter = 'matches nothing'
    resize(40)
    T.eq({last_cell(0), last_cell(tty_height - 2)}, {'›', '›'}, 'the heading and the action bar')
    key 'right'
    T.ok(vs.hscroll > 0, 'so Right shows the rest, with no entry')
    vs.hscroll = 0
    vs.filter = nil

    -- an entry that ends in its server's name
    local S = T.require 'hub.features.snotice.stores'.get 'test'
    T.require 'hub.lib.OrderedMap'.insert(S.users, 'x', {
        nick = 'n', user = 'u', host = 'h', ip = '192.0.2.1', server = 'xyz.example',
        mask = 'n!u@h', epoch = 0, timestamp = 0, count = 1,
    })
    resize(200)
    local y, x
    for row = 1, tty_height - 3 do
        local cells = {}
        for col = 0, tty_width - 1 do
            local cell = (fake_ncurses.screen[row] or {})[col]
            cells[col + 1] = cell and #cell[1] == 1 and cell[1] or ' '
        end
        local at = table.concat(cells):find('xyz', 1, true)
        if at then y, x = row, at - 1 end
    end
    T.ok(y, 'the entry is shown')
    resize(x + 3)
    T.eq(last_cell(y), 'z', 'whole')
    resize(x + 2)
    T.eq(last_cell(y), '›', 'cut')
end)

T.case('clicks follow a view scrolled sideways', function()
    boot()
    local control = T.require 'hub.ui.control'
    control.set_view 'console'
    -- a sender's button is columns 8-24, after the time
    control.view_state 'console'.hscroll = 10
    HUB.current.routes['ui.draw']()
    for y = 0, tty_height - 2 do
        HUB.current.routes['ui.entry']('on_mouse', y, 5, false)
        if control.detail() then break end
    end
    T.eq(control.detail() and control.detail().kind, 'message', 'clicked where it is shown')
end)

-- The italic runs of a window's rows, trimmed, in order
local function italics_of(win)
    local runs = {}
    for y = 0, win.y do
        for _, run in ipairs(fake_ncurses.italics(win, y)) do
            run = run:match '^%s*(.-)%s*$'
            if run ~= '' then table.insert(runs, run) end
        end
    end
    return runs
end

T.case('nicks known to be away are in italics: members and a private target', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    c:recv ':srv CAP me ACK :away-notify'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :me alice bob'
    c:recv ':srv 301 me alice :lunch'
    c:recv ':carol!c@h JOIN #chan'
    c:recv ':carol!c@h AWAY :out'
    c:recv ':srv 306 me :You have been marked as being away'
    c:take()
    talk.set_target('test', '#chan')

    cmdline.execute 'chaninfo'
    c:take()
    HUB.current.routes['ui.draw']()
    T.eq(italics_of(detail_pad()), {'me', 'alice', 'carol', 'me'}, 'us, then the away members')

    talk.set_target('test', 'carol')
    control.set_view 'buffer'
    T.ok(status_bar():find('carol', 1, true), 'carol named')
    local bar
    for i = #fake_ncurses.windows, 1, -1 do
        local win = fake_ncurses.windows[i]
        if win.kind == 'newwin' and win.h == 1 and win.w == tty_width then bar = win break end
    end
    T.eq(italics_of(bar), {'carol'}, 'a private target')
    c:recv ':carol!c@h AWAY'
    status_bar()
    T.eq(italics_of(bar), {}, 'back')
end)

T.case('every built-in command has a group, and a usage when it takes arguments', function()
    boot()
    local problems = {}
    for name, cmd in pairs(HUB.current.commands) do
        if not cmd.group then table.insert(problems, name .. ': no group') end
        if cmd.spec ~= '' and not cmd.usage then table.insert(problems, name .. ': no usage') end
    end
    table.sort(problems)
    T.eq(problems, {}, 'complete')
end)

T.case('/help lists views as a row, then commands by group, and searches', function()
    boot()
    local control = T.require 'hub.ui.control'
    control.set_view 'help'
    local function text()
        HUB.current.routes['ui.draw']()
        return table.concat(rows_of(document_pad()), '\n', 0, document_pad().y)
    end

    local t = text()
    local headings = {}
    for line in t:gmatch '[^\n]+' do
        if line:match '^%u' then table.insert(headings, line) end
    end
    T.eq(headings, {'Views', 'Client', 'Connection', 'Queries', 'Chat', 'Server notices', 'Operator',
        'Server admin', 'Topology', 'Services keys'}, 'groups in order')
    T.ok(t:find('/whowas nick [count]', 1, true), 'usage, not the parser spec')
    T.ok(not t:find('$g', 1, true), 'no specs')
    T.ok(t:find('/addwatch', 1, true) < t:find('/delwatch', 1, true)
        and t:find('/delwatch', 1, true) < t:find('/kline', 1, true), 'related commands together')

    -- a view's name shows it
    local rows = rows_of(document_pad())
    for y = 0, #rows do
        local x = rows[y]:find('/status', 1, true)
        if x and rows[y]:match '^  /' and not rows[y]:find 'Show' then
            HUB.current.routes['ui.entry']('on_mouse', y, x, false)
            break
        end
    end
    T.eq(HUB.state.ui.view, 'status', 'clicked')

    -- C-s searches names, usage and help
    control.set_view 'help'
    key('C-s')
    type_text 'watch'
    t = text()
    T.ok(t:find('/addwatch', 1, true) and t:find('/delwatch', 1, true), 'matches')
    T.ok(t:find('Views', 1, true) and t:find('/watches', 1, true), 'and the watches view')
    T.ok(not t:find('/oper', 1, true) and not t:find('/netcount', 1, true), 'nothing else')
    type_text 'zzz'
    T.ok(text():find('No command matches', 1, true), 'none')
    key('esc')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('IRC and RGB colors become the nearest the terminal has', function()
    boot()
    local colors = T.require 'hub.ui.colors'
    local DIRECT = 1 << 24
    T.eq(colors.irc(99, 256), -1, '99 is the default')
    T.eq(colors.irc(4, 256), 9, 'red on the palette')
    T.eq(colors.irc(8, 16), 11, 'yellow, not white')
    T.eq(colors.irc(9, 8), 2, 'light green as green on 8 colors')
    T.eq(colors.irc(52, 256), 196, '16-98 by the xterm table')
    T.eq(colors.irc(52, 16), 9, '16-98 the nearest of 16')
    T.eq(colors.irc(52, 8), 1, '16-98 the nearest of 8')
    T.eq(colors.irc(52, DIRECT), 0xff0000, '16-98 as RGB')
    T.eq(colors.irc(2, DIRECT), 4, '0-7 of the palette with direct color')
    T.eq(colors.irc(12, DIRECT), 0x5c5cff, 'the bright half as RGB')
    T.eq(colors.rgb(0xff8700, 256), 208, 'the cube')
    T.eq(colors.rgb(0x808080, 256), 244, 'the gray ramp')
    T.eq(colors.rgb(0x0000ff, DIRECT), 0x0001ff, 'clear of palette indices')
end)

T.case('IRC formatting: colors, hex colors, and marks for what cannot be drawn', function()
    boot()
    local addircstr = T.require 'hub.ui.irc_formatting'
    local calls
    rawset(ncurses, 'colorset', function(fore, back) table.insert(calls, fore .. ',' .. back) end)
    local function drawn(str)
        calls = {}
        local win = ncurses.newwin(1, 80)
        addircstr(win, str)
        return fake_ncurses.row(win, 0), table.concat(calls, ' ')
    end
    local function eq(str, text, sets, what)
        local t, c = drawn(str)
        T.eq(t, text, what .. ': text')
        T.eq(c, sets, what .. ': colors')
    end
    eq('\x0304,12a\x0352b\x03c', 'abc', '9,12 196,12 -1,-1', 'the background stays until ^C')
    eq('\x0304,x', ',x', '9,-1', 'a comma with no color after it')
    eq('\x04FF8700a\x04ff0000,0000FFb', 'ab', '208,-1 196,21', 'hex colors')
    eq('\x04FFc', 'FFc', '-1,-1', 'a short hex color resets')
    eq('\x0303,03s', 's', '2,2', 'a spoiler stays hidden')
    rawset(ncurses, 'COLORS', 8)
    eq('\x0309,03x', 'x', '2,-1', 'colors that merge show on the default')
    rawset(ncurses, 'COLORS', nil)
    rawset(ncurses, 'colorset', nil)
end)

T.case('monospace and strikethrough show as marks, unlike typed ones', function()
    boot()
    local addircstr = T.require 'hub.ui.irc_formatting'
    local theme = T.require 'hub.ui.theme'
    local win
    local function eq(str, text, what)
        win = ncurses.newwin(1, 80)
        addircstr(win, str)
        T.eq(fake_ncurses.row(win, 0), text, what)
    end
    -- the text color, background and attributes of the cell at column x
    local function cell(x)
        local style = win.style[0][x + 1]
        return style[1], style[2], fake_ncurses.has(style[3], 'dim')
    end
    local function check()
        eq('a \x11m\x11 b', 'a `m` b', 'monospace')
        eq('\x1es\x1e', '~s~', 'strikethrough')
        eq('\x11\x1eb\x0fa', '`~b~`a', 'both, closed by ^O')
        eq('\x11a\x1eb\x11c\x1e', '`a~b`c~', 'overlapping')
        eq('\x11m', '`m`', 'closed by the end')
        eq('\x11\x1eb', '`~b~`', 'the last opened first')
        eq('\x1e\x11b', '~`b`~', 'whichever that is')
        eq('\x1e\x11b\x0fa', '~`b`~a', 'and by ^O')
        eq('\x11a\x1eb\x11c', '`a~b`c~', 'only what is still open')
    end

    local modern = theme.modern
    ---@diagnostic disable-next-line: duplicate-set-field
    theme.modern = function() return false end
    check()
    eq('`\x0304\x11m', '``m`', 'one typed, one a mark')
    T.eq({cell(0)}, {-1, -1, false}, 'the typed one as text')
    T.eq({cell(1)}, {9, -1, true}, 'the mark dim on the classic theme')
    T.eq({cell(2)}, {9, -1, false}, 'and the text not')

    ---@diagnostic disable-next-line: duplicate-set-field
    theme.modern = function() return true end
    check()
    local muted = theme.text 'muted'
    eq('\x0304,12\x11m', '`m`', 'on a background')
    T.eq({cell(0)}, {muted, 12, false}, 'muted on the modern theme')
    T.eq({cell(1)}, {9, 12, false}, 'and the text in its own color')
    T.eq({cell(2)}, {muted, 12, false}, 'the last mark too')
    theme.modern = modern
end)

T.case('a forwarded JOIN shows the buffer forwarded to', function()
    local c = boot()
    local talk = T.require 'hub.ui.talk'
    c:take()
    T.require 'hub.ui.cmdline'.execute 'talk #angularjs'
    T.eq(c:take(), {'JOIN #angularjs'}, 'joins')
    c:recv ':srv 470 me #angularjs #angular :Forwarding to another channel'
    c:recv ':me!u@h JOIN #angular'
    T.eq(talk.target 'test', '#angular', 'followed')
    HUB.current.routes['ui.draw']()
    T.eq(T.log_lines 'error', {}, 'drawn')
    key('M-s')
    T.eq(talk.target 'test', '#angularjs', 'M-s goes back')
    HUB.current.routes['ui.draw']()
end)

T.case('connload colors versions from green, the newest, to red, the oldest', function()
    local c = boot()
    for _, server in ipairs {'a.example', 'b.example', 'c.example', 'd.example'} do
        c:recv(':' .. server .. ' NOTICE * :*** Notice -- Client connecting: n (~u@h.example) [198.18.0.1] {?} <*> [n]', false)
    end
    -- by number, 1.10 is newer than 1.9; d shares b's version
    c:recv ':a.example 351 me solanum-1.0(1.9) a.example :x'
    c:recv ':b.example 351 me solanum-1.0(1.10) b.example :x'
    c:recv ':c.example 351 me solanum-1.0(1.9.1) c.example :x'
    c:recv ':d.example 351 me solanum-1.0(1.10) d.example :x'
    -- services age apart from the ircd: alone, the newest of their kind
    c:recv(':services. NOTICE * :*** Notice -- Client connecting: n (~u@h.example) [198.18.0.1] {?} <*> [n]', false)
    c:recv ':services. 351 me atheme-7.3.0-rc2 services. :x'
    HUB.current.routes['app.tick']()

    local control = T.require 'hub.ui.control'
    control.set_view 'connload'
    control.view_state('connload').sorts = {connload = {column = 12, descending = false}}
    local calls = {}
    rawset(ncurses, 'colorset', function(fore) table.insert(calls, fore) end)
    HUB.current.routes['ui.draw']()
    rawset(ncurses, 'colorset', nil)
    local gradient = {}
    for _, fore in ipairs(calls) do
        if fore == 196 or fore == 226 or fore == 46 then table.insert(gradient, fore) end
    end
    T.eq(gradient, {196, 226, 46, 46, 46}, 'red, yellow, then green for both of the newest and services')
    T.eq(T.log_lines 'error', {}, 'no drawing errors')
end)

-- The row of the document pad with text, its number and the column the
-- text starts at
local function document_find(text)
    HUB.current.routes['ui.draw']()
    local rows = rows_of(document_pad())
    for y = 0, #rows do
        local x = rows[y] and rows[y]:find(text, 1, true)
        if x then return y, utf8.len(rows[y], 1, x) - 1, rows[y] end
    end
end

local function click(y, x)
    HUB.current.routes['ui.entry']('on_mouse', y, x, false)
end

T.case('connload: a server a row, sorted by the heading clicked, its name opening its pane', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local function connect(server)
        c:recv(':' .. server .. ' NOTICE * :*** Notice -- Client connecting: n (~u@h.example) [198.18.0.1] {?} <*> [n]', false)
    end
    connect 'beta.example'
    connect 'beta.example'
    connect 'alpha.example'
    c:recv ':alpha.example 351 me solanum-1.0(1.9) alpha.example :x'
    HUB.current.routes['app.tick']()
    control.set_view 'connload'

    local function find(text)
        local rows = rows_of(document_pad())
        for y = 0, #rows do
            local x = rows[y] and rows[y]:find(text, 1, true)
            if x then return y, utf8.len(rows[y], 1, x) - 1 end
        end
    end
    local function order()
        HUB.current.routes['ui.draw']()
        local ya, yb, yh = find 'alpha ', find 'beta ', find 'hub '
        T.ok(ya and yb and yh, 'every server')
        local list = {{'alpha', ya}, {'beta', yb}, {'hub', yh}}
        table.sort(list, function(p, q) return p[2] < q[2] end)
        return {list[1][1], list[2][1], list[3][1]}
    end

    local yh = document_find 'Server▲'
    T.ok(yh, 'sorted by name, marked')
    T.ok(document_find 'Connections in the last minute', 'what the graph counts')
    T.eq(order(), {'alpha', 'beta', 'hub'}, 'by name')
    local _, rx = find 'Region'
    T.eq(select(2, find 'EU '), rx, 'a region under its heading')
    local _, vx = find 'Version'
    T.eq(select(2, find ' 1.9 ')+1, vx, 'a version under its heading')

    local y1, x1 = find '1m'
    click(y1, x1)
    T.ok(document_find '1m▲', 'sorted by the last minute')
    T.eq(order(), {'hub', 'alpha', 'beta'}, 'fewest first')
    click(y1, x1)
    T.ok(document_find '1m▼' and not document_find 'Server▲', 'reversed, the name unmarked')
    T.eq(order(), {'beta', 'alpha', 'hub'}, 'most first')
    click(y1, x1)
    T.ok(document_find 'Server▲' and not document_find '1m▼', 'a third click goes back to the name')
    T.eq(order(), {'alpha', 'beta', 'hub'}, 'by name again')

    -- one without a version comes last either way, those alike by name
    local yv
    yv, vx = document_find 'Version'
    click(yv, vx)
    T.ok(document_find 'Version▲', 'sorted by version')
    T.eq(order(), {'alpha', 'beta', 'hub'}, 'the one with a version first')
    click(yv, vx)
    T.ok(document_find 'Version▼', 'reversed')
    T.eq(order(), {'alpha', 'beta', 'hub'}, 'and still first')
    local gy, gx = document_find 'Connections in the last minute'
    click(gy, gx)
    T.ok(document_find 'Version▼', 'the graph takes no click')

    local yb = find 'beta '
    click(yb, 0)
    local detail = control.detail()
    T.eq({detail and detail.kind, detail and detail.data.name}, {'server', 'beta.example'}, 'its pane')

    control.set_filter('connload', 'US')
    T.ok(document_find 'beta ' and not document_find 'alpha ', 'the filter matches a region')
    control.set_filter('connload', 'nothing')
    T.ok(document_find 'Nothing matches the filter' and not document_find 'No server has reported',
        'none matched, which the filter is why')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('connload is wide: its rows never wrap, and Left and Right scroll them, the heading too', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv(':alpha.example NOTICE * :*** Notice -- Client connecting: n (~u@h.example) [198.18.0.1] {?} <*> [n]', false)
    c:recv ':alpha.example 351 me solanum-1.0(1.9) alpha.example :x'
    HUB.current.routes['app.tick']()
    local width = tty_width
    rawset(_G, 'tty_width', 80)
    local ok, err = pcall(function()
        HUB.current.routes['ui.entry']('on_resize')
        control.set_view 'connload'
        local y, _, row = document_find 'alpha '
        T.ok(row:find(' 1.9 ', 1, true) and row:find ' %+$', 'the version and flags on its row')
        T.eq(document_find 'Flags', y - 1, 'the heading one row, over it')

        key('right')
        HUB.current.routes['ui.draw']()
        local pad = document_pad()
        T.eq({control.view_state 'connload'.hscroll, pad.left}, {80 - 26, 80 - 26}, 'shown from further right')
        key('left')
        HUB.current.routes['ui.draw']()
        T.eq(pad.left, 0, 'and back')

        -- many rows, so the heading is kept on the top row when scrolled
        for i = 1, 60 do
            c:recv(string.format(':s%02d.example NOTICE * :*** Notice -- Client connecting: n (~u@h.example) [198.18.0.1] {?} <*> [n]', i), false)
        end
        HUB.current.routes['app.tick']()
        control.view_state 'connload'.scroll = 10
        local _, x1 = document_find '1m'
        HUB.current.routes['ui.draw']()
        T.eq(pad.shown[0], 0, 'the heading kept on the top row')
        click(0, x1)
        T.eq(control.view_state 'connload'.sorts.connload, {column = 2, descending = false}, 'its sort buttons still click')
        key('right')
        HUB.current.routes['ui.draw']()
        T.eq(pad.shown[0], 0, 'the heading kept')
        T.eq(pad.left, 80 - 26, 'and scrolled with the rows')

        -- a document that wraps has nothing to the side
        control.set_view 'session'
        key('right')
        HUB.current.routes['ui.draw']()
        T.eq({control.view_state 'session'.hscroll, document_pad().left}, {0, 0}, 'session stays')
    end)
    rawset(_G, 'tty_width', width)
    HUB.current.routes['ui.entry']('on_resize')
    assert(ok, err)
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('exitload: a server a row, by name', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv(':alpha.example NOTICE * :*** Notice -- Client exiting: n (~u@h.example) [Quit: bye] [198.18.0.1]', false)
    HUB.current.routes['app.tick']()
    control.set_view 'exitload'
    T.ok(document_find 'Exits in the last minute', 'what the graph counts')
    local ya, yb = document_find 'alpha ', document_find 'beta '
    T.ok(ya and yb and ya < yb, 'by name')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('netcount: a range has TRACE, and its →cliconn prefilters by it', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local clicks = T.require 'hub.ui.clicks'
    control.set_view 'netcount'
    c:take()

    T.ok(not document_find '192.0.2.0/24', 'folded')
    local y, x, row = document_find '▸ docs'
    T.ok(row:find('2 ranges', 1, true), 'says how many: ' .. row)
    click(y, x)
    T.ok(document_find '▾ docs', 'marked open')
    y = document_find '├ 192.0.2.0/24'
    T.ok(y, 'listed once expanded')
    T.ok(document_find '└ 2001:db8::/32' == y + 1, 'IPv4 first, the last its own branch')
    local _, cx = document_find 'Count'
    local _, nx, nrow = document_find '└ 2001:db8::/32'
    local at = utf8.offset(nrow, cx + 5)
    T.eq(nrow:sub(at, at), '0', 'counts end under Count: ' .. nrow)
    T.eq(nx, 2, 'under the marker')
    T.ok(not document_find 'Pattern', 'no watches here')

    click(document_find '192.0.2.0/24', select(2, document_find 'TRACE') + 1)
    T.eq(c:take(), {'MASKTRACE *@192.0.2.0/24'}, 'traced')
    local _, lx = document_find '192.0.2.0/24'
    T.eq(clicks.hit(y, lx + 2, false), false, 'the range itself takes no click')

    local _, bx = document_find '→cliconn'
    click(y, bx)
    T.eq({HUB.state.ui.view, control.view_state('cliconn').prefilter}, {'cliconn', 'ip 192.0.2.0/24'},
        'cliconn with the range')

    control.set_view 'netcount'
    y, x = document_find '▾ docs'
    click(y, x + 3)
    T.ok(document_find '▸ docs' and not document_find '192.0.2.0/24', 'folded again')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('netcount: TRACE is disabled without MASKTRACE', function()
    local c = boot(nil, nil, 'oftc-hybrid')
    local control = T.require 'hub.ui.control'
    local clicks = T.require 'hub.ui.clicks'
    control.set_view 'netcount'
    control.view_state('netcount').expanded = {docs = true}
    c:take()
    local y, x = document_find 'TRACE'
    T.ok(y, 'still shown')
    T.eq(clicks.hit(y, x + 1, false), false, 'takes no click')
    T.eq(c:take(), {}, 'no MASKTRACE on hybrid')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('repeats: nicks that reconnected and addresses of several nicks, each →cliconn', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local function connect(nick, ip)
        c:recv(':a.example NOTICE * :*** Notice -- Client connecting: ' .. nick
            .. ' (u@h.example) [' .. ip .. '] {users} <*> [g]')
    end
    connect('once', '192.0.2.9')
    connect("o'brien", '192.0.2.1')
    connect("o'brien", '192.0.2.1')
    connect('again', '198.51.100.1')
    connect('again', '198.51.100.1')
    connect('again', '198.51.100.1')
    connect('other', '192.0.2.1')
    control.set_view 'repeats'

    local ya = document_find '    3  again'
    local yo = document_find "    2  o'brien"
    T.ok(ya and yo and ya < yo, 'nicks, most first')
    T.ok(not document_find '  once', 'a nick seen once is left out')
    local y, _, row = document_find '    2      3  192.0.2.1 '
    T.ok(y, 'an address: its nicks and their connections')
    T.ok(not document_find '198.51.100.1', 'an address of one nick is left out')
    local ax = utf8.len(row, 1, row:find('→cliconn', 1, true)) - 1

    local _, bx = document_find '→cliconn'
    click(yo, bx)
    T.eq({HUB.state.ui.view, control.view_state('cliconn').prefilter}, {'cliconn', "nick 'o\\'brien'"},
        'cliconn with the nick')
    T.eq(T.require 'hub.lib.matchdsl'.compile(control.view_state('cliconn').prefilter)({nick = "o'brien"}), true,
        'a query that matches it')

    control.set_view 'repeats'
    click(y, ax)
    T.eq(control.view_state('cliconn').prefilter, "ip '192.0.2.1'", 'cliconn with the address')

    control.set_view 'repeats'
    control.set_filter('repeats', 'again')
    T.ok(document_find '    3  again' and not document_find "o'brien", 'the filter matches nicks')
    T.ok(document_find 'Nothing matches the filter' and not document_find 'No address with more than one nick',
        'and addresses, none of which it matches')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('repeats: a table scrolled under its heading keeps it on the top row', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local function connect(nick, ip)
        c:recv(':a.example NOTICE * :*** Notice -- Client connecting: ' .. nick
            .. ' (u@h.example) [' .. ip .. '] {users} <*> [g]')
    end
    for i = 1, 50 do
        local nick = string.format('n%02d', i)
        connect(nick, '192.0.2.' .. i)
        connect(nick, '192.0.2.' .. i)
    end
    for i = 1, 120 do
        connect(string.format('m%03d', i), '203.0.113.' .. i % 60)
    end
    control.set_view 'repeats'
    local vs = control.view_state 'repeats'
    local h = document_find 'Nicks  Conns'
    local pad = document_pad()
    local last = 0
    for y, row in pairs(rows_of(pad)) do
        if row:find '%S' then last = math.max(last, y) end
    end

    local function at(scroll)
        vs.scroll = scroll
        HUB.current.routes['ui.draw']()
        return pad.shown[0], pad.shown[1]
    end
    T.eq({at(0)}, {0}, 'unscrolled, as it is')
    T.eq({at(5)}, {0, 6}, 'the nicks heading over the row scrolled to')
    T.eq(at(h), h, 'the addresses heading on the top row as it comes, nothing over it')
    T.eq({at(h + 3)}, {h, h + 4}, 'then kept over the addresses')
    -- the view's rows are all but the status bar's
    T.eq(vs.max_scroll + tty_height - 2, last, 'scrolled to the end, the last row shows under the heading')

    at(5)
    local _, bx = document_find '→cliconn'
    click(1, bx)
    T.eq(control.view_state('cliconn').prefilter, "nick '" .. rows_of(pad)[6]:match '%s(n%d%d)%s' .. "'",
        'a row under the heading takes its own click')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('banload: the total, then operators by name, each →bans filtered by it', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local stores = T.require 'hub.features.snotice.stores'
    control.set_view 'banload'
    T.ok(document_find 'No operator has set a K-Line', 'none yet')

    local function kline(oper, mask)
        c:recv(':a.example NOTICE * :*** Notice -- ' .. oper .. '!o@staff/' .. oper .. '{' .. oper
            .. '} added global 60 min. K-Line for [' .. mask .. '] [spam]')
    end
    kline('zed', '*@192.0.2.1')
    kline('op', '*@192.0.2.2')
    kline('op', '*@192.0.2.3')
    stores.tick()

    local yh, _, heading = document_find 'Operator'
    T.ok(heading:find('Operator▲      1m    5m   15m Last minute', 1, true), 'the heading: ' .. heading)
    local yt = document_find 'all K-Lines  0.05'
    local yo = document_find 'op           0.03'
    local yz = document_find 'zed          0.02'
    T.ok(yh < yt and yt < yo and yo < yz, 'the total, then by name')
    T.ok(not document_find 'No operator', 'no empty line')

    -- by a column, and again to reverse; the total stays first
    local function order()
        local a, b, total = document_find 'op  ', document_find 'zed  ', document_find 'all K-Lines'
        T.ok(total < a and total < b, 'the total first')
        return a < b and 'op zed' or 'zed op'
    end
    local _, x1 = document_find '1m'
    click(yh, x1)
    T.eq(order(), 'zed op', 'the lower rate first')
    T.ok(select(3, document_find 'Operator'):find('1m▲', 1, true), 'marked')
    click(yh, x1)
    T.eq(order(), 'op zed', 'reversed')
    T.ok(select(3, document_find 'Operator'):find('1m▼', 1, true), 'marked')
    click(yh, 1)
    T.eq(order(), 'op zed', 'by name again')

    local _, bx = document_find '→bans'
    click(yz, bx)
    T.eq({HUB.state.ui.view, control.filter 'bans'}, {'bans', '^zed$'}, 'bans filtered by the operator')
    local text = table.concat(main_rows(), "\n", 0)
    T.ok(text:find('192.0.2.1', 1, true) and not text:find('192.0.2.2', 1, true), 'only its bans')

    control.set_view 'banload'
    control.set_filter('banload', 'ze')
    T.ok(document_find 'zed ' and not document_find 'op  ', 'the filter matches a name')
    T.ok(document_find 'all K-Lines', 'the total stays')
    control.set_filter('banload', 'nobody')
    T.ok(document_find 'Nothing matches the filter' and not document_find 'No operator has set',
        'none matched, which the filter is why')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case("spamload: servers by name, each opening the server's pane", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local stores = T.require 'hub.features.snotice.stores'
    control.set_view 'spamload'
    T.ok(document_find 'No server has reported a filter hit', 'none yet')

    c:recv ':b.example NOTICE * :*** Notice -- FILTER: bob!b@h.example [192.0.2.1]'
    c:recv ':a.example NOTICE * :*** Notice -- FILTER: eve!e@h.example [192.0.2.2]'
    stores.tick()
    local _, _, heading = document_find 'Server'
    T.ok(not heading:find('Actions', 1, true), 'no actions column')
    local ya, ax = document_find 'a.example'
    local yb = document_find 'b.example'
    T.ok(document_find 'all filter hits  0.03' and ya < yb, 'the total, then by name')
    click(ya, ax)
    local detail = control.detail()
    T.eq({detail and detail.kind, detail and detail.data.name}, {'server', 'a.example'}, 'its pane')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('the watches view lists watches, and x removes one', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local watches = T.require 'hub.features.snotice.stores'.get('test').watches
    control.set_view 'watches'
    local before = #watches
    if before == 0 then
        T.ok(document_find 'No watches', 'says there are none')
    end
    cmdline.execute "addwatch 'badguy' red"
    local y, _, row = document_find 'badguy'
    T.ok(y and row:find(string.format('%3d ◆', before + 1), 1, true), 'numbered: ' .. tostring(row))
    click(y, 1)
    T.eq(#watches, before, 'removed')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('/networks scrolls to networks past the screen, its heading kept', function()
    local networks = {}
    for i = 1, 60 do
        networks[i] = {id = 'net' .. i, socket = {type = 'tcp', host = 'a.example', port = 6667},
            identity = {nick = 'me'}, autoconnect = false}
    end
    T.boot {ui = true, transport = FakeTransport.new(), config = {networks = networks}}
    local control = T.require 'hub.ui.control'
    control.set_view 'networks'
    HUB.current.routes['ui.draw']()
    local function on_screen(text)
        for y = 0, tty_height - 1 do
            local row = {}
            for x = 0, tty_width - 1 do
                local cell = (fake_ncurses.screen[y] or {})[x]
                row[x + 1] = cell and cell[1] or ' '
            end
            if table.concat(row):find(text, 1, true) then return y end
        end
    end
    T.eq({on_screen 'net1 ' ~= nil, on_screen 'net60 '}, {true, nil}, 'the first at the top')
    control.view_state 'networks'.scroll = 1000
    HUB.current.routes['ui.draw']()
    T.eq({on_screen 'net1 ', on_screen 'net60 ' ~= nil}, {nil, true}, 'the last reached')
    T.eq(on_screen 'Transport', 0, 'under the heading')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('a ban with as many nicks as are kept by name counts them', function()
    local c = boot()
    c:recv ':a.example NOTICE * :*** Notice -- op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.11] [botnet]'
    for i = 1, T.require 'hub.features.snotice.stores'.max_names do
        c:recv(':a.example NOTICE * :*** Notice -- Disconnecting K-Lined user z' .. i .. '[~u@h] (*@192.0.2.11)')
    end
    T.require 'hub.ui.control'.set_view 'bans'
    T.ok(ban_rows()[2]:find('50 nicks 50 hits', 1, true), 'not yet many')
end)

T.case("/client counts the nicks bans hit, and names a network's own numerics", function()
    local c = boot(nil, nil, 'oftc-hybrid')
    local ours, theirs = T.require 'hub.lib.numerics', T.require 'hub.lib.numerics_hybrid'
    local names = {}
    for name, n in pairs(ours) do names[n] = name end
    local command, name
    for hybrid_name, n in pairs(theirs) do
        if names[n] and names[n] ~= hybrid_name and not ours[hybrid_name] then command, name = n, hybrid_name break end
    end
    T.ok(name, 'one named otherwise')
    T.require 'hub.runtime.task'.spawn('waiter', {net = 'test'}, function(t) t:wait_irc({command}) end)
    local S = T.require 'hub.features.snotice.stores'.get 'test'
    T.require 'hub.lib.OrderedMap'.insert(S.klines, 'kline *@h', {kind = 'kline', mask = '*@h', hits = {a = {count = 1}, b = {count = 2}}})
    T.require 'hub.ui.control'.set_view 'client'
    local text = view_text()
    T.ok(text:find 'ban nicks%s+2', 'the nicks')
    T.ok(text:find('irc ' .. name, 1, true), 'the numeric as hybrid names it')
    c:take()
end)

T.run()
