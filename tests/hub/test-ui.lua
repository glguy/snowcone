-- Command line and prompts, with the UI booted on a fake ncurses.
-- test-views.lua checks what the views draw.
--
-- Run with:  snowcone tests/hub/test-ui.lua

-- A test reads what it expects to be there, and a nil fails it
---@diagnostic disable: need-check-nil

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local fake_ncurses = dofile(here .. '/fake_ncurses.lua')

fake_ncurses.install(150, 40)

local network = T.network

-- Boot with the UI and these networks on a fake transport
local function boot(networks)
    local fake = T.boot_networks(networks, {ui = true})
    return fake, T.require 'hub.ui.control', T.require 'hub.ui.cmdline'
end

local function last_error()
    local errors = T.log_lines 'error'
    return errors[#errors]
end

T.case('scrub makes C0 and C1 controls visible', function()
    boot {}
    local scrub = T.require 'hub.lib.scrub'
    -- an OSC 9 notification a crafted message tries to end early with ST
    T.eq(scrub 'a\27]9;x\u{9c}b\7', 'a␛]9;x\u{fffd}b␇', 'controls replaced')
    T.eq(scrub 'café\u{a0}ok', 'café\u{a0}ok', 'other text kept')
end)

T.case('strip_formatting removes styles and colors with their parameters', function()
    boot {}
    local strip = T.require 'hub.lib.strip_formatting'
    T.eq(strip 'plain', 'plain', 'nothing to strip')
    T.eq(strip '\x02b\x0f\x11m\x16r\x1di\x1es\x1fu', 'bmrisu', 'styles')
    T.eq(strip '\x034a\x0304b\x034,5c\x0304,05d\x03e', 'abcde', 'colors')
    T.eq(strip '\x03123', '3', 'a color number is two digits at most')
    T.eq(strip '\x034,x', ',x', 'a comma without a background stays')
    T.eq(strip '\x04ff0000a\x04ff0000,00ff00b\x04c', 'abc', 'hex colors')
    T.eq(strip '\x04ff00a', 'ff00a', 'a short hex color is text')
    T.eq(strip 'a\x07\x1bb', 'a\x07\x1bb', 'other controls stay')
end)

T.case('net commands use the current network or name@network', function()
    local fake, control, cmdline = boot {network('a'), network('b')}
    local ca, cb = fake.conns[1], fake.conns[2]
    T.register(ca)
    T.register(cb)

    T.eq(control.current_net(), 'a', 'first network by default')
    cmdline.execute 'quote PRIVMSG x :hello there'
    T.eq(ca:take(), {'PRIVMSG x :hello there'}, 'sent on a')

    cmdline.execute 'quote@b PRIVMSG y :hi'
    T.eq(cb:take(), {'PRIVMSG y hi'}, 'sent on b')
    T.eq(ca:take(), {}, 'not on a')

    control.set_current_net 'b'
    cmdline.execute 'raw PRIVMSG z :raw  spaces '
    T.eq(cb:take(), {'PRIVMSG z :raw  spaces '}, 'raw sent unchanged on the current network')
    cmdline.execute('raw PRIVMSG z :' .. string.rep('x', 600))
    T.eq(last_error(), '/raw: line too long: 613', 'a line the server would cut is refused')
    T.eq({cb:take(), T.require 'hub.runtime.log'.errors().total}, {{}, 0}, 'as a failure, unsent')
end)

T.case('shelved networks stay off the status bar until connected', function()
    local fake, control, cmdline = boot {network('a'), network('b'), network('c', {autoconnect = false})}
    local ca, cb = fake.conns[1], fake.conns[2]
    T.register(ca)
    T.register(cb)
    T.eq(control.bar_net_ids(), {'a', 'b'}, 'without autoconnect, shelved at start')

    control.set_current_net 'c'
    T.eq(control.bar_net_ids(), {'a', 'b', 'c'}, 'the current network shows though shelved')

    control.set_current_net 'b'
    cmdline.execute 'shelve done for now'
    T.eq(cb:take(), {'QUIT :done for now'}, 'shelving disconnects')
    T.eq(control.current_net(), 'a', 'off the shelved network')
    T.eq(control.bar_net_ids(), {'a'}, 'and off the bar')
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local rb = HUB.state.nets.b
    T.ok(OrderedMap.size(rb.console) > 0, 'the console holds the session while closing')
    cb:recv 'ERROR :Closing Link'
    cb:finish()
    T.eq({rb.phase, OrderedMap.size(rb.console)}, {'idle', 0}, 'and empties once closed')

    cmdline.execute 'disconnect'
    T.eq(control.bar_net_ids(), {'a'}, 'a disconnected network stays on the bar')

    local ra = HUB.state.nets.a
    ca:finish()
    T.ok(OrderedMap.size(ra.console) > 0, 'a disconnected network keeps its console')
    cmdline.execute 'shelve@a'
    T.eq(OrderedMap.size(ra.console), 0, 'until shelved')
    cmdline.execute 'connect@a'

    cmdline.execute 'connect@c'
    T.eq(control.bar_net_ids(), {'a', 'c'}, 'connecting takes it off the shelf')

    cmdline.execute 'shelve@a'
    cmdline.execute 'shelve@c'
    T.eq({control.current_net(), control.bar_net_ids()}, {nil, {}}, 'all shelved: no current network')
end)

T.case('command completion offers networks after name@', function()
    local _, _, cmdline = boot {network('libera'), network('oftc'), network('lan')}
    T.eq(cmdline.complete 'quote@l', {'quote@lan', 'quote@libera'}, 'networks')
    T.eq(cmdline.complete 'quote@', {'quote@lan', 'quote@libera', 'quote@oftc'}, 'all')
    T.eq(cmdline.complete 'eval@', {}, 'not a net command')
end)


T.case('quote sends tags as typed', function()
    local fake, _, cmdline = boot {network('a')}
    local c = fake.last()
    T.register(c, {caps = 'batch labeled-response message-tags'})

    -- with labeled-response every line gets a label for its reply, unless
    -- one is given
    cmdline.execute [[quote @+draft/react=a\sb;+x TAGMSG #c]]
    T.eq(c:take(), {[[@+draft/react=a\sb;+x;label=sc1 TAGMSG #c]]}, 'escapes kept, bare key kept')
    cmdline.execute 'quote @+draft/reply=m1 PRIVMSG #c :hi'
    T.eq(c:take(), {'@+draft/reply=m1;label=sc2 PRIVMSG #c hi'}, 'label added')
    cmdline.execute 'quote @label=mine PRIVMSG #c :hi'
    T.eq(c:take(), {'@label=mine PRIVMSG #c hi'}, 'own label kept')

    -- a key is [+][vendor/]name, so no byte in it can end the line
    for _, key in ipairs {'a\rb', 'a\nb', '+', 'a/'} do
        cmdline.execute('quote @' .. key .. '=1 TAGMSG #c')
        T.ok(last_error():find('^/quote: bad tag key'), 'refused: ' .. key)
    end
    T.eq(c:take(), {}, 'none sent')
    cmdline.execute 'quote @example.com/x-y;+a.b/c TAGMSG #c'
    local sent = c:take()
    T.ok(#sent == 1 and sent[1]:find('^@%+a%.b/c;example%.com/x%-y;label=sc%d+ TAGMSG #c$'), 'vendor keys sent')

    -- the label counts against the limit too
    cmdline.execute('quote @+big=' .. string.rep('x', 4090) .. ' TAGMSG #c')
    T.eq(last_error(), '/quote: tags too long: 4105', 'over the client limit')
    T.eq(c:take(), {}, 'nothing sent')
    T.eq(T.require 'hub.runtime.log'.errors().total, 0, 'failures, not errors')
end)

T.case('quote keeps passwords out of the log and events', function()
    local fake, _, cmdline = boot {network('a')}
    local c = fake.last()
    T.register(c, {caps = 'batch labeled-response message-tags'})
    local sent = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'quote.sent', 'test', function(ev)
        table.insert(sent, ev.reply.line)
    end)

    cmdline.execute 'quote OPER me hunter2'
    cmdline.execute 'quote PRIVMSG NickServ :IDENTIFY me hunter2'
    cmdline.execute 'quote NS IDENTIFY hunter2'
    cmdline.execute 'quote PRIVMSG #c :identify yourself'
    T.eq(c:take(), {'@label=sc1 OPER me hunter2', '@label=sc2 PRIVMSG NickServ :IDENTIFY me hunter2',
        '@label=sc3 NS IDENTIFY hunter2', '@label=sc4 PRIVMSG #c :identify yourself'}, 'sent as typed')
    T.eq(sent, {'OPER me *', 'PRIVMSG NickServ *', 'NS * *', 'PRIVMSG #c :identify yourself'},
        'shown without them')
    c:recv '@label=sc1 :srv 381 me :You are now an IRC operator'
    T.ok(not table.concat(T.log_lines 'quote', '\n'):find 'hunter2', 'not logged')

    -- without labeled-response too
    local fake2, _, cmdline2 = boot {network('b')}
    T.register(fake2.last(), {caps = ''})
    cmdline2.execute 'quote PASS hunter2'
    T.eq(fake2.last():take(), {'PASS hunter2'}, 'sent')
end)

T.case('a quote reply cut off by the connection is dropped', function()
    local fake, _, cmdline = boot {network('a')}
    local c = fake.last()
    T.register(c, {caps = 'batch labeled-response message-tags'})
    local replies = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'quote.sent', 'test', function(ev)
        table.insert(replies, ev.reply)
    end)
    cmdline.execute 'quote PING x'
    c:finish 'reset'
    T.eq(replies[1].state, 'dropped', 'dropped')
    local lines = T.log_lines 'quote'
    T.ok(lines[#lines]:find('dropped with the connection', 1, true), lines[#lines])
end)

T.case('/profile, /net and /config refuse a name they do not know as a failure', function()
    local _, _, cmdline = boot {network('a')}
    local log = T.require 'hub.runtime.log'
    cmdline.execute 'profile dashbaord'
    T.eq(last_error(), '/profile: unknown profile: dashbaord', '/profile')
    cmdline.execute 'net b'
    T.eq(last_error(), '/net: no such network: b', '/net')
    T.eq(HUB.state.ui.current_net, 'a', 'unchanged')
    cmdline.execute 'config keep'
    T.eq(last_error(), '/config: config takes save or discard, not keep', '/config')
    T.eq(log.errors().total, 0, 'failures, not errors')
end)

T.case('quote sends a numeric as typed and refuses a command that is neither', function()
    local fake, _, cmdline = boot {network('a')}
    local c = fake.last()
    T.register(c, {caps = ''})

    cmdline.execute 'quote 001 x'
    T.eq(c:take(), {'001 x'}, 'three digits kept')
    for _, command in ipairs {'1', '0001', '-1'} do
        cmdline.execute('quote ' .. command .. ' x')
        T.eq(last_error(), '/quote: irc parse error: bad command', command)
        T.eq(c:take(), {}, 'nothing sent for ' .. command)
    end
end)

T.case('quote refuses client-only tags without message-tags', function()
    local fake, _, cmdline = boot {network('a')}
    local c = fake.last()
    T.register(c, {caps = ''})

    cmdline.execute 'quote @+typing=active TAGMSG #c'
    T.eq(last_error(), '/quote: client-only tag without message-tags: +typing', 'refused')
    T.eq(T.require 'hub.runtime.log'.errors().total, 0, 'a failure, not an error')
    T.eq(c:take(), {}, 'nothing sent')

    cmdline.execute 'quote @label=x PING y'
    T.eq(c:take(), {'@label=x PING y'}, 'other tags left to the server')
end)

T.case('command errors are reported briefly', function()
    local _, _, cmdline = boot {network('a')}
    cmdline.execute 'nosuch'
    T.eq(last_error(), 'unknown command: nosuch', 'unknown command')
    cmdline.execute 'quote@zz PING x'
    T.eq(last_error(), 'no such network: zz', 'unknown network')
    cmdline.execute 'eval@a 1'
    T.eq(last_error(), 'eval takes no network', 'not a net command')
    cmdline.execute 'quote'
    T.eq(last_error(), 'usage: /quote [@tags] command [arguments]', 'missing argument')

    local before = #T.tracebacks()
    T.require 'hub.net.manager'.disconnect 'a'
    cmdline.execute 'quote PING x'
    T.eq(last_error(), '/quote: a is not connected', 'a failure')
    T.eq(#T.tracebacks(), before, 'no traceback for a usage error')

    cmdline.execute 'eval error({}, 1)'
    T.eq(#T.tracebacks(), before, 'eval catches its own errors')
end)

T.case("a network's view takes a network, and a view of the client's doesn't", function()
    local _, control, cmdline = boot {network('a'), network('b')}
    control.set_current_net 'a'
    cmdline.execute 'console@b'
    T.eq(control.current_net(), 'b', 'the named network made current')
    T.eq(HUB.state.ui.view, 'console', 'its console shown')
    cmdline.execute 'session@a'
    T.eq({control.current_net(), HUB.state.ui.view}, {'a', 'session'}, 'session too')
    cmdline.execute 'status@a'
    T.eq(last_error(), 'status takes no network', "the client's log")
end)

T.case('a prompt takes over input and keeps the typed command', function()
    local fake, control, cmdline = boot {network('a', {
        socket = {type = 'tcp', host = 'a.test', port = 6667},
        registration = {password = {prompt = 'server password'}},
    })}
    local editor = T.require 'hub.ui.editor'
    local input = HUB.state.ui.input
    local manager = T.require 'hub.net.manager'
    manager.disconnect 'a'
    control.check_prompts()
    T.eq(input.mode, nil, 'the prompt at boot gone with its connect task')

    -- a half-typed command when the prompt arrives
    input.mode = 'command'
    for _, c in utf8.codes 'quote PI' do editor.add(input.editor, c) end

    manager.connect 'a'
    T.eq(fake.last(), nil, 'asked before connecting')
    T.eq(input.mode, 'password', 'prompting')
    T.eq(control.current_prompt().label, 'server password', 'label')
    T.ok(control.editor() == input.secret, 'secret editor in use')

    for _, ch in utf8.codes 'typo' do editor.add(control.editor(), ch) end
    editor.kill_to_beg(control.editor())
    for _, ch in utf8.codes 'hunter2' do editor.add(control.editor(), ch) end
    control.answer_prompt(editor.content(control.editor()))
    T.eq(T.require 'hub.lib.OrderedMap'.size(input.secret.kills), 0, 'nothing killed is kept')

    T.eq(input.mode, 'command', 'back to the command line')
    T.eq(editor.content(input.editor), 'quote PI', 'typed command kept')
    T.eq(editor.content(input.secret), '', 'secret cleared')
    T.eq(T.require 'hub.lib.OrderedMap'.size(input.secret.history), 0, 'secret not in history')
    local c = fake.last()
    c:con()
    T.eq(c:take(), {'CAP LS 302', 'PASS hunter2', 'NICK me', 'USER me 0 * me'}, 'PASS sent')
    T.eq(cmdline ~= nil, true, 'loaded')
end)

T.case('aborting a prompt fails only that secret', function()
    local fake, control = boot {network('a', {
        socket = {type = 'tcp', host = 'a.test', port = 6667},
        registration = {password = {prompt = 'server password'}},
    })}
    T.eq(HUB.state.ui.input.mode, 'password', 'prompting')
    control.answer_prompt(nil)
    T.eq(HUB.state.ui.input.mode, nil, 'input mode restored')
    local c = fake.last()
    c:con()
    T.eq(c:take(), {'CAP LS 302', 'NICK me', 'USER me 0 * me'}, 'registers without PASS')
    T.ok(T.log_lines('irc')[#T.log_lines 'irc']:find('prompt aborted', 1, true), 'reported')
end)

T.case('a prompt whose task ended is skipped', function()
    local fake, control = boot {network('a', {
        socket = {type = 'tcp', host = 'a.test', port = 6667},
        registration = {password = {prompt = 'server password'}},
    })}
    T.eq(fake.last(), nil, 'not connected yet')
    T.eq(HUB.state.ui.input.mode, 'password', 'prompting')
    T.require 'hub.net.manager'.disconnect 'a' -- cancels the connect task
    control.check_prompts()
    T.eq(HUB.state.ui.input.mode, nil, 'prompt dropped')
    T.eq(HUB.state.ui.input.prompts, {}, 'queue empty')
end)

T.case('text typed for a prompt whose task ended is not the next one\'s', function()
    local secret = {prompt = 'server password'}
    local fake, control = boot {
        network('a', {socket = {type = 'tcp', host = 'a.test', port = 6667}, registration = {password = secret}}),
        network('b', {socket = {type = 'tcp', host = 'b.test', port = 6667}, registration = {password = secret}}),
    }
    local editor = T.require 'hub.ui.editor'
    T.eq(fake.last(), nil, 'asked before connecting')
    T.eq(control.current_prompt().net, 'a', 'a asks first')
    for _, ch in utf8.codes 'half' do editor.add(control.editor(), ch) end
    editor.kill_to_beg(control.editor())
    for _, ch in utf8.codes 'typed' do editor.add(control.editor(), ch) end

    T.require 'hub.net.manager'.disconnect 'a'
    control.check_prompts()
    T.eq(control.current_prompt().net, 'b', 'b asks next')
    T.eq(editor.content(control.editor()), '', 'starting empty')
    T.eq(T.require 'hub.lib.OrderedMap'.size(HUB.state.ui.input.secret.kills), 0, 'with nothing to yank')
end)

T.case('filters follow the filter input while typing', function()
    local _, control = boot {}
    local editor = T.require 'hub.ui.editor'
    local input = HUB.state.ui.input
    HUB.state.ui.view = 'console'
    control.set_filter('console', 'saved')
    T.eq(control.filter 'console', 'saved', 'saved filter')
    input.mode = 'filter'
    for _, c in utf8.codes 'typing' do editor.add(input.editor, c) end
    T.eq(control.filter 'console', 'typing', 'live filter')
    T.eq(control.filter 'status', nil, 'other views unaffected')

    local matching = T.require 'hub.lib.matching'
    T.ok(matching.safematch('Hello World', 'hello'), 'lower case pattern ignores case')
    T.ok(not matching.safematch('Hello World', 'Hello world'), 'capitals make it case sensitive')
    T.ok(matching.safematch('anything', '('), 'invalid pattern matches everything')
    T.eq(matching.compile '(', nil, 'invalid pattern does not compile')
end)

T.case('patterns that would run away do not hang', function()
    boot {}
    local matching = T.require 'hub.lib.matching'
    if matching.kind == 'pcre2' then
        local m = matching.compile '(a+)+$'
        T.eq(m(string.rep('a', 40) .. 'b'), false, 'the match limit is no match')
    end

    -- the Lua pattern fallback, without rex_pcre2
    local loaded, preload = package.loaded.rex_pcre2, package.preload.rex_pcre2
    package.loaded.rex_pcre2 = nil
    package.preload.rex_pcre2 = function() error 'hidden' end
    -- loaded outside hub's loader, so given the module it requires
    package.loaded['hub.lib.luapattern'] = T.require 'hub.lib.luapattern'
    local ok, lua_matching = pcall(dofile, T.root .. '/lib/matching.lua')
    package.loaded.rex_pcre2, package.preload.rex_pcre2 = loaded, preload
    package.loaded['hub.lib.luapattern'] = nil
    assert(ok, lua_matching)
    T.eq(lua_matching.kind, 'lua', 'Lua patterns')
    T.ok(lua_matching.compile 'foo.*bar.-baz', 'two repeats')
    T.ok(lua_matching.compile '[*+-]+%d*x%-', 'quantifier characters in sets and escapes')
    T.eq(lua_matching.compile '.-.-.-x', nil, 'three refused')
    T.eq(lua_matching.compile '%a+%s*%d+', nil, 'of any item')
    T.eq(lua_matching.compile 'ok(', nil, 'malformed past its first item')
    T.ok(lua_matching.check '.-.-.-x':find('repeats more than 2', 1, true), 'says why')
end)

T.case('editor: line breaks, hex input and history', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local ed = editor.new()
    local function typed(text)
        editor.reset(ed)
        for _, c in utf8.codes(text) do editor.add(ed, c) end
    end

    typed 'a^J'
    editor.hexinput(ed)
    T.eq(editor.content(ed), 'a\n', '^J makes a line break')
    typed 'xa'
    editor.hexinput(ed)
    T.eq(editor.content(ed), '\n', 'x0a too')
    typed 'a^J'
    editor.hexinput(ed, true)
    T.eq(editor.content(ed), 'a^J', 'no line break in a line that cannot break')
    typed 'xa'
    editor.hexinput(ed, true)
    T.eq(editor.content(ed), 'xa', 'nor from x0a')
    typed '^I'
    editor.hexinput(ed, true)
    T.eq(editor.content(ed), '\t', 'other controls still')
    typed 'xZ'
    editor.hexinput(ed)
    T.eq(editor.content(ed), 'xZ', 'not hex: left alone')
    typed 'x0'
    editor.hexinput(ed)
    T.eq(editor.content(ed), 'x0', 'NUL refused')
    typed 'xd800'
    editor.hexinput(ed)
    T.eq(editor.content(ed), 'xd800', 'a surrogate refused')
    typed 'x10000000000000041'
    editor.hexinput(ed)
    T.eq(editor.content(ed), 'x10000000000000041', 'too large, however many digits')

    typed '/join #ab'
    editor.next_line(ed, true)
    typed '/join #ba'
    editor.next_line(ed, true)
    T.eq(T.require 'hub.lib.OrderedMap'.size(ed.history), 2, 'an anagram of the last line is still new')
    typed '/join #ba'
    editor.next_line(ed, true)
    T.eq(T.require 'hub.lib.OrderedMap'.size(ed.history), 2, 'a repeat is not')

    for i = 1, 1005 do
        typed(tostring(i))
        editor.next_line(ed, true)
    end
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    T.eq(OrderedMap.size(ed.history), 1000, 'history is bounded')
    T.eq(utf8.char(table.unpack(OrderedMap.get_oldest(ed.history))), '6', 'oldest dropped first')
    T.eq(OrderedMap.get(ed.history, 7), nil, 'a dropped line is gone by its number')
    T.eq(OrderedMap.get(ed.history, 8), {0x36}, 'the oldest held keeps its number')
    T.eq(OrderedMap.get(ed.history, 1008), nil, 'nothing past the newest')
    editor.oldest_history(ed)
    T.eq({editor.content(ed), ed.at}, {'6', 8}, 'M-< to the oldest held')
end)

T.case('editor: a line of over a million characters still edits', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local ed = editor.new()
    local text = string.rep('a', 1100000)
    editor.insert(ed, text)
    T.eq(#editor.content(ed), #text, 'all of it')
    editor.add(ed, 0x62)
    editor.backspace(ed)
    editor.move_to_beg(ed)
    editor.add(ed, 0x62)
    T.eq(#editor.content(ed), #text + 1, 'edited at either end')
    T.eq(#ed.before_cursor + #ed.at_cursor, #text + 1, 'and drawn')
end)

T.case('editor: recalling lines leaves history as it was', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local ed = editor.new()
    local function typed(text)
        for _, c in utf8.codes(text) do editor.add(ed, c) end
    end
    local function content() return editor.content(ed) end
    local function history()
        local t = {}
        for line in OrderedMap.reveach(ed.history) do table.insert(t, utf8.char(table.unpack(line))) end
        return t
    end
    for _, line in ipairs {'one', 'two', 'three'} do
        typed(line)
        editor.next_line(ed, true)
    end

    editor.older_history(ed)
    T.eq(content(), 'three', 'Up recalls the newest')
    editor.newer_history(ed)
    T.eq(content(), '', 'Down back to the empty line')
    editor.newer_history(ed)
    T.eq(content(), '', 'and no further')

    typed 'draft'
    editor.older_history(ed)
    editor.kill_to_beg(ed)
    typed 'changed'
    editor.older_history(ed)
    editor.kill_to_beg(ed) -- emptied, not dropped
    editor.older_history(ed)
    T.eq(content(), 'one', 'the oldest')
    editor.older_history(ed)
    T.eq(content(), 'one', 'and no further')
    editor.newer_history(ed)
    T.eq(content(), '', 'an emptied line stays empty while recalling')
    editor.newer_history(ed)
    T.eq(content(), 'changed', 'an edit kept while recalling')
    editor.newer_history(ed)
    T.eq(content(), 'draft', 'the draft back')
    T.eq(history(), {'one', 'two', 'three'}, 'history unchanged')

    editor.older_history(ed)
    editor.next_line(ed, true)
    T.eq(history(), {'one', 'two', 'three', 'changed'}, 'entering an edit adds a line')
    editor.older_history(ed)
    editor.older_history(ed)
    T.eq(content(), 'three', 'edits forgotten once a line is entered')
end)

T.case('editor: a word is replaced in the cursor\'s line', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local ed = editor.new()
    editor.insert(ed, 'thé brwon fox\nthé quick dog')
    local seen
    editor.replace_word(ed, 1, function(line, at)
        seen = {line, at}
        return 6, 10, {'quack'}
    end)
    T.eq(seen, {'thé quick dog', 15}, 'pick sees the cursor\'s line and the cursor in it')
    T.eq(editor.content(ed), 'thé brwon fox\nthé quack dog', 'the word replaced there')
    T.eq(ed.before_cursor, 'thé quack', 'the cursor after it')
    editor.replace_word(ed, 1, function() end)
    T.eq(editor.content(ed), 'thé brwon fox\nthé quick dog', 'and then as it was')
end)

T.case('editor: history ends', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local ed = editor.new()
    editor.oldest_history(ed)
    editor.older_history(ed)
    editor.newest_history(ed)
    T.eq({editor.content(ed), ed.at}, {'', nil}, 'empty history: nothing to recall')
end)

T.case('editor: kills and word motion', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local ed = editor.new()
    local function typed(text)
        editor.reset(ed)
        for _, c in utf8.codes(text) do editor.add(ed, c) end
    end
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local function yanked()
        return utf8.char(table.unpack(OrderedMap.get(ed.kills, OrderedMap.last(ed.kills))))
    end

    typed 'one two'
    editor.kill_prev_word(ed)
    editor.kill_to_end(ed)
    T.eq(yanked(), 'two', 'C-k at the end keeps the kill')
    editor.move_to_beg(ed)
    editor.kill_to_beg(ed)
    editor.kill_prev_word(ed)
    T.eq(yanked(), 'two', 'so do C-u and C-w at the start')
    editor.move_to_end(ed)
    editor.kill_next_word(ed)
    T.eq(yanked(), 'two', 'and M-d at the end')
    editor.paste(ed)
    T.eq(editor.content(ed), 'one two', 'yanked back')

    typed 'one two three'
    editor.kill_prev_word(ed)
    editor.kill_prev_word(ed)
    T.eq(yanked(), 'two three', 'consecutive kills accumulate')

    -- killing nothing in between ends the run
    typed 'foo'
    editor.move_to_beg(ed)
    editor.kill_to_end(ed)
    typed 'bar'
    editor.move_to_beg(ed)
    editor.kill_to_beg(ed)
    editor.kill_to_end(ed)
    T.eq(yanked(), 'bar', 'a kill after an empty one is a kill of its own')

    typed 'hi nick_away: see #chan.x'
    editor.kill_prev_spaced_word(ed)
    T.eq(yanked(), '#chan.x', 'C-w kills back to a space')
    editor.kill_prev_word(ed)
    editor.kill_prev_word(ed)
    T.eq(editor.content(ed), 'hi nick_', 'M-Backspace stops at punctuation')

    typed 'dit café crème'
    editor.move_prev_word(ed)
    T.eq(ed.cursor, 10, 'M-b to the start of crème')
    editor.move_prev_word(ed)
    T.eq(ed.cursor, 5, 'and of café')
    editor.move_next_word(ed)
    T.eq(ed.cursor, 9, 'M-f past café')
end)

T.case('formatting codes are read as far as they reach', function()
    boot {}
    local formatting = T.require 'hub.lib.formatting'
    T.eq({formatting.code('\x02b', 1)}, {2}, 'a style')
    T.eq({formatting.code('\x03045', 1)}, {4, '04'}, 'two digits at most')
    T.eq({formatting.code('a\x034,123', 2)}, {7, '4', '12'}, 'a background')
    T.eq({formatting.code('\x034,x', 1)}, {3, '4'}, 'a comma without one')
    T.eq({formatting.code('\x03,5', 1)}, {2}, 'or without a text color')
    T.eq({formatting.code('\x04ff0000,00FF00a', 1)}, {15, 'ff0000', '00FF00'}, 'hex colors')
    T.eq({formatting.code('\x04ff00', 1)}, {2}, 'a short hex color')
    T.eq(formatting.code('ab', 1), nil, 'text')
    T.eq(formatting.code('\x01', 1), nil, 'another control character')
    T.eq({formatting.next('ab\x0304c', 1)}, {3, 6, '04'}, 'the next code')
    T.eq(formatting.next('ab\x0304c', 4), nil, 'no more')
end)

T.case('editor: a formatting code is edited as one', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local ed = editor.new()
    -- f on text, the cursor at | in it, or at its end: the text after,
    -- with the cursor in it the same way
    local function edit(f, text, ...)
        editor.reset(ed)
        local before, after = text:match '^(.-)|(.*)$'
        editor.insert(ed, (before or text) .. (after or ''))
        editor.move(ed, utf8.len(before or text) + 1)
        f(ed, ...)
        return ed.before_cursor .. '|' .. ed.at_cursor
    end

    T.eq(edit(editor.backspace, 'a\x0304'), 'a|', 'Backspace takes a color whole')
    editor.undo(ed)
    T.eq(editor.content(ed), 'a\x0304', 'undone at once')
    T.eq(edit(editor.backspace, 'é\x0304,12|é'), 'é|é', 'its background too')
    T.eq(edit(editor.backspace, '\x04ff0000,00ff00'), '|', 'hex colors')
    T.eq(edit(editor.backspace, '\x03045'), '\x0304|', 'a digit after a code is text')
    T.eq(edit(editor.backspace, '\x0304,'), '\x0304|', 'and so is a comma')
    T.eq(edit(editor.backspace, '\x04ff00'), '\x04ff0|', 'and a short hex color')
    T.eq(edit(editor.backspace, 'a\x030|4b'), 'a|b', 'from inside it')
    T.eq(edit(editor.backspace, 'a|\x0304b'), '|\x0304b', 'not from before it')
    T.eq(edit(editor.delete, 'a|\x0304,12b'), 'a|b', 'Delete')
    T.eq(edit(editor.delete, 'a\x030|4b'), 'a|b', 'from inside it')
    T.eq(edit(editor.delete, 'a\x0304|b'), 'a\x0304|', 'not from after it')

    T.eq(edit(editor.kill_next_word, '|\x0304,12red x'), '| x', 'M-d')
    T.eq(edit(editor.kill_prev_word, 'a \x0304red'), 'a \x0304|', 'M-Backspace keeps the color')
    T.eq(edit(editor.kill_prev_word, 'a \x0304'), '|', 'whose digits are no word')
    T.eq(edit(editor.kill_to_end, 'a\x030|4red'), 'a|', 'C-k from inside a code')
    T.eq(edit(editor.kill_to_beg, 'a\x030|4red'), '|red', 'and C-u')
    editor.paste(ed)
    T.eq(editor.content(ed), 'a\x0304red', 'and back')

    T.eq(edit(editor.move_next_word, '|qu\x02ick fox'), 'qu\x02ick| fox', 'a code inside a word')
    T.eq(edit(editor.move_prev_word, 'the qu\x02\x0304ick'), 'the |qu\x02\x0304ick', 'or several')
    T.eq(edit(editor.move_next_word, '|red\x03 x'), 'red|\x03 x', 'a code after a word')
    T.eq(edit(editor.move_prev_word, '\x0304red'), '\x0304|red', 'and before one')

    T.eq(edit(editor.capitalize_word, '|\x0304red'), '\x0304Red|', 'M-c')
    T.eq(edit(editor.upcase_word, '|\x04ff00aared'), '\x04ff00aaRED|', 'M-u leaves hex digits')
    T.eq(edit(editor.swap_words, '\x0304red blue'), '\x0304blue red|', 'M-t')

    T.eq(edit(editor.swap, 'a|\x0304b'), '\x0304a|b', 'C-t before a code')
    T.eq(edit(editor.swap, 'a\x0304|b'), 'ab\x0304|', 'after one')
    T.eq(edit(editor.swap, 'a\x0304'), '\x0304a|', 'at the end')
    T.eq(edit(editor.swap, '|\x0304ab'), 'a\x0304|b', 'at the start')
    T.eq(edit(editor.swap, '\x0304'), '\x0304|', 'and alone')
    T.eq(edit(editor.swap, 'ab'), 'ba|', 'plain text as ever')
    T.eq(edit(editor.swap, '|abc'), 'ba|c', 'from the start too')

    -- with every line, not only the cursor's
    local function lines(f, text)
        edit(f, text)
        local all = editor.content(ed)
        local at = utf8.offset(all, ed.cursor)
        return all:sub(1, at - 1) .. '|' .. all:sub(at)
    end
    T.eq(lines(editor.swap, 'ab|\ncd'), 'ba|\ncd', 'C-t at the end of a line above another')
    T.eq(lines(editor.swap, 'ab\n|cd'), 'ab\ndc|', 'at the start of the second')
    T.eq(lines(editor.swap, 'ab\n|\ncd'), 'ab\n|\ncd', 'on an empty one')
    T.eq(lines(editor.swap, 'ab\nc|\nd'), 'ab\nc|\nd', 'and on one of a character')
    T.eq(lines(editor.swap_words, 'one two|\nthree'), 'two one|\nthree', 'M-t at the end of a line above another')
    T.eq(lines(editor.swap_words, 'one\n|two three'), 'one\n|two three',
        'nothing before the first word of the second')
    T.eq(lines(editor.swap_words, 'one\ntwo| three'), 'one\nthree two|', 'after it')
    T.eq(lines(editor.swap_words, 'one\ntwo|\nthree'), 'one\ntwo|\nthree', 'and on one of a word')

    local seen
    local function names(prefix, seed)
        seen = {prefix, seed}
        return 1, {'alice'}
    end
    T.eq(edit(editor.tab, 'hi \x02\x0304al', 1, names), 'hi \x02\x0304alice|', 'Tab completes after the codes')
    T.eq(seen, {'hi ', 'al'}, 'which it leaves out')
end)

T.case('editor: undo and the kill ring', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local ed = editor.new()
    local function type_text(text)
        for _, c in utf8.codes(text) do editor.add(ed, c) end
    end
    local function content() return editor.content(ed) end
    local OrderedMap = T.require 'hub.lib.OrderedMap'

    type_text 'one two'
    editor.kill_prev_word(ed)
    type_text 'three'
    editor.undo(ed)
    T.eq(content(), 'one ', 'a run of typing undoes at once')
    editor.undo(ed)
    T.eq({content(), ed.cursor}, {'one two', 8}, 'then the kill')
    editor.undo(ed)
    T.eq(content(), '', 'then the first typing')
    editor.undo(ed)
    T.eq(content(), '', 'nothing more to undo')

    editor.backspace(ed)
    editor.move_left(ed)
    T.eq(OrderedMap.size(ed.undo), 0, 'no change, nothing to undo')

    -- kills one, two, three; then yanks back through them
    ed = editor.new()
    type_text 'one two three'
    editor.kill_prev_word(ed)
    editor.move_left(ed)
    editor.kill_prev_word(ed)
    editor.move_left(ed)
    editor.kill_prev_word(ed)
    T.eq(content(), '  ', 'all killed')
    editor.move_to_end(ed)
    editor.paste(ed)
    T.eq(content(), '  one', 'C-y the newest')
    editor.paste_older(ed)
    T.eq(content(), '  two', 'M-y the one before')
    editor.paste_older(ed)
    editor.paste_older(ed)
    T.eq({content(), ed.cursor}, {'  one', 6}, 'round to the newest')
    editor.undo(ed)
    T.eq(content(), '  three', 'undo steps back through M-y')
    editor.paste_older(ed)
    T.eq(content(), '  three', 'M-y only right after a yank')

    editor.reset(ed)
    T.eq(OrderedMap.size(ed.undo), 0, 'a new line starts with no undo')
    for i = 1, 150 do
        type_text(tostring(i % 10))
        editor.kill_prev_word(ed)
    end
    T.eq(OrderedMap.size(ed.undo), 100, 'undo is bounded')
    T.eq(OrderedMap.size(ed.kills), 60, 'so are kills')
    T.eq(OrderedMap.get(ed.kills, OrderedMap.last(ed.kills)), {0x30}, 'keeping the newest')

    -- the oldest kill held is the 91st, '1'; M-y wraps from it to the newest
    editor.paste(ed)
    for _ = 1, 59 do editor.paste_older(ed) end
    T.eq(content(), '1', 'M-y to the oldest kill held')
    editor.paste_older(ed)
    T.eq(content(), '0', 'then round to the newest')

    for _ = 1, 100 do editor.undo(ed) end
    T.eq(OrderedMap.size(ed.undo), 0, 'every change held undone')
    -- the paste and 60 M-y, then 39 of the kills and typing before them
    T.eq(content(), '1', 'back to before the oldest change held')
    editor.undo(ed)
    T.eq(content(), '1', 'and no further')
end)

T.case('editor: transposing words, case and the ends of history', function()
    boot {}
    local editor = T.require 'hub.ui.editor'
    local ed = editor.new()
    local function typed(text)
        editor.reset(ed)
        for _, c in utf8.codes(text) do editor.add(ed, c) end
    end
    local function at(text, i)
        typed(text)
        editor.move(ed, i)
    end

    at('one, two three', 6)
    editor.swap_words(ed)
    T.eq(editor.content(ed), 'two, one three', 'M-t swaps around the cursor')
    T.eq(ed.cursor, 9, 'and moves past them')
    typed 'one two  '
    editor.swap_words(ed)
    T.eq(editor.content(ed), 'two one  ', 'the last two at the end')
    at('one', 2)
    editor.swap_words(ed)
    T.eq({editor.content(ed), ed.cursor}, {'one', 2}, 'one word: nothing')

    at('hello wORLD', 1)
    editor.upcase_word(ed)
    T.eq({editor.content(ed), ed.cursor}, {'HELLO wORLD', 6}, 'M-u')
    editor.capitalize_word(ed)
    T.eq(editor.content(ed), 'HELLO World', 'M-c')
    at('ABC dÉF', 2)
    editor.downcase_word(ed)
    editor.downcase_word(ed)
    T.eq(editor.content(ed), 'Abc dÉf', 'M-l from the cursor, ASCII only')

    for _, line in ipairs {'first', 'second', 'third'} do
        typed(line)
        editor.next_line(ed, true)
    end
    typed 'draft'
    editor.oldest_history(ed)
    T.eq(editor.content(ed), 'first', 'M-< to the oldest')
    editor.newest_history(ed)
    T.eq(editor.content(ed), 'draft', 'M-> back to the draft')
    T.eq(T.require 'hub.lib.OrderedMap'.size(ed.history), 3, 'history unchanged')
end)

T.run()
