-- The input line: keys, prompts, typing modes and STATUSMSG, pastes, and
-- how a line being typed shows its formatting and where it would be cut.
--
-- Run with:  snowcone tests/hub/test-input.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local V = dofile(here .. '/viewlib.lua')(T, here)
local FakeTransport, fake_ncurses, ncurses, boot = V.FakeTransport, V.fake_ncurses, V.ncurses, V.boot
local key, type_text, status_bar, detail_text = V.key, V.type_text, V.status_bar, V.detail_text

T.case('the input line shows the cursor past 1024 cells', function()
    boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    HUB.state.ui.input.mode = 'command'
    editor.insert(control.editor(), string.rep('x', 3000) .. 'END')
    HUB.current.routes['ui.draw']()
    local found
    for _, win in ipairs(fake_ncurses.windows) do
        if win.kind == 'newpad' and win.h == 1 and fake_ncurses.row(win, 0):find('END', 1, true) then
            found = win
        end
    end
    T.ok(found, 'the end of the line is drawn')
    T.ok(found and found.w >= 3003, 'in a pad wide enough')
end)

T.case('the cursor stays on screen however narrow the input is', function()
    boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local width = tty_width
    local ok, err = pcall(function()
        HUB.state.ui.input.mode = 'command'
        editor.insert(control.editor(), string.rep('x', 60))
        -- down to one cell after the bar's 20 of mode and marker
        for _, w in ipairs {40, 30, 24, 23, 22, 21} do
            rawset(_G, 'tty_width', w)
            HUB.current.routes['ui.entry']('on_resize')
            for _, step in ipairs {'end', 'start', 'end'} do
                local ed = control.editor()
                if step == 'start' then editor.move_to_beg(ed) else editor.move_to_end(ed) end
                status_bar()
                local pad, bar
                for _, win in ipairs(fake_ncurses.windows) do
                    if win.kind == 'newpad' and win.h == 1 and rawget(win, 'left') then pad = win end
                    if win.kind == 'newwin' and win.h == 1 and win.w == w then bar = win end
                end
                local column = bar.x + pad.x - pad.left
                T.ok(bar.x <= column and column < w,
                    string.format('width %d, at the %s: cursor at column %d', w, step, column))
            end
        end
    end)
    rawset(_G, 'tty_width', width)
    HUB.current.routes['ui.entry']('on_resize')
    assert(ok, err)
end)

T.case('commands and chat lines keep apart histories', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    c:recv ':me!u@h JOIN #chan'
    c:take()
    key('/')
    type_text 'talk #chan'
    key('enter')
    for _, mode in ipairs {'t', 'a', 'M-t'} do
        key(mode)
        type_text('said ' .. mode)
        key('enter')
    end
    key('/')
    type_text 'nick other'
    key('enter')
    c:take()

    local function recall(start)
        key(start)
        local seen = {}
        for _ = 1, 5 do
            key('up')
            local text = editor.content(control.editor())
            if seen[#seen] ~= text then table.insert(seen, text) end
        end
        key('esc')
        return seen
    end
    T.eq(recall '/', {'nick other', 'talk #chan'}, 'a command recalls only commands')
    T.eq(recall 't', {'said M-t', 'said a', 'said t'}, 'talk recalls the lines of every talk mode')
    T.eq(recall 'a', {'said M-t', 'said a', 'said t'}, 'and so does action')

    -- a command recalled and abandoned leaves nothing for chat to recall
    key('/')
    key('up')
    key('esc')
    key('t')
    T.eq({editor.content(control.editor()), control.editor().at}, {'', nil}, 'chat starts on an empty line')
    key('up')
    T.eq(editor.content(control.editor()), 'said M-t', 'from its own history')
    key('esc')

    -- a filter has no history
    key('C-s')
    type_text 'needle'
    for _, k in ipairs {'up', 'down', 'M-<', 'M->'} do key(k) end
    T.eq(editor.content(control.editor()), 'needle', 'history keys do nothing in a filter')
    key('C-r')
    T.eq(control.editor().search, nil, 'nor does a search start')
    key('esc')
end)

T.case('down past the newest line keeps the line in history unsent', function()
    local c = boot()
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    c:recv ':me!u@h JOIN #chan'
    c:take()
    key('/')
    type_text 'talk #chan'
    key('enter')
    c:take()

    key('t')
    type_text 'for later'
    key('M-enter')
    type_text 'and more'
    key('down')
    T.eq(c:take(), {}, 'nothing sent')
    T.eq({editor.content(control.editor()), HUB.state.ui.input.mode}, {'', 'talk'}, 'an empty line, still talking')
    key('down')
    T.eq(OrderedMap.size(control.editor().history), 1, 'an empty line is not kept')
    type_text '  '
    key('M-enter')
    key('down')
    T.eq(OrderedMap.size(control.editor().history), 1, 'nor one of spaces and line breaks')
    T.eq(editor.content(control.editor()), '  \n', 'which stays')
    editor.reset(control.editor())
    type_text 'now'
    key('enter')
    key('t')
    key('up')
    key('up')
    T.eq(editor.content(control.editor()), 'for later\nand more', 'kept whole, behind the line sent')
    key('down')
    key('down')
    T.eq(editor.content(control.editor()), '', 'down from history only comes back')
    T.eq(OrderedMap.size(control.editor().history), 2, 'and keeps nothing')
    key('esc')

    -- a command kept goes to the command history
    key('/')
    type_text 'join #later'
    key('down')
    key('esc')
    key('/')
    key('up')
    T.eq(editor.content(control.editor()), 'join #later', 'command kept')
    key('esc')
end)

T.case('C-r searches history as it is typed', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    c:recv ':me!u@h JOIN #chan'
    key('/')
    type_text 'talk #chan'
    key('enter')
    for _, line in ipairs {'hello world', 'Hello Again', 'other thing', 'hello world'} do
        key('t')
        type_text(line)
        key('enter')
    end
    c:take()
    local function line()
        local ed = control.editor()
        return {editor.content(ed), ed.cursor}
    end

    -- the input line as drawn, and its underlined runs
    local function drawn()
        local bar = status_bar()
        local textbox
        for _, win in ipairs(fake_ncurses.windows) do
            if win.kind == 'newpad' and win.h == 1 then textbox = win end
        end
        return bar, fake_ncurses.row(textbox, 0), fake_ncurses.underlines(textbox, 0)
    end

    key('t')
    type_text 'abc'
    key('C-r')
    local bar, text, under = drawn()
    T.ok(bar:find(' search ', 1, true), 'searching shows')
    T.eq({text:match '^abc', under}, {'abc', {}}, 'nothing found yet')
    type_text 'o'
    T.eq(line(), {'hello world', 6}, 'the newest line with it, the cursor after it')
    bar, text, under = drawn()
    T.eq({bar:find("'o'", 1, true), text:match '^hello world', under}, {nil, 'hello world', {'o'}},
        'the query shows only underlined in the line')
    key('C-r')
    T.eq(line(), {'other thing', 2}, 'C-r an older one')
    key('C-r')
    T.eq(line(), {'Hello Again', 6}, 'and older, either case')
    key('backspace')
    T.eq(line(), {'other thing', 2}, 'backspace undoes the step')
    key('C-s')
    T.eq(line(), {'hello world', 6}, 'C-s a newer one')
    key('C-s')
    bar, text, under = drawn()
    T.eq({bar:find("no match 'o'", 1, true) ~= nil, text:match '^hello world', under}, {true, 'hello world', {'o'}}, 'none newer: the query shows, the last match stays')
    type_text 'r'
    T.eq({line(), control.editor().at}, {{'hello world', 10}, 4}, 'the line shown, if it has the longer query')
    type_text 'x'
    T.eq(select(3, drawn()), {'or'}, 'a query not found leaves the match it had')
    key('backspace')
    key('C-r')
    T.ok(status_bar():find("no match 'or'", 1, true), 'stepping passes lines the same as the one shown')

    key('esc')
    T.eq({line(), HUB.state.ui.input.mode, control.editor().search}, {{'abc', 4}, 'talk', nil}, 'Esc is back where it was')
    key('C-_')
    T.eq(line(), {'', 1}, 'with its undo')

    -- a capital makes the search match case
    key('C-r')
    type_text 'He'
    T.eq(line(), {'Hello Again', 3}, 'case matched')
    key('enter')
    T.eq(c:take(), {}, 'Enter takes the line without sending it')
    T.eq(control.editor().search, nil, 'and ends the search')
    key('enter')
    T.eq(c:take(), {'PRIVMSG #chan :Hello Again'}, 'the next Enter sends it')

    -- another key takes the line and then acts
    key('t')
    key('C-r')
    type_text 'other'
    key('C-e')
    type_text '!'
    T.eq(line(), {'other thing!', 13}, 'C-e took the line and went to its end')
    key('C-g')

    -- an empty search repeats the last
    key('t')
    key('C-r')
    key('C-r')
    T.eq(line(), {'other thing', 6}, 'the last search again')
    key('esc')
    key('esc')

    -- commands search their own history
    key('/')
    key('C-r')
    type_text 'hello'
    T.ok(status_bar():find("no match 'hello'", 1, true), 'never a chat line')
    key('C-g')
    key('C-r')
    type_text 'ch'
    T.eq(line(), {'talk #chan', 9}, 'but a command')
    key('esc')
    key('esc')
end)

T.case('keys reach input modes, views and commands', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    c:take()

    -- a command typed and run
    key('/')
    type_text 'talk #chan'
    key('enter')
    T.eq(HUB.state.ui.view, 'buffer', 'talk shows the buffer')
    T.eq(talk.target 'test', '#chan', 'target')

    -- talk mode sends to the shown buffer
    key('t')
    T.eq(HUB.state.ui.input.mode, 'talk', 'talk mode')
    type_text 'hi there'
    key('enter')
    local sent = c:take()
    T.eq(sent[#sent], 'PRIVMSG #chan :hi there', 'sent')
    key('t')
    key('up')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), 'hi there', 'chat goes into history')
    key('esc')

    -- action mode sends an action to the shown buffer
    key('a')
    T.eq(HUB.state.ui.input.mode, 'action', 'action mode')
    type_text 'waves'
    key('enter')
    sent = c:take()
    T.eq(sent[#sent], 'PRIVMSG #chan :\x01ACTION waves\x01', 'sent as an action')
    T.eq(HUB.state.ui.input.mode, nil, 'one line, then back')

    -- T sends a notice
    key('T')
    T.eq(HUB.state.ui.input.mode, 'notice', 'notice mode')
    type_text 'heads up'
    key('enter')
    sent = c:take()
    T.eq(sent[#sent], 'NOTICE #chan :heads up', 'sent as a notice')
    key('t')
    control.view_state 'buffer'.filter = 'kept'
    key('C-g')
    T.eq(HUB.state.ui.input.mode, nil, 'C-g leaves input mode')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), '', 'and drops the line')
    T.eq(control.view_state 'buffer'.filter, 'kept', 'but not the filter')
    control.view_state 'buffer'.filter = nil

    -- tab completes nicks in the channel
    c:recv ':srv 353 me = #chan :@me +alice'
    key('t')
    type_text 'ali'
    key('tab')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), 'alice', 'completed')
    key('esc')
    T.eq(HUB.state.ui.input.mode, nil, 'Esc leaves input mode')

    -- S-Tab completes from the last candidate
    c:recv ':srv 353 me = #chan :alfred'
    key('t')
    type_text 'al'
    key('S-tab')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), 'alice', 'last of alfred, alice')
    key('S-tab')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), 'alfred', 'then backward')

    -- M-Backspace kills a word, C-d deletes forward
    type_text ' and bob'
    key('M-backspace')
    key('C-a')
    key('C-d')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), 'lfred and ', 'edited')
    key('C-_') -- C-_
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), 'alfred and ', 'C-_ undoes')
    key('esc')

    -- M-a jumps to a buffer with activity
    T.require 'hub.features.chat'.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :ping'
    control.set_view 'console'
    key('M-a')
    T.eq({HUB.state.ui.view, talk.target 'test'}, {'buffer', 'bob'}, 'jumped')

    -- tab completes the nick a query is with
    key('t')
    type_text 'bo'
    key('tab')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), 'bob', 'completed in a query')
    key('esc')

    -- n steps through buffers in the buffer view, and C-n still steps views
    key('n')
    T.eq(talk.target 'test', '#chan', 'next buffer')
    key('p')
    T.eq(talk.target 'test', 'bob', 'previous buffer')
    key('C-n')
    T.ok(HUB.state.ui.view ~= 'buffer', 'C-n leaves the buffer view')
    control.set_view 'buffer'

    -- M-h shows the hidden messages of the buffer shown, and again
    -- hides them
    c:recv ':carol!c@h JOIN #chan'
    local chan = T.require 'hub.features.chat'.buffer('test', talk.target 'test')
    key('M-h')
    T.eq(control.view_state 'buffer'.showing[chan], true, 'showing')
    HUB.current.routes['ui.draw']()
    key('M-h')
    T.eq(control.view_state 'buffer'.showing[chan], nil, 'hidden again')

    -- F1 picks the first view of the rotation
    key('f1')
    T.eq(HUB.state.ui.view, control.rotation()[1], 'F1')
    HUB.current.routes['ui.draw']()
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('M-c-k closes the shown buffer, except while typing', function()
    local c = boot()
    local chat = T.require 'hub.features.chat'
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local editor = T.require 'hub.ui.editor'
    c:recv ':me!u@h JOIN #a'
    c:recv ':me!u@h JOIN #b'
    control.set_view 'buffer'
    talk.set_target('test', '#a')
    c:take()

    key('C-k')
    T.eq(talk.target 'test', '#a', 'C-k alone keeps the buffer')
    T.eq(c:take(), {}, 'C-k alone sends nothing')

    key('M-C-k')
    T.eq(c:take(), {'PART #a'}, 'parts the channel')
    T.eq(chat.buffer('test', '#a'), nil, 'the buffer is gone')
    T.eq(talk.target 'test', '#b', 'moves on')

    -- in an input mode the line stays with its buffer
    key('t')
    type_text 'hello'
    key('M-C-k')
    T.eq(editor.content(control.editor()), 'hello', 'keeps the line')
    T.eq(talk.target 'test', '#b', 'keeps the buffer')
    T.eq(c:take(), {}, 'nothing sent')
    key('C-g')

    key('M-C-k')
    T.eq(talk.target 'test', nil, 'none left')
    c:take()
    key('M-C-k')
    T.eq(c:take(), {}, 'with no buffer it does nothing')
end)

T.case('a prompt goes when its task is canceled', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        registration = {password = {prompt = 'server password'}},
        identity = {nick = 'me'},
    }}}}
    local input = HUB.state.ui.input
    T.eq(input.mode, 'password', 'prompting')
    T.require 'hub.net.manager'.disconnect 'test'
    T.eq(input.mode, nil, 'gone with its task')
    T.eq(input.prompts, {}, 'queue empty')
end)

T.case('C-s leaves a prompt in place', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        registration = {password = {prompt = 'server password'}},
        identity = {nick = 'me'},
    }}}}
    local control = T.require 'hub.ui.control'
    local input = HUB.state.ui.input
    T.eq(input.mode, 'password', 'prompting')
    type_text 'hunter'
    key('C-s')
    T.eq(input.mode, 'password', 'still prompting')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), 'hunter', 'answer kept')
    key('C-g')
    T.eq(input.mode, nil, 'C-g aborts it')
    T.eq(input.prompts, {}, 'queue empty')
end)

T.case('Tab adds nothing to the answer to a prompt', function()
    local c = boot()
    c:recv ':me!u@h JOIN #secret'
    local control = T.require 'hub.ui.control'
    local answer
    T.require 'hub.runtime.task'.spawn('ask', {net = 'test', owner = 'test'}, function(t)
        answer = t:prompt 'password'
    end)
    T.eq(HUB.state.ui.input.mode, 'password', 'prompting')
    key('tab')
    key('S-tab')
    T.eq(T.require 'hub.ui.editor'.content(control.editor()), '', 'no channel or nick')
    type_text 'hunter'
    key('tab')
    key('enter')
    T.eq(answer, 'hunter', 'as typed')
end)

T.case('C-s leaves a line being typed to someone in place', function()
    boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local input = HUB.state.ui.input
    for _, mode in ipairs {'talk', 'quiet', 'action', 'notice'} do
        control.set_input_mode(mode)
        type_text 'half a thought'
        key('C-s')
        T.eq(input.mode, mode, mode .. ': still typing')
        T.eq(editor.content(control.editor()), 'half a thought', mode .. ': the line kept')
        key('C-g')
    end
    -- a command line still gives way to the filter
    key('/')
    type_text 'who'
    key('C-s')
    T.eq(input.mode, 'filter', 'a command gives way')
end)

T.case('talk and action modes tell the buffer we are typing; quiet talk mode does not', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local c = fake.last()
    T.register(c, {caps = 'message-tags'})
    c:recv ':me!u@h JOIN #chan'
    c:take()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local clock = T.require 'hub.runtime.clock'
    local advance = T.stop_clock()
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    -- What the second's tick sends, but for its lag check's PING
    local function tick()
        T.require 'hub.runtime.bus'.emit('clock.tick', {now = clock.now()})
        local sent = {}
        for _, line in ipairs(c:take()) do
            if not line:find '^PING' then table.insert(sent, line) end
        end
        return sent
    end

    key('t')
    T.eq(tick(), {}, 'not on entering the mode')
    key('esc')
    T.eq(c:take(), {}, 'nor on leaving it before typing')
    key('t')
    type_text 'x'
    key('backspace')
    T.eq(c:take(), {'@+typing=active TAGMSG #chan', '@+typing=done TAGMSG #chan'}, 'a character typed and erased')
    key('esc')
    T.eq(c:take(), {}, 'and done only once')

    key('t')
    type_text 'hi'
    T.eq(c:take(), {'@+typing=active TAGMSG #chan'}, 'talk mode')
    advance(10)
    T.eq(tick(), {'@+typing=paused TAGMSG #chan'}, 'paused, on the tick')
    key('enter')
    T.eq(c:take(), {'PRIVMSG #chan hi'}, 'the message ends it')

    key('t')
    key('up')
    T.eq(tick(), {}, 'not for a line recalled from history')
    type_text '!'
    T.eq(c:take(), {'@+typing=active TAGMSG #chan'}, 'but once it is changed')
    key('C-_')
    T.eq(c:take(), {'@+typing=done TAGMSG #chan'}, 'done when undone back to the line recalled')
    type_text '?'
    key('down')
    T.eq(c:take(), {'@+typing=active TAGMSG #chan', '@+typing=done TAGMSG #chan'},
        'and when browsing on to the empty line being typed')
    key('esc')

    key('a')
    type_text 'waves'
    key('esc')
    T.eq(c:take(), {'@+typing=active TAGMSG #chan', '@+typing=done TAGMSG #chan'}, 'action mode, ended by Esc')

    key('M-t')
    T.eq(HUB.state.ui.input.mode, 'quiet', 'M-t')
    type_text 'shh'
    key('enter')
    key('T')
    type_text 'note'
    key('enter')
    T.eq(c:take(), {'PRIVMSG #chan shh', 'NOTICE #chan note'}, 'neither quiet talk nor notice mode')
end)

T.case('@ and + toggle sending the next line to STATUSMSG, per buffer', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local c = fake.last()
    T.register(c, {caps = 'message-tags', isupport = 'STATUSMSG=@'})
    c:recv ':me!u@h JOIN #chan'
    c:recv ':bob!b@h PRIVMSG me :hi'
    c:take()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'

    key('@')
    T.eq(talk.statusmsg 'test', '@', 'on')
    T.ok(status_bar():find(' @#chan ', 1, true), 'before the name')
    key('t')
    type_text 'ops only'
    T.ok(status_bar():find(' talk @ ', 1, true), 'in the input mode')
    T.eq(c:take(), {}, 'no typing notice')
    key('enter')
    T.eq(c:take(), {'PRIVMSG @#chan :ops only'}, 'sent behind the prefix')
    local buffer = chat.buffer('test', '#chan')
    ---@cast buffer -nil joined above
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local echo = OrderedMap.get(buffer.lines, OrderedMap.last(buffer.lines))
    T.eq(echo.msg.statusmsg, '@', 'shown in the channel, marked')
    T.eq(talk.statusmsg 'test', nil, 'for that line only')
    T.ok(not status_bar():find('@#chan', 1, true), 'and the name is plain again')

    -- lines waiting keep the settings until the last goes
    key('@')
    key('t')
    HUB.current.routes['ui.entry']('on_paste', 'one\ntwo')
    key('enter')
    T.eq(c:take(), {'PRIVMSG @#chan one'}, 'the first line behind the prefix')
    T.eq(talk.statusmsg 'test', '@', 'kept while a line waits')
    key('enter')
    T.eq(c:take(), {'PRIVMSG @#chan two'}, 'and the last')
    T.eq(talk.statusmsg 'test', nil, 'then cleared')

    -- Enter ending the mode clears them, whether or not a line went
    key('@')
    key('t')
    for _ = 1, 3 do key('M-enter') end
    key('enter')
    T.eq({c:take(), HUB.state.ui.input.mode, talk.statusmsg 'test'}, {{}, nil, nil},
        'nothing sent, the mode over and the prefix gone')

    key('@')
    key('+')
    T.eq(talk.statusmsg 'test', '@', 'a prefix the server lacks is refused')
    T.eq(#T.log_lines 'error', 1, 'with an error')

    talk.set_target('test', 'bob')
    T.eq(talk.statusmsg 'test', nil, 'each buffer has its own')
    key('@')
    T.eq(talk.statusmsg 'test', nil, 'a query takes none')
    talk.set_target('test', '#chan')
    T.eq(talk.statusmsg 'test', '@', 'back in the channel, still on')

    key('@')
    T.eq(talk.statusmsg 'test', nil, 'toggled off')
    key('@')
    key('t')
    key('C-g')
    T.eq(talk.statusmsg 'test', '@', 'C-g leaves the input mode but keeps it')
    key('t')
    key('esc')
    T.eq({HUB.state.ui.input.mode, talk.statusmsg 'test'}, {nil, nil}, 'Esc leaves the mode and clears it')
    T.ok(not status_bar():find('@#chan', 1, true), 'and the name is plain')

    key('@')
    chat.close('test', '#chan')
    chat.open('test', '#chan')
    talk.set_target('test', '#chan')
    T.eq(talk.statusmsg 'test', nil, 'closing a buffer forgets it')
end)

T.case('a whisper and a reply go out with their tags, for one line', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local c = fake.last()
    T.register(c, {caps = 'message-tags', isupport = 'STATUSMSG=@'})
    c:recv ':me!u@h JOIN #chan'
    c:recv '@msgid=m1 :alice!a@h PRIVMSG #chan :question'
    c:take()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    local question = chat.find(chat.buffer('test', '#chan'), 'm1').msg

    talk.set_reply('test', question)
    T.ok(status_bar():find('#chan ↩ alice', 1, true), 'shown after the name: ' .. status_bar())
    key('a')
    T.ok(status_bar():find(' action ↩ alice ', 1, true), 'and in the input mode')
    type_text 'answers'
    c:take() -- a reply's typing goes to the channel
    key('enter')
    T.eq(c:take(), {'@+reply=m1 PRIVMSG #chan :\x01ACTION answers\x01'}, 'an action answering it')
    T.eq(talk.settings 'test', {}, 'for that line only')

    talk.set_statusmsg('test', '@')
    talk.set_whisper('test', 'alice')
    T.eq(talk.settings 'test', {whisper = 'alice'}, 'a whisper ends the prefix')
    talk.set_statusmsg('test', '@')
    T.eq(talk.settings 'test', {prefix = '@'}, 'and the prefix the whisper')
    talk.set_whisper('test', 'alice')
    talk.set_reply('test', question)
    key('t')
    T.ok(status_bar():find(' talk → alice ↩ alice ', 1, true), 'both in the input mode')
    type_text 'psst'
    key('enter')
    T.eq(c:take(), {'@+channel-context=#chan;+reply=m1 PRIVMSG alice psst'}, 'a whispered reply')

    -- a tag the server refuses keeps the line, and the settings
    c:recv ':srv 005 me CLIENTTAGDENY=* :are supported'
    talk.set_whisper('test', 'alice')
    key('t')
    type_text 'refused'
    key('enter')
    T.eq(c:take(), {}, 'not sent')
    T.eq(HUB.state.ui.input.mode, 'talk', 'still typing')
    T.ok(T.log_lines('error')[1]:find('CLIENTTAGDENY', 1, true), 'saying why')
    key('esc')
    T.eq(talk.settings 'test', {}, 'Esc clears them')
end)

T.case('pastes keep their lines where the text takes them; an oversized one is reported', function()
    boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local ed = control.editor()

    -- a filter takes one line
    key('C-s')
    HUB.current.routes['ui.entry']('on_paste', 'say hi\nsecond line')
    T.eq(editor.content(ed), 'say hi', 'pasted up to the newline')
    T.eq(T.log_lines 'error', {'paste cut at its first line break'}, 'and says so')
    HUB.current.routes['ui.entry']('on_paste', ' more\r\n')
    T.eq(editor.content(ed), 'say hi more', 'a closing line break is no cut')
    T.eq(#T.log_lines 'error', 1, 'so not reported')
    HUB.current.routes['ui.entry']('on_paste', nil, 70000)
    T.eq(T.log_lines('error')[2], 'paste: a paste of 70000 bytes was discarded (limit 64 KiB)', 'reported')
    T.eq(editor.content(ed), 'say hi more', 'editor unchanged')
    key('esc')
    editor.reset(ed)

    -- a command line takes several
    key('/')
    type_text 'x'
    key('left')
    HUB.current.routes['ui.entry']('on_paste', '\none\r\n \t\r\n\r\rtwo\rth\0ree\n')
    T.eq(editor.content(ed), 'one\ntwo\nthreex', 'line breaks kept, blank lines, NULs and the last break dropped')
    T.eq(ed.before_cursor, 'one', 'the cursor at the end of the first line')
    T.eq(editor.waiting(ed), 2, 'two lines wait')

    -- a blank line waiting is skipped: not run, not remembered
    editor.reset(ed)
    HUB.current.routes['ui.entry']('on_paste', '\r\n \n')
    T.eq(editor.content(ed), '', 'a paste of nothing but breaks puts nothing in')
    type_text '  '
    key('M-enter')
    type_text 'nick other'
    key('enter')
    T.eq(HUB.state.ui.input.mode, 'command', 'a blank line skipped, the mode kept')
    T.eq(editor.content(ed), 'nick other', 'the next line up')
    key('up')
    T.eq(editor.content(ed), 'nick other', 'nothing went into history')
    key('esc')

    -- a filter takes no line breaks, from M-Enter or a yank
    key('C-s')
    key('M-enter')
    T.eq(editor.content(ed), '', 'M-Enter does nothing in a filter')
    key('esc')
    key('/')
    HUB.current.routes['ui.entry']('on_paste', 'a\nb')
    key('C-a')
    key('C-e')
    key('C-k')
    key('esc')
    editor.reset(ed)
    key('C-s')
    key('C-y')
    T.eq(editor.content(ed), ' b', 'a yank into a filter breaks no line')
    key('esc')
    key('/')

    editor.reset(ed)
    HUB.current.routes['ui.entry']('on_paste', 'a\xffb\xe2\x82')
    T.eq(editor.content(ed), 'a\u{FFFD}b\u{FFFD}\u{FFFD}', 'invalid UTF-8 replaced')

    editor.reset(ed)
    local start = os.clock()
    HUB.current.routes['ui.entry']('on_paste', string.rep('é', 16000))
    T.eq(editor.size(ed), 16000, 'a big paste whole')
    T.ok(os.clock() - start < 2, 'and quickly: ' .. (os.clock() - start))
    editor.undo(ed)
    T.eq(editor.content(ed), '', 'undone at once')
end)

T.case('several lines go one per Enter', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local ed = control.editor()
    c:recv ':me!u@h JOIN #chan'
    key('/')
    type_text 'talk #chan'
    key('enter')
    c:take()

    key('t')
    HUB.current.routes['ui.entry']('on_paste', 'first\nsecond\nthird')
    T.ok(status_bar():find('talk +2', 1, true), 'the lines waiting counted')
    key('enter')
    T.eq(c:take(), {'PRIVMSG #chan first'}, 'Enter sends the first line')
    T.eq(HUB.state.ui.input.mode, 'talk', 'and stays in talk mode')
    T.eq({ed.lines_before, ed.before_cursor, ed.lines_after}, {'', 'second', '\nthird'},
        'the cursor at the end of the next')

    -- M-Enter breaks a line
    type_text ' half'
    key('M-enter')
    type_text 'way'
    T.eq(editor.content(ed), 'second half\nway\nthird', 'a line broken')

    -- the cursor's line drawn as it will be seen, the rest as typed
    HUB.current.routes['ui.draw']()
    local row
    for _, win in ipairs(fake_ncurses.windows) do
        if win.kind == 'newpad' and win.h == 1 then row = fake_ncurses.row(win, 0) end
    end
    T.ok(row and row:find('second half␤way␤third', 1, true), 'each line break a ␤: ' .. tostring(row))

    -- C-a and C-e: the cursor's line, then the next one over
    key('C-a')
    T.eq({ed.before_cursor, ed.at_cursor}, {'', 'way'}, 'C-a to the start of the line')
    key('C-a')
    T.eq({ed.before_cursor, ed.at_cursor}, {'', 'second half'}, 'and again to the line before')
    key('C-e')
    T.eq({ed.before_cursor, ed.at_cursor}, {'second half', ''}, 'C-e to the end of the line')
    key('C-e')
    T.eq({ed.before_cursor, ed.at_cursor}, {'way', ''}, 'and again to the line after')
    key('C-e')
    key('C-e')
    T.eq({ed.before_cursor, ed.at_cursor}, {'third', ''}, 'no further than the end')

    -- C-u and C-k kill what C-a and C-e move over
    key('C-u')
    T.eq(editor.content(ed), 'second half\nway\n', 'C-u to the start of the line')
    key('C-u')
    T.eq(editor.content(ed), 'second half\n', 'and again the line before')
    key('C-y')
    T.eq(editor.content(ed), 'second half\nway\nthird', 'yanked back as one')
    key('C-a')
    key('C-a')
    key('C-k')
    T.eq(editor.content(ed), 'second half\n\nthird', 'C-k to the end of the line')
    key('C-k')
    T.eq(editor.content(ed), 'second half\n', 'and again the line after')
    key('C-y')
    T.eq(editor.content(ed), 'second half\nway\nthird', 'yanked back as one')

    key('enter')
    key('enter')
    T.eq(c:take(), {'PRIVMSG #chan :second half', 'PRIVMSG #chan way'}, 'each line by its own Enter')
    key('enter')
    T.eq(c:take(), {'PRIVMSG #chan third'}, 'the last')
    T.eq(HUB.state.ui.input.mode, nil, 'which ends talk mode')

    -- each line went into history on its own
    key('t')
    key('up')
    T.eq(editor.content(ed), 'third', 'history holds lines')
    key('esc')
    editor.reset(ed)

    -- empty lines never go out: a trailing one ends the mode with the line
    -- before it, and ones between are skipped with the line before them
    key('t')
    type_text 'last'
    key('M-enter')
    T.ok(not status_bar():find('+', 1, true), 'an empty line is not counted')
    key('enter')
    T.eq({c:take(), HUB.state.ui.input.mode}, {{'PRIVMSG #chan last'}, nil}, 'sent, and talk mode over')
    key('t')
    type_text 'a'
    key('M-enter')
    key('M-enter')
    type_text 'b'
    T.ok(status_bar():find('talk +1', 1, true), 'one line waits')
    key('enter')
    T.eq({c:take(), editor.content(ed)}, {{'PRIVMSG #chan a'}, 'b'}, 'the empty line went with the one before')
    key('C-a')
    key('M-enter')
    key('C-a')
    key('enter')
    T.eq({c:take(), editor.content(ed), HUB.state.ui.input.mode}, {{}, 'b', 'talk'},
        'Enter on an empty line drops it, sending nothing')
    key('enter')
    T.eq(c:take(), {'PRIVMSG #chan b'}, 'then the next')
end)

T.case('text drawn with its formatting shows a C1 control as a replacement, not raw', function()
    boot()
    local addircstr = T.require 'hub.ui.irc_formatting'
    local win = ncurses.newwin(1, 80)
    -- U+009B is CSI to a terminal that obeys C1 controls
    addircstr(win, 'a\u{9b}31mb\x02c\u{9c}')
    T.eq(fake_ncurses.row(win, 0), 'a\u{fffd}31mbc\u{fffd}', 'scrubbed')
    win = ncurses.newwin(2, 8)
    addircstr(win, 'one \u{9b}2J two', nil, {cols = 8, indent = 0})
    T.ok(not table.concat({fake_ncurses.row(win, 0), fake_ncurses.row(win, 1)}):find '\u{9b}', 'wrapped too')
end)

T.case('the line being typed shows its formatting, codes and all', function()
    boot()
    local addircstr = T.require 'hub.ui.irc_formatting'
    local calls
    rawset(ncurses, 'colorset', function(fore, back) table.insert(calls, fore .. ',' .. back) end)
    local function drawn(str, mark)
        calls = {}
        local win = ncurses.newwin(1, 80)
        local x = addircstr(win, str, {mark = mark, color = 7})
        return fake_ncurses.row(win, 0), x, table.concat(calls, ' ')
    end
    local text, x, sets = drawn('a\x0304,12b\x02c', 1)
    T.eq(text, 'a␃04,12b␂c', 'a glyph per code, its numbers as typed')
    T.eq(x, 1, 'the cursor after the first byte')
    T.eq(sets, '7,-1 9,12', 'the default is the mode color')
    T.eq(select(3, drawn('\x0399,04x', 0)), '7,-1 7,9', 'and so is 99')
    T.eq(select(2, drawn('a\x0304b', 3)), 3, 'the cursor among the digits')
    T.eq(select(2, drawn('ab', 2)), 2, 'the cursor at the end')
    T.eq(select(2, drawn('é\u{85}x', 4)), 2, 'C1 scrubbed, the cursor still by code point')
    T.eq((drawn('\x04FFc', 0)), '␄FFc', 'a short hex color shows its text')
    rawset(ncurses, 'colorset', nil)
end)

T.case('the marker of a cut falls between the bytes it is given', function()
    boot()
    local addircstr = T.require 'hub.ui.irc_formatting'
    local function drawn(str, mark, cut)
        local win = ncurses.newwin(1, 80)
        local x = addircstr(win, str, {mark = mark, color = 7, cut = cut})
        return fake_ncurses.row(win, 0), x
    end
    T.eq({drawn('abcd', 0, 2)}, {'ab|cd', 0}, 'the cursor before it')
    T.eq({drawn('abcd', 4, 2)}, {'ab|cd', 5}, 'the cursor after it')
    T.eq({drawn('abcd', 2, 2)}, {'ab|cd', 3}, 'the cursor on the first character lost')
    T.eq((drawn('a\x02b', 0, 1)), 'a|␂b', 'before a code')
    T.eq((drawn('\x0304ab', 0, 2)), '␃0|4ab', 'among the digits of a color')
    T.eq((drawn('abcd', 1)), 'abcd', 'no marker without a cut')
end)

T.case('a line too long for the server to relay whole shows where it is cut', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local editor = T.require 'hub.ui.editor'
    local function input_rows()
        HUB.current.routes['ui.draw']()
        local bar, line
        for i = #fake_ncurses.windows, 1, -1 do
            local win = fake_ncurses.windows[i]
            if win.h == 1 and win.kind == 'newwin' then bar = bar or fake_ncurses.row(win, 0) end
            if win.h == 1 and win.kind == 'newpad' then line = line or fake_ncurses.row(win, 0) end
        end
        return bar, line
    end
    local function typed(mode, text)
        control.set_input_mode(mode)
        local ed = control.editor()
        editor.reset(ed)
        editor.insert(ed, text)
        return input_rows()
    end

    -- :me!u@h PRIVMSG #chan :\r\n is 25 bytes of the 50
    c:recv ':srv 005 me LINELEN=50 :are supported'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    local function x(n) return string.rep('x', n) end

    local _, bar, line
    bar, line = typed('talk', x(25))
    T.eq(line, x(25), 'a line that just fits has no marker')
    T.ok(not bar:find(' talk -', 1, true), 'and no count')

    bar, line = typed('talk', x(30))
    T.eq(line, x(25) .. '|' .. x(5), 'the marker at the cut')
    T.ok(bar:find(' talk -5 ', 1, true), 'how far over')

    bar, line = typed('action', x(20))
    T.eq(line, x(16) .. '|' .. x(4), 'an action has less room')
    T.ok(bar:find(' action -4 ', 1, true), 'by what it adds')

    _, line = typed('notice', x(27))
    T.eq(line, x(26) .. '|x', 'NOTICE is a byte shorter than PRIVMSG')

    bar, line = typed('talk', x(24) .. 'é')
    T.eq(line, x(24) .. '|é', 'a character the cut would break goes whole')
    T.ok(bar:find(' talk -1 ', 1, true), 'and the count is of bytes')

    talk.set_statusmsg('test', '@')
    _, line = typed('talk', x(25))
    T.eq(line, x(24) .. '|x', 'a STATUSMSG prefix goes out too')
    talk.set_statusmsg('test', nil)

    -- what the server says of our mask moves the cut
    c:recv ':me!u@h CHGHOST user host'
    _, line = typed('talk', x(25))
    T.eq(line, x(19) .. '|' .. x(6), 'CHGHOST, whose source shows the old mask')
    c:recv ':srv 396 me a.b :is now your hidden host'
    _, line = typed('talk', x(25))
    T.eq(line, x(20) .. '|' .. x(5), 'a hidden host keeps the user')
    c:recv ':me!u@h PRIVMSG #chan :echo'
    _, line = typed('talk', x(25))
    T.eq(line, x(25), 'any line of ours shows the mask')

    c:recv ':srv BATCH +h chathistory #chan'
    c:recv '@batch=h :me!olduser@a.very.long.old.host PRIVMSG #chan :old'
    c:recv ':srv BATCH -h'
    _, line = typed('talk', x(25))
    T.eq(line, x(25), 'but not a line from history, with the mask of back then')

    _, line = typed('command', x(60))
    T.eq(line, x(60), 'a command has no marker')
    editor.reset(control.editor())
    control.set_input_mode()
end)

T.case('Enter leaves a line too long to reach others whole, unsent', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local editor = T.require 'hub.ui.editor'
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    c:recv ':srv 005 me LINELEN=50 :are supported'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    c:take()

    local function enter(mode, text)
        control.set_input_mode(mode)
        local ed = control.editor()
        editor.reset(ed)
        editor.insert(ed, text)
        key('enter')
        return ed
    end
    local long = string.rep('x', 26)
    for _, mode in ipairs {'talk', 'quiet', 'action', 'notice'} do
        local text = mode == 'notice' and long .. 'x' or long
        local history = OrderedMap.size(control.editor().history)
        local ed = enter(mode, text)
        T.eq(c:take(), {}, mode .. ': nothing goes out')
        T.eq(HUB.state.ui.input.mode, mode, mode .. ': still in the mode')
        T.eq(editor.content(ed), text, mode .. ': the line is kept')
        T.eq(OrderedMap.size(ed.history), history, mode .. ': and not in history yet')
    end
    local errors = T.log_lines 'error'
    T.eq(errors[#errors], 'not sent: the line is too long by 1 byte', 'says why')

    enter('talk', long)
    key('backspace')
    key('enter')
    T.eq(c:take(), {'PRIVMSG #chan ' .. string.rep('x', 25)}, 'shortened, it goes')
    T.eq(HUB.state.ui.input.mode, nil, 'and the mode ends')

    -- nothing to measure against, so the send's own rules apply
    talk.set_target('test', nil)
    local ed = enter('talk', long)
    T.eq(HUB.state.ui.input.mode, nil, 'without a buffer the line is not held')
    T.eq(editor.content(ed), '', 'as before')
end)

T.case('with our mask unknown, the room is for the longest', function()
    local c = boot()
    local irc_model = T.require 'hub.net.irc'
    local irc = HUB.state.nets.test.irc ---@type hub.Irc
    -- :me! PRIVMSG #chan :\r\n is 22 bytes, around user@host
    T.eq(irc_model.text_room(irc, 'PRIVMSG', '#chan'), 512 - 22 - (10 + 1 + 63), 'by default')
    c:recv ':srv 005 me USERLEN=12 HOSTLEN=20 :are supported'
    T.eq(irc_model.text_room(irc, 'PRIVMSG', '#chan'), 512 - 22 - (12 + 1 + 20), 'by what the server says')
end)

T.case('the formatting palette puts codes in at the cursor', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local editor = T.require 'hub.ui.editor'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'

    key('M-p')
    T.eq(control.detail() and control.detail().kind, 'format', 'M-p opens it')
    local function click(label)
        local y = 0
        for row in detail_text():gmatch '[^\n]*' do
            local x = row:find(label, 1, true)
            if x then
                HUB.current.routes['ui.entry']('on_mouse', y, x, false)
                return
            end
            y = y + 1
        end
        error('no ' .. label)
    end
    local function line() return editor.content(control.editor()) end

    T.ok(detail_text():find('at the cursor: plain', 1, true), 'plain to begin with')
    local pad = V.detail_pad()
    for y = 0, pad.y do
        local edge = pad.style[y] and pad.style[y][1]
        T.ok(not edge or edge[2] == -1, 'no color at the edge of the screen, row ' .. y)
    end
    click '[bold]'
    T.eq(HUB.state.ui.input.mode, 'talk', 'a click starts talking')
    click ' red '
    type_text '5 apples'
    T.eq(line(), '\x02\x03045 apples', 'two digits, so a typed digit stays text')
    T.ok(detail_text():find('at the cursor: bold, red', 1, true), 'the cursor is in bold red')

    click 'background: default'
    click ' blue '
    T.eq(line(), '\x02\x03045 apples\x0304,02', 'the background keeps the text color')
    T.ok(detail_text():find('[text: red|background: blue]', 1, true), 'the switch shows both')
    click ' green '
    T.eq(line(), '\x02\x03045 apples\x0304,03', 'picking again changes the code before the cursor')
    click 'text: red'
    click ' yellow '
    T.eq(line(), '\x02\x03045 apples\x0308,03', 'and keeps its background')
    key('C-_') -- C-_
    key('C-_')
    T.eq(line(), '\x02\x03045 apples\x0304,02', 'each pick undoes alone')
    type_text ' x'
    click ' white '
    click 'background: blue'
    click ' black '
    T.eq(line():sub(-14), '\x0304,02 x\x0300,01', 'text then background: one code')
    click 'text: white'
    key('home')
    key('right')
    type_text ',x'
    key('left')
    key('left')
    click ' green '
    T.eq(line():sub(1, 9), '\x02\x0303,99,x', 'before a comma, the background goes in too')
    key('C-_') -- C-_: one click is one undo
    T.eq(line():sub(1, 4), '\x02,x\x03', 'undone at once')

    -- the input line draws it formatted
    HUB.current.routes['ui.draw']()
    local textbox
    for _, win in ipairs(fake_ncurses.windows) do
        if win.kind == 'newpad' and win.h == 1 then textbox = win end
    end
    T.ok(fake_ncurses.row(textbox, 0):find('␂,x␃045 apples', 1, true), 'shown with its glyphs')

    key('M-p')
    T.eq(control.detail(), nil, 'M-p closes it')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('C-x and a letter formats what is typed next', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local editor = T.require 'hub.ui.editor'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    key 't'
    local function line() return editor.content(control.editor()) end
    -- the line after keys typed into text, the cursor at | or its end
    local function after(text, ...)
        local ed = control.editor()
        local before, rest = text:match '^(.-)|(.*)$'
        editor.reset(ed)
        editor.insert(ed, (before or text) .. (rest or ''))
        editor.move(ed, utf8.len(before or text) + 1)
        for _, k in ipairs {...} do key(k) end
        return line()
    end

    for letter, code in pairs {b = '\x02', i = '\x1d', u = '\x1f', s = '\x1e', m = '\x11', r = '\x16'} do
        T.eq(after('a', 'C-x', letter, 'z'), 'a' .. code .. 'z', letter)
        T.eq(after('a', 'C-x', letter, 'C-x', letter), 'a', letter .. ' twice leaves nothing')
    end
    T.eq(after('\x02a', 'C-x', 'b'), '\x02a\x02', 'bold ended')
    T.eq(after('\x02a', 'C-x', 'p'), '\x02a\x02', 'as plain ends it alone')
    T.eq(after('\x02\x0304a', 'C-x', 'p'), '\x02\x0304a\x0f', 'and more at once')
    T.eq(after('a', 'C-x', 'p'), 'a', 'nothing to end')
    T.eq(after('\x034', 'C-x', 'b', '5'), '\x02\x03045', 'a color after the styles, in two digits')
    T.eq(after('\x030|4a', 'C-x', 'b'), '\x02\x0304a', 'from inside a code')
    key 'C-_'
    T.eq(line(), '\x0304a', 'undone at once')

    -- text after the cursor isn't taken into a code
    T.eq(after('\x0304,\x02|5', 'C-x', 'b'), '\x0304,\x02\x025', 'a digit kept from the comma')
    T.eq(after('\x0304,\x02|5', 'C-x', 'b', 'C-x', 'b'), '\x0304,\x025', 'the separator is replaced')
    T.eq(after('\x04ff\x02|0000', 'C-x', 'b'), '\x04ff\x02\x020000', 'or from hex digits')
    T.eq(after('\x02|,5', 'C-x', 'b'), ',5', 'nothing when nothing takes it')

    after('a', 'C-x')
    T.ok(status_bar():find('C-x', 1, true), 'the bar shows it waits')
    key 'z'
    T.eq(line(), 'a', 'another key does nothing')
    key 'z'
    T.eq(line(), 'az', 'and ends the wait')
    T.ok(not status_bar():find('C-x', 1, true), 'on the bar too')

    -- a click ends the wait too, whether or not it hits anything
    after('a', 'C-x')
    HUB.current.routes['ui.entry']('on_mouse', 0, 0, false)
    T.ok(not status_bar():find('C-x', 1, true), 'not waiting after a click')
    key 'b'
    T.eq(line(), 'ab', 'the next key is text')

    -- the keys are listed only where they act
    key 'M-?'
    T.ok(detail_text():find('after C-x', 1, true), 'listed while talking')
    T.ok(detail_text():find('While picking a color', 1, true), 'and the picking keys')
    control.close_detail()

    -- a filter takes no formatting
    editor.reset(control.editor())
    control.start_filter 'buffer'
    key 'M-?'
    T.ok(detail_text():find('While typing', 1, true), 'the typing keys in a filter')
    T.ok(not detail_text():find('after C-x', 1, true), 'without the style keys')
    T.ok(not detail_text():find('While picking a color', 1, true), 'or the picking keys')
    control.close_detail()
    key 'C-x'
    key 'b'
    T.eq(line(), 'b', 'typed into a filter')
end)

T.case('what each input mode takes', function()
    boot()
    local control = T.require 'hub.ui.control'
    local input_modes = T.require 'hub.ui.input_modes'
    local names = {lines = {}, formatting = {}, sends = {}, typing = {}, history = {}}
    for mode in pairs(input_modes) do
        control.set_input_mode(mode)
        T.eq(control.input_mode(), input_modes[mode], mode .. ' is found')
        for trait, modes in pairs(names) do
            if input_modes[mode][trait] then table.insert(modes, mode) end
        end
    end
    control.set_input_mode()
    T.eq(control.input_mode(), nil, 'none outside a mode')
    for _, modes in pairs(names) do table.sort(modes) end
    local talking = {'action', 'notice', 'quiet', 'talk'}
    local text = {'action', 'command', 'notice', 'quiet', 'talk'}
    T.eq(names, {lines = text, formatting = text, history = text, sends = talking, typing = {'action', 'talk'}},
        'a filter and a password are one plain line, never recalled')
end)

T.case('key layers end by the same rules', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    key 't'
    type_text 'hello'
    key 'enter'
    local enter <const> = {style = {'C-x'}, color = {'C-x', 'c'}, search = {'C-r', 'h'}}
    local function click(y) HUB.current.routes['ui.entry']('on_mouse', y, 0, false) end
    local function line() return editor.content(control.editor()) end
    local function on() return (control.layer() or {}).name end
    local function start(name)
        control.close_detail()
        control.set_input_mode 'talk'
        editor.reset(control.editor())
        type_text 'a'
        for _, k in ipairs(enter[name]) do key(k) end
        T.eq(on(), name, name .. ' is on')
        detail_text()
    end

    for name in pairs(enter) do
        local kept = name == 'search' and 'hello' or 'a'
        -- a key it doesn't bind ends it and acts
        start(name)
        key 'home'
        T.eq({on(), control.editor().cursor, line()}, {nil, 1, kept}, name .. ': home acts')
        start(name)
        key 'f1'
        T.eq({on(), HUB.state.ui.view}, {nil, control.rotation()[1]}, name .. ': so does a global key')
        control.set_view 'buffer'

        -- Esc and C-g end it alone
        for _, k in ipairs {'esc', 'C-g'} do
            start(name)
            key(k)
            T.eq({on(), line(), HUB.state.ui.input.mode}, {nil, 'a', 'talk'}, name .. ': ' .. k .. ' keeps the line')
        end

        start(name)
        click(tty_height - 2)
        T.eq({on(), line()}, {nil, 'a'}, name .. ': a click ends it, the line as it was')
        key 'C-_'
        T.eq(line(), '', name .. ': and its undo')

        start(name)
        control.set_input_mode()
        T.eq({on(), control.editor().search}, {nil, nil}, name .. ': as does the end of the mode')

        start(name)
        control.add_prompt {task = -1, label = 'x'}
        T.eq(on(), name, name .. ': not a prompt nothing waits for')
        local task = T.require 'hub.runtime.task'
        local alive = task.alive
        ---@diagnostic disable-next-line: duplicate-set-field
        task.alive = function() return true end
        control.add_prompt {task = -1, label = 'x'}
        T.eq({on(), HUB.state.ui.input.mode}, {nil, 'password'}, name .. ': a prompt ends it')
        task.alive = alive
        control.check_prompts()
        T.eq({on(), HUB.state.ui.input.mode, line()}, {nil, 'talk', 'a'}, name .. ': and the line is back as it was')
        type_text 'z'
        T.eq(line(), 'az', name .. ': to type in')
    end

    -- a click in the palette keeps the picking
    start 'color'
    click(0)
    T.eq(on(), 'color', 'still picking')
    key 'esc'
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('C-x c picks a color in the palette from the keyboard', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local editor = T.require 'hub.ui.editor'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    key 't'
    local function line() return editor.content(control.editor()) end
    local function pick(text, ...)
        editor.reset(control.editor())
        editor.insert(control.editor(), text)
        key 'C-x'
        key 'c'
        detail_text()
        for _, k in ipairs {...} do
            key(k)
            detail_text()
        end
        return line()
    end

    T.eq(pick('a', '4', 'enter'), 'a\x0304', 'by number')
    T.eq(control.detail(), nil, 'the palette it opened closes')
    T.eq(pick('a', '1', '2', 'enter', '5'), 'a\x03125', 'two digits, then text again')
    T.eq(pick('a', '1', '2', '3', 'enter'), 'a\x0303', 'a third starts over')
    T.eq(pick('a', 'right', 'right', 'left', 'enter'), 'a\x0301', 'by the arrows')
    T.eq(pick('a', 'left', 'enter'), 'a\x0300', 'from the first, no further')
    T.eq(pick('a', '4', '0', 'down', 'enter'), 'a\x0352', 'a row down')
    T.eq(pick('a', '4', '0', 'up', 'enter'), 'a\x0328', 'and up')
    T.eq(pick('a', '9', '8', 'down', 'enter'), 'a\x0398', 'none below the last')
    T.eq(pick('a', 'tab', '2', 'enter'), 'a\x0399,02', 'a background')
    T.eq(pick('\x0304a', 'd'), '\x0304a\x0f', 'the default')
    T.eq(pick('\x02\x0304a', 'd'), '\x02\x0304a\x0399', 'keeping a style')
    T.eq(pick('a\x0304', '2', 'enter'), 'a\x0302', 'in place of the one before')
    T.eq(pick('a\x0304\x02', '2', 'enter'), 'a\x02\x0302', 'with a style between')
    T.eq(pick('a\x04ff0000', '2', 'enter'), 'a\x0302', 'or a hex one')
    T.eq(pick('\x04ff0000a', 'tab', '2', 'enter'), '\x04ff0000a\x0399,02\x04FF0000', 'a hex color keeps')
    T.eq(pick('a\x0304', 'enter'), 'a\x0304', 'it starts from the one at the cursor')
    T.eq(pick('a', '4', 'esc'), 'a', 'Esc stops')
    T.eq(HUB.state.ui.input.mode, 'talk', 'still talking')
    T.eq(control.detail(), nil, 'closed')
    T.eq(pick('ab', '4', 'home'), 'ab', 'another key stops')
    T.eq(control.editor().cursor, 1, 'and acts')

    -- text after the cursor stays text
    local function pick_before(text, rest)
        editor.reset(control.editor())
        editor.insert(control.editor(), text .. rest)
        editor.move(control.editor(), utf8.len(text) + 1)
        for _, k in ipairs {'C-x', 'c', '4', 'enter'} do key(k) end
        return line()
    end
    T.eq(pick_before('a', ',5'), 'a\x0304,99,5', 'a comma')
    key 'backspace'
    T.eq(line(), 'a,5', 'and Backspace takes back all of the pick')
    pick_before('', ',x')
    key 'right'
    key '5'
    T.eq(line(), '\x0304,99,5x', 'a digit typed after the comma stays text')
    T.eq(pick_before('a', '5'), 'a\x03045', 'a digit')
    T.eq(pick_before('\x0400ff00,0000ff', ',5'), '\x04000000,0000FF\x0304\x02\x02,5', 'on a hex background')
    T.eq(pick_before('\x04ff0000,00ff00a', ',5'), '\x04ff0000,00ff00a\x0304\x02\x02,5', 'from before')

    -- a paste ends the picking
    pick('a', '4')
    HUB.current.routes['ui.entry']('on_paste', '12')
    T.eq(line(), 'a12', 'pasted')
    T.eq(control.detail(), nil, 'and closed')

    -- so does showing something else, for good
    pick('a', '4')
    control.open_detail('nick', 'test', {name = 'bob'})
    control.back_detail()
    T.eq(control.detail().kind, 'format', 'back at the palette')
    type_text 'b'
    T.eq(line(), 'ab', 'not picking')
    control.close_detail()

    -- and the end of the line
    key 'M-p'
    pick('a', '4')
    control.set_input_mode()
    key 't'
    type_text 'b'
    T.eq(line(), 'b', 'nor for the next one')
    key 'M-p'

    -- the pick shows, and stays in sight in a pane too short for it all
    pick('a', '9', '8')
    T.ok(detail_text():find('[]', 1, true), 'in brackets')
    T.ok(detail_text():find('98 color 98', 1, true), 'and by number')
    T.ok(status_bar():find('color', 1, true), 'on the bar')
    T.ok(control.detail().scroll == control.detail().max_scroll, 'scrolled to')
    key 'esc'

    -- M-p leaves the palette, whoever opened it
    T.eq(pick('a', '4', 'M-p'), 'a', 'nothing put in')
    T.eq(control.detail(), nil, 'closed when picking opened it')
    control.open_detail('nick', 'test', {name = 'bob'})
    pick('a', 'M-p')
    T.eq(control.detail().kind, 'nick', 'back to what the pane showed')
    control.close_detail()
    key 'M-p'
    pick('a', 'M-p')
    T.eq(control.detail(), nil, 'and when it was open already')

    -- a cursor inside a code has the whole code's color
    editor.reset(control.editor())
    editor.insert(control.editor(), '\x0312')
    key 'left'
    key 'C-x'
    key 'c'
    T.ok(detail_text():find('at the cursor: light blue', 1, true), 'in words')
    T.ok(detail_text():find('12 light blue', 1, true), 'and the pick starts from it')
    key 'enter'
    T.eq(line(), '\x0312', 'taking it changes nothing')

    -- a palette already open stays
    key 'M-p'
    pick('a', '4', 'enter')
    T.eq(control.detail().kind, 'format', 'left open')
    T.ok(not detail_text():find('[]', 1, true), 'nothing picked')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

-- How cmdline sees a command line, cursor at the end unless given: each
-- span as role[text], then the placeholders, after a bar when there is one
local function look_of(text, cursor)
    local cmdline = T.require 'hub.ui.cmdline'
    local look = cmdline.decorate(text, cursor or #text)
    local parts = {}
    for _, s in ipairs(look.spans) do
        table.insert(parts, s.role .. '[' .. text:sub(s.lo, s.hi) .. ']')
    end
    local ghosts = {}
    for _, g in ipairs(look.ghosts) do
        table.insert(ghosts, (g.optional and '?' or '') .. g.label .. (g.repeats and '*' or ''))
    end
    if ghosts[1] then
        table.insert(parts, (look.ghost_sep and '| ' or '') .. table.concat(ghosts, ' '))
    end
    return table.concat(parts, ' ')
end

T.case('a command line shows its command, arguments and what is still to type', function()
    boot()
    T.eq(look_of 'msg', 'good[msg] | target text', 'a known command, its arguments to come')
    T.eq(look_of 'msg ', 'good[msg] sep[ ] target text', 'after a space')
    T.eq(look_of 'msg bo', 'good[msg] sep[ ] plain[bo] | text', 'a word fills its place')
    T.eq(look_of 'msg  bob hi \x02there', 'good[msg] sep[  ] plain[bob] sep[ ] text[hi \x02there]',
        'spaces are one bar; message text as typed')
    T.eq(look_of '  msg', 'plain[  ] good[msg] | target text', 'spaces before')
    T.eq(look_of 'kickban bob', 'good[kickban] sep[ ] plain[bob] | ?reason', 'optional')
    T.eq(look_of 'msg :bob hi', 'good[msg] sep[ ] bad[:bob] sep[ ] text[hi]', 'a word before the last parameter')
    T.eq(look_of 'msg :bob', 'good[msg] sep[ ] plain[:bob] | text', 'plain while typed')
    T.eq(look_of 'op a b', 'good[op] sep[ ] plain[a b] | ?nick*', 'repeating, in a rest')
    T.eq(look_of 'op a ', 'good[op] sep[ ] plain[a ] ?nick*', 'a space ending a rest, no bar')
    T.eq(look_of 'quote', 'good[quote] | ?@tags command ?arguments', 'a raw line to come')
    T.eq(look_of 'quote PRIVMSG ', 'good[quote] sep[ ] plain[PRIVMSG] sep[ ] ?arguments', 'the tags passed by')
    T.eq(look_of 'quote @a=b', 'good[quote] sep[ ] plain[@a=b] | command ?arguments', 'or given')
    T.eq(look_of 'quote PRIVMSG #c :hi  there ',
        'good[quote] sep[ ] plain[PRIVMSG] sep[ ] plain[#c] sep[ ] plain[:hi  there ]',
        'a word each, until the one after a colon')
    T.eq(look_of 'quote :x', 'good[quote] sep[ ] bad[:x] | ?arguments', 'a source, which it sends none of')
    T.eq(look_of 'quote @a :x', 'good[quote] sep[ ] plain[@a] sep[ ] bad[:x] | ?arguments', 'after tags too')
    T.eq(look_of 'quote PRIV_', 'good[quote] sep[ ] plain[PRIV_] | ?arguments', 'a command being typed')
    T.eq(look_of 'quote PRIV_ ', 'good[quote] sep[ ] bad[PRIV_] sep[ ] ?arguments', 'not of letters and digits')
    T.eq(look_of 'quote @a; ', 'good[quote] sep[ ] bad[@a;] sep[ ] command ?arguments', 'a tag without a key')

    T.eq(look_of "addwatch beep 'a b'", "good[addwatch] sep[ ] plain[beep] sep[ ] plain['a b'] | ?color ?[no]flash",
        'options in any order, and those still to give')
    T.eq(look_of "addwatch red bogus nobeep ", 'good[addwatch] sep[ ] plain[red] sep[ ] bad[bogus] sep[ ] '
        .. "plain[nobeep] sep[ ] 'pattern'|filter ?[no]flash", 'one that is no option')
    T.eq(look_of "addwatch 'a' beep nobeep 'b' ", "good[addwatch] sep[ ] plain['a'] sep[ ] plain[beep] sep[ ] "
        .. "plain[nobeep] sep[ ] plain['b'] sep[ ] ?color ?[no]flash", 'the last of each wins')
    T.eq(look_of "addwatch red'x' ", "good[addwatch] sep[ ] plain[red] plain['x'] sep[ ] ?[no]beep ?[no]flash",
        'a pattern against a word')
    T.eq(look_of "addwatch 'open", "good[addwatch] sep[ ] plain['open] | 'pattern'|filter ?color ?[no]beep ?[no]flash",
        'a pattern still being typed')
    local bad_pattern = T.require 'hub.lib.matching'.kind == 'pcre2' and '(' or '[a'
    T.eq(look_of("addwatch '" .. bad_pattern .. "'"),
        "good[addwatch] sep[ ] bad['" .. bad_pattern .. "'] | 'pattern'|filter ?color ?[no]beep ?[no]flash",
        'a pattern that does not compile, at once')
    T.command "addwatch 'a'"
    T.command "addwatch 'b' red nobeep"
    T.eq(look_of 'editwatch 2', "good[editwatch] sep[ ] plain[2] | ?'b' ?red ?nobeep ?[no]flash",
        'a watch to change, as it is now')
    T.eq(look_of 'editwatch 2 blue', "good[editwatch] sep[ ] plain[2] sep[ ] plain[blue] | ?'b' ?nobeep ?[no]flash",
        'what is given in place of how it is')
    T.eq(look_of 'editwatch 3', "good[editwatch] sep[ ] plain[3] | ?'pattern'|filter ?color ?[no]beep ?[no]flash",
        'one that may be, being typed')
    T.eq(look_of 'editwatch 3 red', "good[editwatch] sep[ ] bad[3] sep[ ] plain[red] | ?'pattern'|filter "
        .. '?[no]beep ?[no]flash', 'one there is not')
    T.eq(look_of 'delwatch 3 ', 'good[delwatch] sep[ ] bad[3] plain[ ]', 'nor to remove')
    T.eq(look_of 'editwatch 0x2 ',
        "good[editwatch] sep[ ] bad[0x2] sep[ ] ?'pattern'|filter ?color ?[no]beep ?[no]flash", 'a number as $i reads one')
    T.command [[addwatch "it's"]]
    T.eq(look_of 'editwatch 3', [[good[editwatch] sep[ ] plain[3] | ?"it's" ?color ?[no]beep ?[no]flash]],
        'a pattern in the quotes it can be typed in')
    T.eq(look_of 'editwatch 1 filter',
        'good[editwatch] sep[ ] plain[1] sep[ ] bad[filter] | '
        .. "?'a' ?color ?[no]beep ?[no]flash", 'no filter to take')
    T.require 'hub.ui.control'.set_filter('cliconn', 'badguy')
    T.eq(look_of 'editwatch 1 filter',
        'good[editwatch] sep[ ] plain[1] sep[ ] plain[filter] | ?color ?[no]beep ?[no]flash', 'the filter set')
    T.require 'hub.ui.control'.set_filter('cliconn', nil)
    T.eq(look_of 'spell bogus', 'good[spell] sep[ ] plain[bogus]', 'a word, nothing to come')

    T.eq(look_of 'ms', 'plain[ms]', 'the start of a command, being typed')
    T.eq(look_of('ms', 0), 'plain[ms]', 'the cursor at its start')
    T.eq(look_of 'ms bob', 'bad[ms] plain[ bob]', 'unknown once past it')
    T.eq(look_of 'zz', 'bad[zz]', 'nor the start of one')
    T.eq(look_of 'zz@test x', 'bad[zz@test] plain[ x]', 'a network named and all')
    T.eq(look_of '@test x', 'bad[@test] plain[ x]', 'or no name before it')

    T.eq(look_of 'delwatch x', 'good[delwatch] sep[ ] plain[x]', 'a word that may still become right')
    T.eq(look_of 'delwatch x ', 'good[delwatch] sep[ ] bad[x] plain[ ]', 'and once past it')
    T.eq(look_of 'whois a b  c', 'good[whois] sep[ ] plain[a] sep[ ] bad[b  c]', 'what is left over is one')
    T.eq(look_of 'quit now', 'good[quit] sep[ ] bad[now]', 'arguments to a command with none')

    T.eq(look_of 'msg@test bob', 'good[msg] good[@test] sep[ ] plain[bob] | text', 'a network named')
    T.eq(look_of 'msg@te', 'good[msg] plain[@te] | target text', 'one being typed')
    T.eq(look_of 'msg@nope ', 'good[msg] bad[@nope] sep[ ] target text', 'no such network')
    T.eq(look_of 'reload@test', 'good[reload] bad[@test] | ?file', 'a command that takes none')
    T.eq(look_of '', '', 'nothing')

    T.boot {ui = true}
    T.eq(look_of 'whois', 'warn[whois] | nick', 'a network command with no network')
end)

T.case('a /mode line shows an argument for each change that takes one', function()
    local c = boot()
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=beIq,k,flj,imnpst :are supported'
    T.eq(look_of 'mode', 'good[mode] | ?modes', 'the modes to come')
    T.eq(look_of 'mode +ooo', 'good[mode] sep[ ] plain[+ooo] | nick nick nick', 'one each')
    T.eq(look_of 'mode +oo a ', 'good[mode] sep[ ] plain[+oo] sep[ ] plain[a] sep[ ] nick', 'as they are given')
    T.eq(look_of 'mode +ob-k alice', 'good[mode] sep[ ] plain[+ob-k] sep[ ] plain[alice] | mask key',
        'by what each is')
    T.eq(look_of 'mode +l-l+j', 'good[mode] sep[ ] plain[+l-l+j] | limit +j', 'a limit unset takes none')
    T.eq(look_of 'mode +nt', 'good[mode] sep[ ] plain[+nt]', 'none')
    T.eq(look_of 'mode +bq', 'good[mode] sep[ ] plain[+bq] | ?mask ?mask', 'lists to show, or to set')
    T.eq(look_of 'mode +bq a', 'good[mode] sep[ ] plain[+bq] sep[ ] plain[a] | mask', 'set, once one is given')
    T.eq(look_of 'mode +', 'good[mode] sep[ ] plain[+]', 'no letter yet')
    T.eq(look_of 'mode +- ', 'good[mode] sep[ ] bad[+-] plain[ ]', 'nor after')
    T.eq(look_of 'mode +f', 'good[mode] sep[ ] plain[+f] | +f', 'another mode as its change')
    T.eq(look_of 'mode +nZt', 'good[mode] sep[ ] plain[+n] bad[Z] plain[t]', 'a letter the network lacks')
    T.eq(look_of 'mode +o a b  c', 'good[mode] sep[ ] plain[+o] sep[ ] plain[a] sep[ ] bad[b  c]',
        'arguments past the changes as one')
end)

T.case('a command line shows nothing wrong and nothing required to come just when Enter takes it', function()
    local c = boot()
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=beIq,k,flj,imnpst :are supported'
    c:recv ':me!u@h JOIN #chan'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    talk.set_target('test', '#chan')
    local bad_pattern = T.require 'hub.lib.matching'.kind == 'pcre2' and '(' or '[a'
    T.command "addwatch 'one'"

    -- the cursor elsewhere, so no word is still being typed
    local function shows_fine(text)
        local look = cmdline.decorate(text, -1)
        for _, span in ipairs(look.spans) do
            if span.role == 'bad' or span.role == 'warn' then return false end
        end
        for _, ghost in ipairs(look.ghosts) do
            if not ghost.optional then return false end
        end
        return true
    end
    local function taken(text)
        local before = #T.log_lines 'error'
        cmdline.execute(text)
        return #T.log_lines 'error' == before
    end
    for _, text in ipairs {
        "addwatch 'a'", "addwatch 'a' red beep", "addwatch 'a' beep nobeep 'b'", "addwatch red'x'",
        "addwatch '" .. bad_pattern .. "'", "addwatch bogus 'a'", 'addwatch filter', 'addwatch red',
        "addwatch 'a' 2", "addwatch 'open", "addwatch beep,red 'a'",
        'editwatch 1 red', "editwatch 1 'b' noflash", 'editwatch 1 bogus',
        'mode +o a', 'mode +o', 'mode +bq', 'mode +bq a', 'mode +bq a b', 'mode +', 'mode +Z', 'mode +o a b',
        'mode +nt', 'mode -l', 'mode +l 5', 'mode +k', 'mode -k x',
        'quote PRIVMSG #c :hi there', 'quote :src PRIVMSG x', 'quote @a=b PRIVMSG x :y', 'quote', 'quote @a=b',
        'quote A-B x', 'quote PRIV_MSG', 'quote @ X', 'quote @= X', 'quote @a;;b X', 'quote @a;b=c X',
        'quote X\tY', 'quote X \0Y',
        '@', '@test x', 'zz@test',
        'editwatch 99 red', 'editwatch 1', 'editwatch 0x1 red', 'editwatch +1 red', 'delwatch 99', 'delwatch 1',
    } do
        T.eq(shows_fine(text), taken(text), text)
    end
end)

T.case('a shape is for a command that can be used here', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test', features = {snotice = false, oper = false, admin = false, topology = false},
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local common = T.require 'hub.features.common'
    T.eq(look_of 'editwatch 1 red', 'warn[editwatch] sep[ ] plain[1] sep[ ] plain[red] '
        .. '| ?color ?[no]beep ?[no]flash', 'not shaped where it cannot be used')
    T.eq(common.get_state('snotice', 'test'), nil, 'and the feature left alone')
end)

T.case('every command line shows nothing wrong and nothing required to come just when its spec fits', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local run = T.require 'hub.commands.run'
    local function shows_fine(text)
        local look = cmdline.decorate(text, -1)
        for _, span in ipairs(look.spans) do
            if span.role == 'bad' or span.role == 'warn' then return false end
        end
        for _, ghost in ipairs(look.ghosts) do
            if not ghost.optional then return false end
        end
        return true
    end
    -- what run.execute checks before the command's own fn
    local function fits(text)
        local line = run.split(text)
        local cmd = HUB.current.commands[line.name]
        if not cmd then return false end
        local net = control.current_net()
        if line.at then
            if cmd.scope ~= 'net' or not HUB.state.nets[line.at] then return false end
            net = line.at
        end
        if not run.available(cmd, net) or cmd.scope == 'net' and not net then return false end
        return cmd.pattern(line.args, {})
    end
    local names = {}
    for name, cmd in pairs(HUB.current.commands) do
        if not cmd.shape and not cmd.exists then table.insert(names, name) end
    end
    table.sort(names)
    for _, name in ipairs(names) do
        for _, args in ipairs {'', ' x', ' x y', " 'a b'", " 'a", ' 1', ' -2 x', '@test', '@test x', '@nope x'} do
            local text = name .. args
            T.eq(shows_fine(text), fits(text), text)
        end
    end
end)

T.case('a command line is drawn with bars and dim placeholders', function()
    boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local function drawn(text, cursor)
        control.set_input_mode 'command'
        local ed = control.editor()
        editor.reset(ed)
        editor.insert(ed, text)
        for _ = 1, #text - (cursor or #text) do editor.move_left(ed) end
        HUB.current.routes['ui.draw']()
        local textbox
        for _, win in ipairs(fake_ncurses.windows) do
            if win.kind == 'newpad' and win.h == 1 then textbox = win end
        end
        local _, x = ncurses.getyx(textbox)
        return fake_ncurses.row(textbox, 0), x, fake_ncurses.italics(textbox, 0)
    end
    T.eq({drawn 'msg'}, {'msg│target│text', 3, {}}, 'the cursor on the first placeholder')
    T.eq({drawn 'kickban  bob'}, {'kickban│ bob│reason', 12, {'reason'}}, 'optional in italics')
    T.eq({drawn('msg bob hi', 5)}, {'msg│bob│hi', 5, {}}, 'the cursor inside a word')
    T.eq({drawn('msg  bob', 4)}, {'msg│ bob│text', 4, {}}, 'and among the spaces')
    T.eq({drawn('msg bob h\x02i', 9)}, {'msg│bob│h␂i', 9, {}}, 'and in message text')
    T.eq({drawn 'op a'}, {'op│a│nick…', 4, {'nick…'}}, 'repeating')
    T.eq({drawn("addwatch red'x'", 12)}, {"addwatch│red'x'│[no]beep│[no]flash", 12, {'[no]beep', '[no]flash'}},
        'the cursor where two words touch')
    T.eq({drawn 'quote PRIVMSG '}, {'quote│PRIVMSG│arguments', 14, {'arguments'}}, 'a placeholder after a space')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the ban commands show their line as the server reads it', function()
    boot()
    T.eq(look_of 'dline', 'good[dline] | ?duration address[/prefix] ?ON ?server ?reason', 'all to come')
    T.eq(look_of 'dline 1d', 'good[dline] sep[ ] plain[1d] | address[/prefix] ?ON ?server ?reason',
        'a first word that is a duration')
    T.eq(look_of 'dline 192.0.2.0/33 ON', 'good[dline] sep[ ] bad[192.0.2.0/33] sep[ ] plain[ON] | server ?reason',
        'a prefix past the address; after ON its server')
    T.eq(look_of 'dline 1d 192.0.2.0/24 on irc.* go away',
        'good[dline] sep[ ] plain[1d] sep[ ] plain[192.0.2.0/24] sep[ ] plain[on] sep[ ] plain[irc.*] sep[ ] text[go away]',
        'ON in any case, and the reason as text')
    T.eq(look_of 'resv 30 #x', 'good[resv] sep[ ] plain[30] sep[ ] plain[#x] | ?ON ?server reason', 'a reason needed')
    T.eq(look_of 'unkline *@h on s extra',
        'good[unkline] sep[ ] plain[*@h] sep[ ] plain[on] sep[ ] plain[s] sep[ ] bad[extra]', 'no reason to take')
    T.eq(look_of 'unkline nobody x', 'good[unkline] sep[ ] bad[nobody] sep[ ] bad[x]',
        'not a mask, and a word that is not ON')
    T.eq(look_of 'xline :foo bar', 'good[xline] sep[ ] bad[:foo] sep[ ] text[bar]', 'a ":" before the last parameter')
    T.eq(look_of 'unkline ::1 ON s', 'good[unkline] sep[ ] plain[::1] sep[ ] plain[ON] sep[ ] plain[s]',
        'but a host alone goes as *@host')
end)

T.case('on OFTC hybrid a ban command reads a duration as minutes', function()
    boot(nil, nil, 'oftc-hybrid')
    T.eq(look_of 'resv 60 #x', 'good[resv] sep[ ] plain[60] sep[ ] plain[#x] | ?ON ?server reason', 'minutes')
    T.eq(look_of 'resv 1d #x', 'good[resv] sep[ ] plain[1d] sep[ ] text[#x]', '1d the target, and the rest the reason')
end)

T.case('/net completes network ids', function()
    local networks = {}
    for _, id in ipairs {'alpha', 'beta', 'bravo'} do
        table.insert(networks, {id = id, socket = {type = 'tcp', host = id .. '.test', port = 6667}, identity = {nick = 'me'}})
    end
    T.boot {ui = true, transport = FakeTransport.new(), config = {networks = networks}}
    local cmdline = T.require 'hub.ui.cmdline'
    T.eq(cmdline.complete_args('net ', ''), {'alpha', 'beta', 'bravo'}, 'every network, sorted')
    T.eq(cmdline.complete_args('net ', 'b'), {'beta', 'bravo'}, 'the seed narrows')
    T.eq(cmdline.complete_args('net beta ', ''), {}, 'one network')
end)

T.case('/profile completes the profiles', function()
    boot()
    local cmdline = T.require 'hub.ui.cmdline'
    T.eq(cmdline.complete_args('profile ', ''), {'all', 'chat', 'dashboard'}, 'every profile, sorted')
    T.eq(cmdline.complete_args('profile ', 'd'), {'dashboard'}, 'the seed narrows')
    T.eq(cmdline.complete_args('profile chat ', ''), {}, 'one profile')
end)

T.case('a command taking a file completes paths', function()
    boot()
    local cmdline = T.require 'hub.ui.cmdline'
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.dir'.makepath(dir .. '/keys'))
    for _, name in ipairs {'cert.pem', 'cert.key', '.hidden', 'with space', 'keys/inner.pem'} do
        assert(io.open(dir .. '/' .. name, 'w')):close()
    end
    T.eq(cmdline.complete_args('key_show ', dir .. '/'),
        {dir .. '/cert.key', dir .. '/cert.pem', dir .. '/keys/'},
        'the entries, a directory with a /, no dot files or spaces')
    T.eq(cmdline.complete_args('key_show ', dir .. '/cert.p'), {dir .. '/cert.pem'}, 'the seed narrows')
    T.eq(cmdline.complete_args('key_show ', dir .. '/.'), {dir .. '/.hidden'}, 'dot files for a dot')
    T.eq(cmdline.complete_args('key_show ', dir .. '/keys/'), {dir .. '/keys/inner.pem'}, 'into a directory')
    T.eq(cmdline.complete_args('key_show ', dir .. '/nowhere/'), {}, 'none in a missing directory')
    T.eq(cmdline.complete_args('key_show x ', 'spki'), {'spki_sha256', 'spki_sha512'}, 'then a method')
    T.eq(cmdline.complete_args('key_show x sha1 ', dir .. '/'), {}, 'then nothing')
    T.eq(cmdline.complete_args('cert_new x ', dir .. '/cert.p'), {dir .. '/cert.pem'}, 'two files')
    T.eq(cmdline.complete_args('key_new ', 'ec:P-3'), {'ec:P-384'}, 'a key type, then')
    T.eq(cmdline.complete_args('key_new x25519 ', dir .. '/cert.p'), {dir .. '/cert.pem'}, 'a file')
    T.eq(cmdline.complete_args('reload ', dir .. '/k'), {dir .. '/keys/'}, '/reload too')
    T.eq(cmdline.complete_args('key_show ', '~'), {'~/'}, 'a lone ~ is the home directory')
    require 'pl.dir'.rmtree(dir)
end)

T.case("Tab cycles a command's candidates in its own order", function()
    boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.dir'.makepath(dir))
    -- byte order, not the folded order a nick cycle would give
    for _, name in ipairs {'B', 'a'} do
        assert(io.open(dir .. '/' .. name, 'w')):close()
    end
    key('/')
    type_text('key_show ' .. dir .. '/')
    key('tab')
    T.eq(editor.content(control.editor()), 'key_show ' .. dir .. '/B', 'the first')
    key('tab')
    T.eq(editor.content(control.editor()), 'key_show ' .. dir .. '/a', 'then the next')
    key('S-tab')
    T.eq(editor.content(control.editor()), 'key_show ' .. dir .. '/B', 'and back')
    key('esc')
    require 'pl.dir'.rmtree(dir)
end)

T.run()
