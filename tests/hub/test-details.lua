-- The detail pane: what it shows of a message, a reply, a WHOIS or
-- WHOWAS, a channel, an error or a value, and how it scrolls and filters.
--
-- Run with:  snowcone tests/hub/test-details.lua

-- A test reads what it expects to be there, and a nil fails it
---@diagnostic disable: need-check-nil

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local V = dofile(here .. '/viewlib.lua')(T, here)
local FakeTransport, fake_ncurses, ncurses, boot = V.FakeTransport, V.fake_ncurses, V.ncurses, V.boot
local key, type_text, detail_pad, rows_of, has_row = V.key, V.type_text, V.detail_pad, V.rows_of, V.has_row
local detail_text, status_bar = V.detail_text, V.status_bar

-- Click the first column of the status bar whose text starts `text`
local function click_status(text)
    local bar = status_bar()
    local at = bar:find(text, 1, true)
    if not at then error('no ' .. text .. ' in ' .. bar) end
    HUB.current.routes['ui.entry']('on_mouse', tty_height - 1, utf8.len(bar, 1, at) - 1, false)
end

-- The text of a row of the screen, its trailing spaces dropped
local function screen_row(y)
    local text = {}
    for x = 0, tty_width - 1 do
        local cell = (fake_ncurses.screen[y] or {})[x]
        text[x + 1] = cell and cell[1] or ' '
    end
    return (table.concat(text):gsub(' +$', ''))
end

-- Click the detail pane, as drawn now, on the first `label` in it, `past`
-- columns into it (none when not given); scrolled to it when it is
-- below the pane
local function click_detail(label, past)
    local y = 0
    for row in detail_text():gmatch '[^\n]*' do
        local x = row:find(label, 1, true)
        if x then
            local vs = HUB.state.ui.detail
            if y - vs.scroll > vs.page then
                -- one row down, as a kept heading may cover the first
                vs.scroll = y - 1
                HUB.current.routes['ui.draw']()
            end
            local at = y - vs.scroll
            HUB.current.routes['ui.entry']('on_mouse', at, utf8.len(row, 1, x) - 1 + (past or 0), false)
            return
        end
        y = y + 1
    end
    error('no ' .. label .. ' in ' .. detail_text())
end

T.case('the message detail shows its message in its buffer or the console', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #chan'
    c:recv '@msgid=target :alice!a@h PRIVMSG #chan :the target'
    for i = 1, 60 do c:recv(':bob!b@h PRIVMSG #chan :filler ' .. i) end
    c:recv ':carol!c@h PRIVMSG me :elsewhere'
    talk.set_target('test', 'carol')
    control.set_view 'channels'
    local msg = chat.find(chat.buffer('test', '#chan'), 'target').msg
    control.open_detail('message', 'test', msg)

    local entry = HUB.current.routes['ui.entry']
    local function click(button)
        HUB.current.routes['ui.draw']()
        local top = rows_of(detail_pad())[0]
        local at = top:find(button, 1, true)
        if not at then error('no button ' .. button .. ' in ' .. top) end
        -- a column past the button's first, counted in characters
        entry('on_mouse', 0, utf8.len(top, 1, at), false)
        -- the scroll is worked out on the next frame
        HUB.current.routes['ui.draw']()
    end

    local buffer_vs = control.view_state 'buffer'
    buffer_vs.filter = 'filler'
    click '→buffer'
    T.eq({HUB.state.ui.view, talk.target 'test'}, {'buffer', '#chan'}, 'shows its buffer')
    T.eq(buffer_vs.filter, nil, 'the filter is cleared')
    T.ok(buffer_vs.scroll > 0, 'scrolled')
    T.ok(control.detail().data == msg, 'still inspected')

    local console_vs = control.view_state 'console'
    console_vs.filter = 'carol'
    click '→console'
    T.eq(HUB.state.ui.view, 'console', 'shows the console')
    T.eq(console_vs.filter, nil, 'the console filter is cleared')
    T.ok(console_vs.scroll > 0, 'scrolled there too')

    -- a message in neither has neither button
    control.open_detail('message', 'test', snowcone.parse_irc ':a!b@c PRIVMSG #x :hi')
    HUB.current.routes['ui.draw']()
    T.eq(rows_of(detail_pad())[0]:match '^(.-)%s*$', '[summary|message|raw]', 'only the levels')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case("a message summary's sender nick and channel open their panes, with ← back", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #chan'
    c:recv '@msgid=m1 :alice!a@h.example PRIVMSG #chan :hello'
    local msg = chat.find(chat.buffer('test', '#chan'), 'm1').msg
    control.open_detail('message', 'test', msg)
    -- the address after the nick isn't the nick's
    click_detail('from: alice', #'from: alice ')
    T.eq(control.detail().kind, 'message', 'its address is not clickable')
    click_detail('from: alice', #'from: ')
    local detail = control.detail()
    T.eq({detail.kind, detail.data.name}, {'nick', 'alice'}, 'the nick pane')
    control.back_detail()
    T.eq(control.detail().data, msg, 'back to the message')

    -- the channel it was sent to opens its information
    click_detail 'message to #chan'
    T.eq(control.detail().kind, 'message', '"message to" is not clickable')
    click_detail('message to #chan', #'message to ')
    detail = control.detail()
    T.eq({detail.kind, detail.data.name}, {'channel', '#chan'}, 'the channel pane')
    control.back_detail()
    T.eq(control.detail().data, msg, 'back again')

    -- a private message's target, a nick, opens its nick pane
    T.require 'hub.features.chat'.open('test', 'alice')
    c:recv '@msgid=m2 :alice!a@h.example PRIVMSG me :psst'
    local private = chat.find(chat.buffer('test', 'alice'), 'm2').msg
    control.open_detail('message', 'test', private)
    click_detail('message to me', #'message to ')
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'me'}, 'the nick pane')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("summaries name channels and nicks to click: KICK, MODE's members, JOIN, topic setters", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local chat = T.require 'hub.features.chat'
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=b,k,l,imnt :are supported'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me bob carol'
    c:recv '@msgid=k :op!o@h KICK #chan bob :bye'
    c:recv '@msgid=m :op!o@h MODE #chan +ob carol *!*@x'
    local buffer = chat.buffer('test', '#chan')
    local function opens(msgid, label, past)
        control.open_detail('message', 'test', chat.find(buffer, msgid).msg)
        click_detail(label, past)
        local detail = control.detail()
        local got = {detail.kind, detail.data.name}
        control.close_detail()
        return got
    end
    T.eq(opens('k', 'bob from #chan'), {'nick', 'bob'}, 'the kicked nick')
    T.eq(opens('k', 'bob from #chan', #'bob from '), {'channel', '#chan'}, 'its channel')
    T.eq(opens('m', 'modes of #chan', #'modes of '), {'channel', '#chan'}, 'the channel whose modes')
    T.eq(opens('m', '+o carol', #'+o '), {'nick', 'carol'}, 'a prefix mode names a member')
    T.eq(opens('m', '+b *!*@x', #'+b '), {'message', nil}, 'a ban mask is no name')

    -- the channel pane's topic setter and our own row
    c:recv ':srv 332 me #chan :topic'
    c:recv ':srv 333 me #chan dave!d@h 1700000000'
    control.open_detail('channel', 'test', {name = '#chan'})
    click_detail('set by: dave', #'set by: ')
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'dave'}, 'who set the topic')
    control.back_detail()
    click_detail('you: @me', #'you: ')
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'me'}, 'ourselves')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the message detail reads OFTC hybrid replies and notices', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test', ircd = 'oftc-hybrid',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local c = fake.last()
    T.register(c)
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local control = T.require 'hub.ui.control'
    control.set_view 'status'

    local function summary(line)
        c:recv(line)
        local log = HUB.state.nets.test.console
        local msg = OrderedMap.get(log, OrderedMap.last(log))
        control.open_detail('message', 'test', msg)
        HUB.current.routes['ui.draw']()
        return rows_of(detail_pad()), msg
    end
    local function expect(rows, wants)
        for _, want in ipairs(wants) do T.ok(has_row(rows, want), want) end
    end

    expect(summary ':srv 344 me #c *!*@loud.example op!o@h 1700000000', {
        '^   reply: RPL_QUIETLIST %(344%) to me, at ',
        '^ channel: #c$',
        '^    mask: %*!%*@loud.example$',
    })
    expect(summary ':srv 724 me *@192.0.2.0/24 3 4 :Local/remote clients match.', {
        '^   reply: RPL_TESTMASK %(724%) to me, at ',
        '^    mask: %*@192.0.2.0/24$',
        '^  remote: 4$',
    })
    expect(summary ':srv 480 me #c :You must connect via SSL to join this channel (+S)', {
        '^   error: ERR_SSLONLYCHAN %(480%) to me, at ',
    })
    local auth = summary ':srv 215 me I * * -&=~u@spoofed.example 0 users'
    expect(auth, {
        '^    auth: ~u@spoofed.example, class users, at ',
        '^   flags: no_tilde %(%-%), no_password %(&%), spoof %(=%)$',
    })
    for _, row in ipairs(auth) do
        T.ok(not row:find '^ *password:' and not row:find '^ *spoof:', 'no password or spoof name: ' .. row)
    end
    local rows, msg = summary ':srv 728 me victim :Is UnCaptured.'
    expect(rows, {'^   reply: RPL_ISUNCAPTURED %(728%) to me, at '})
    T.eq(T.require 'hub.ui.command_color'('test', msg.command), nil, 'not an error')
    -- hybrid's own mode letters, and +p, which isn't Solanum's private
    expect(summary ':op!o@h MODE #c +MpS-c', {
        '^   modes: %+M registered users speak$',
        '^          %+p only ops invite$',
        '^          %+S TLS only$',
        '^          %-c colors stripped$',
    })

    local _, snote = summary ':a.example NOTICE me :Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real]'
    local note = T.require 'hub.net.snote'.parse('test', snote)
    T.eq({note.name, note.nick, note.ip, note.server}, {'connect', 'n', '192.0.2.1', 'a.example'}, 'decoded')
    T.eq(T.require 'hub.net.snote'.text('test', snote), 'Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real]', 'no header')

    -- recorded as it arrived: still a notice after our nick changes
    c:recv ':me!u@h NICK newme'
    T.eq(T.require 'hub.net.snote'.text('test', snote), 'Client connecting: n (~u@h.example) [192.0.2.1] {users} [Real]', 'kept')
    T.eq(T.require 'hub.net.snote'.parse('test', snote).nick, 'n', 'still decoded')
    local _, later = summary ':a.example NOTICE me :Client connecting: x (~u@h.example) [192.0.2.1] {users} [X]'
    T.eq(later.snote, false, 'to the old nick: not ours')
end)

T.case('the message detail decodes server notices', function()
    local c = boot()
    local line = ':gold.example NOTICE * :*** Notice -- Client connecting: n (u@h.example) [192.0.2.1] {users} <*> [Real]'
    c:recv(line)
    local msg = T.require 'hub.lib.OrderedMap'.lookup(HUB.state.nets.test.console, true)
    local message = T.require 'hub.ui.details.message'
    local note = T.require 'hub.net.snote'.parse('test', msg)
    T.eq({note.name, note.nick, note.ip, note.server}, {'connect', 'n', '192.0.2.1', 'gold.example'}, 'decoded')
    ---@diagnostic disable-next-line: param-type-mismatch
    T.eq(T.require 'hub.net.snote'.parse('test', snowcone.parse_irc ':srv 001 me :Welcome'), nil, 'not a notice')

    local control = T.require 'hub.ui.control'
    control.set_view 'console'
    control.open_detail('message', 'test', msg)
    HUB.current.routes['ui.draw']()
    local detail = control.detail()
    ---@cast detail hub.Detail
    T.eq(message.level(detail), 'summary', 'opens at the summary')
    local rows = rows_of(detail_pad())
    T.eq(rows[0]:match '^(.-)%s*$', '[summary|message|raw]  →console', 'the levels, and a jump to show it in the console')
    T.ok(has_row(rows, '^    sent: server notice, at '), 'a server notice')
    T.ok(has_row(rows, '^    name: connect$'), 'the parsed fields')
    T.ok(has_row(rows, '^    nick: n$'), 'in the summary column')

    -- the buttons are on the pane's top row
    local entry = HUB.current.routes['ui.entry']
    entry('on_mouse', 0, 12, false)
    T.eq(message.level(detail), 'message', 'the message level')
    HUB.current.routes['ui.draw']()
    T.ok(not has_row(rows_of(detail_pad()), 'name: connect'), 'without the parsed fields')
    entry('on_mouse', 0, 18, false)
    T.eq(message.level(detail), 'raw', 'the raw level')
    HUB.current.routes['ui.draw']()
    T.ok(has_row(rows_of(detail_pad()), '^         2: "%*%*%* Notice'), 'escaped')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the raw level copies the whole line, escaped', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local chat = T.require 'hub.features.chat'
    local text = ('some words '):rep(30) .. '\u{200b}"end"'
    c:recv ':me!u@h JOIN #chan'
    c:recv('@msgid=long;odd_key=a\\sb\\:c :alice!a@h PRIVMSG #chan :' .. text)
    local msg = chat.find(chat.buffer('test', '#chan'), 'long').msg
    control.open_detail('message', 'test', msg)
    HUB.current.routes['ui.draw']()
    T.ok(not detail_text():find('[copy]', 1, true), 'only at the raw level')
    control.detail().level = 'raw'
    HUB.current.routes['ui.draw']()
    local _, chips = detail_text():gsub('%[copy%]', '')
    T.eq(chips, 1, 'one for the message')

    -- held, as while a child has the terminal, to see what is written
    HUB.tty_holder = 0
    click_detail('[copy]', 1)
    local held = HUB.tty_held
    HUB.tty_holder, HUB.tty_held = nil, nil
    T.eq(#held, 1, 'one escape a click')
    local copied = mybase64.from_base64(held[1]:match '^\x1b%]52;c;([%w+/=]+)\x07$')
    T.eq(copied, '"@msgid=long;odd_key=a\\\\sb\\\\:c :alice!a@h PRIVMSG #chan :'
        .. ('some words '):rep(30) .. '\\xe2\\x80\\x8b\\"end\\""', 'in one line, with its tags')
    local again = assert(snowcone.parse_irc(assert(load('return ' .. copied))()))
    T.eq({again.tags, again.source, again.command, again[1], again[2]},
        {msg.tags, msg.source, msg.command, '#chan', text}, 'and reads back as the same message')
    T.ok(control.detail().copied, 'the chip is lit')
    HUB.current.routes['ui.draw']()
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a reply names the message it answers and shows its text; →parent opens it, ← back', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #chan'
    c:recv '@msgid=q1 :alice!a@h PRIVMSG #chan :\x01ACTION asks the question\x01'
    c:recv '@msgid=r1;+reply=q1 :carol!c@h PRIVMSG #chan :the answer'
    c:recv '@msgid=r2;+reply=gone :carol!c@h PRIVMSG #chan :about something old'
    local buffer = chat.buffer('test', '#chan')

    control.open_detail('message', 'test', chat.find(buffer, 'r1').msg)
    HUB.current.routes['ui.draw']()
    local rows = rows_of(detail_pad())
    T.ok(has_row(rows, '^reply to: action from alice$'), 'names the parent')
    T.ok(has_row(rows, '^original: asks the question$'), 'and shows its text')
    T.ok(not has_row(rows, 'q1'), 'not its msgid')
    click_detail 'action from alice'
    T.eq(control.detail().kind, 'message', '"action from" is not clickable')
    click_detail('action from alice', #'action from ')
    local detail = control.detail()
    T.eq({detail.kind, detail.data.name}, {'nick', 'alice'}, 'the nick opens its pane')
    control.back_detail()
    T.ok(control.detail().data == chat.find(buffer, 'r1').msg, 'back to the reply')

    T.ok(rows_of(detail_pad())[0]:find('→parent', 1, true), 'a jump to the parent')
    click_detail('→parent', 1)
    T.ok(control.detail().data == chat.find(buffer, 'q1').msg, 'opens the parent')
    control.back_detail()
    T.ok(control.detail().data == chat.find(buffer, 'r1').msg, 'back again')

    control.open_detail('message', 'test', chat.find(buffer, 'r2').msg)
    HUB.current.routes['ui.draw']()
    rows = rows_of(detail_pad())
    T.ok(has_row(rows, '^reply to: an earlier message, not in #chan$'), 'one it does not hold')
    T.ok(not rows[0]:find('→parent', 1, true), 'with no jump to it')
    T.ok(not has_row(rows, 'gone'), 'without its msgid')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('[ and ] step the inspected message through those the buffer shows', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':alice!a@h PRIVMSG #chan :one'
    c:recv ':bob!b@h JOIN #chan'
    c:recv ':alice!a@h PRIVMSG #chan :two'
    c:recv ':alice!a@h PRIVMSG #chan :three'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    local function inspected()
        local detail = control.detail()
        return detail and detail.data[2] or detail and detail.data.command
    end

    key(']')
    T.eq(control.detail(), nil, '] with none inspected does nothing')
    key('[')
    T.eq(inspected(), 'three', '[ starts at the newest')
    control.detail().level = 'raw'
    key('[')
    T.eq(inspected(), 'two', 'then older')
    T.eq(control.detail().level, 'raw', 'at the level picked')
    key('[')
    T.eq(inspected(), 'one', 'past the hidden join')
    key('[')
    T.eq(inspected(), 'JOIN', 'to our own join, the oldest')
    key('[')
    T.eq(inspected(), 'JOIN', 'where it stops')
    key(']')
    key(']')
    key(']')
    T.eq(inspected(), 'three', '] goes back')

    control.set_filter('buffer', '[nr]e') -- one and three, as a regex or a Lua pattern
    key('[')
    T.eq(inspected(), 'one', 'a filter steps through its matches')
    HUB.current.routes['ui.draw']()
    T.eq(control.filter 'buffer', '[nr]e', 'and stays')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

-- A network with message-tags and STATUSMSG, in #chan, shown
local function boot_tags(caps)
    local c = T.boot_registered {ui = true, caps = caps, isupport = 'STATUSMSG=@'}
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me alice'
    c:recv ':srv 366 me #chan :End of /NAMES list.'
    T.require 'hub.ui.talk'.set_target('test', '#chan')
    T.require 'hub.ui.control'.set_view 'buffer'
    c:take()
    return c
end

T.case('r answers the inspected message, w whispers to its sender', function()
    local c = boot_tags 'message-tags'
    local talk = T.require 'hub.ui.talk'
    c:recv '@msgid=m1 :alice!a@h PRIVMSG #chan :to all'
    c:recv '@msgid=m2 :alice!a@h PRIVMSG @#chan :to ops'
    c:recv '@msgid=m3;+channel-context=#chan :alice!a@h PRIVMSG me :to me'
    local function send(text)
        key('t')
        type_text(text)
        c:take()
        key('enter')
        return c:take()
    end

    key('r')
    T.eq(talk.settings 'test', {}, 'r with nothing inspected does nothing')

    key('[')
    key('r')
    T.eq(send 'back', {'@+channel-context=#chan;+reply=m3 PRIVMSG alice back'}, 'a whisper is answered privately')
    key('[')
    key('r')
    T.eq(send 'ops', {'@+reply=m2 PRIVMSG @#chan ops'}, 'a line to ops, to ops')
    key('[')
    key('w')
    key('r')
    T.eq(send 'aside', {'@+channel-context=#chan;+reply=m1 PRIVMSG alice aside'}, 'a whispered reply')
    key('r')
    key('r')
    T.eq(talk.settings 'test', {}, 'r again answers none')
    key('w')
    key('w')
    T.eq(talk.settings 'test', {}, 'w again whispers to none')

    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('without the capability r and w do nothing', function()
    local c = boot_tags ''
    local talk = T.require 'hub.ui.talk'
    c:recv ':alice!a@h PRIVMSG #chan :no msgid'
    key('[')
    key('r')
    key('w')
    T.eq(talk.settings 'test', {}, 'nothing chosen')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the message detail sums up a chat line', function()
    local c = boot()
    local irc = HUB.state.nets.test.irc --[[@as hub.Irc]]
    irc.caps_enabled['account-tag'] = true
    irc.caps_enabled['solanum.chat/identify-msg'] = true
    c:recv ':me!u@h JOIN #c'
    c:recv ':srv 353 me = #c :me @alice bob'
    c:recv ':srv 366 me #c :End of /NAMES list.'
    c:recv('@account=work;solanum.chat/identified;bot;msgid=m1;solanum.chat/realhost=real.example'
        .. ' :alice!a@h.example PRIVMSG @#c :\x01ACTION waves\x01')
    c:recv '@solanum.chat/realhost=h :bob!b@h PRIVMSG #c :plain'
    local chat = T.require 'hub.features.chat'
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local buffer = chat.buffer('test', '#c')
    local control = T.require 'hub.ui.control'
    local message = T.require 'hub.ui.details.message'

    control.set_view 'status'
    control.open_detail('message', 'test', OrderedMap.lookup(buffer.lines, 'm1').msg)
    HUB.current.routes['ui.draw']()
    local rows = rows_of(detail_pad())
    for _, want in ipairs {
        '^    from: alice a@h.example, real host real.example$',
        '^identity: account work, identified$',
        '^    role: @ %+o, bot$',
        '^    sent: action to #c, @ and above only, at %d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$',
        '^    text: waves$',
    } do
        T.ok(has_row(rows, want), want)
    end
    T.ok(not has_row(rows, 'msgid'), 'without its other tags')

    control.open_detail('message', 'test', chat.newest(buffer).msg)
    HUB.current.routes['ui.draw']()
    rows = rows_of(detail_pad())
    for _, want in ipairs {
        '^identity: not logged in, not identified$',
        '^    role: no channel modes$',
        '^    sent: message to #c, at ',
    } do
        T.ok(has_row(rows, want), want)
    end
    T.ok(not has_row(rows, 'bot'), 'a bot only says so')
    T.ok(has_row(rows, '^    from: bob b@h$'), 'a real host matching the host is left out')

    -- a command without a summary opens at the message level
    control.open_detail('message', 'test', snowcone.parse_irc ':alice!a@h AWAY :gone')
    HUB.current.routes['ui.draw']()
    ---@diagnostic disable-next-line: param-type-mismatch
    T.eq(message.level(control.detail()), 'message', 'no summary')
    T.eq(rows_of(detail_pad())[0]:match '^(.-)%s*$', '[message|raw]', 'nor its segment')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the message detail sums up a topic change with the topic it replaced', function()
    local c = boot()
    c:recv ':me!u@h JOIN #c'
    c:recv ':srv 332 me #c :the old topic'
    c:recv ':srv 333 me #c bob 1700000000'
    c:recv ':srv 353 me = #c :me @alice'
    c:recv ':srv 366 me #c :End of /NAMES list.'
    c:recv ':alice!a@h TOPIC #c :the \x02new\x02 topic'
    local chat = T.require 'hub.features.chat'
    local buffer = chat.buffer('test', '#c')
    local control = T.require 'hub.ui.control'
    local message = T.require 'hub.ui.details.message'

    control.set_view 'status'
    control.open_detail('message', 'test', chat.newest(buffer).msg)
    HUB.current.routes['ui.draw']()
    ---@diagnostic disable-next-line: param-type-mismatch
    T.eq(message.level(control.detail()), 'summary', 'opens at the summary')
    local rows = rows_of(detail_pad())
    local set = (os.date('%Y-%m-%d %H:%M', 1700000000) --[[@as string]]):gsub('%-', '%%-')
    for _, want in ipairs {
        '^    from: alice a@h$',
        '^    role: @ %+o$',
        '^ changed: topic of #c, at ',
        '^   topic: the new topic$',
        '^  before: the old topic$',
        '^ was set: by bob, ' .. set .. ', %d+d %d+h ago$',
    } do
        T.ok(has_row(rows, want), want)
    end

    c:recv ':bob!b@h TOPIC #c :'
    control.open_detail('message', 'test', chat.newest(buffer).msg)
    HUB.current.routes['ui.draw']()
    rows = rows_of(detail_pad())
    T.ok(has_row(rows, '^   topic: cleared$'), 'cleared')
    T.ok(has_row(rows, '^  before: the new topic$'), 'the one alice set')
    T.ok(has_row(rows, '^ was set: by alice!a@h, '), 'by alice')

    -- a channel whose topic we never learned
    c:recv ':me!u@h JOIN #d'
    c:recv ':carol!c@h TOPIC #d :first'
    control.open_detail('message', 'test', chat.newest(chat.buffer('test', '#d')).msg)
    HUB.current.routes['ui.draw']()
    rows = rows_of(detail_pad())
    T.ok(has_row(rows, '^  before: not known$'), 'not known')
    T.ok(not has_row(rows, 'was set'), 'nor who set it')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the message detail says the same of a message once its buffer is closed and the network is down', function()
    local c = boot()
    local irc = HUB.state.nets.test.irc --[[@as hub.Irc]]
    irc.caps_enabled['batch'] = true
    c:recv ':me!u@h JOIN #c'
    c:recv ':alice!a@h PRIVMSG @#c :ops only'
    c:recv '@+draft/channel-context=#c :alice!a@h PRIVMSG me :psst'
    c:recv ':srv BATCH +h chathistory #c'
    c:recv '@batch=h;time=2026-01-01T00:00:00.000Z :alice!a@h PRIVMSG #c :old news'
    c:recv ':srv BATCH -h'
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local chat = T.require 'hub.features.chat'
    local control = T.require 'hub.ui.control'
    local wants = {
        ['ops only'] = {'^    sent: message to #c, @ and above only, at '},
        psst = {'^    sent: message to me, privately, in #c, at '},
        ['old news'] = {'^    sent: message to #c, at .*, from history$'},
    }
    local function check(when)
        for text, rows in pairs(wants) do
            local msg = OrderedMap.find(HUB.state.nets.test.console, function(m) return m[2] == text end)
            control.open_detail('message', 'test', msg)
            HUB.current.routes['ui.draw']()
            local shown = rows_of(detail_pad())
            for _, want in ipairs(rows) do
                T.ok(has_row(shown, want), when .. ': ' .. want)
            end
            -- ranks are only told while connected
            if text == 'old news' and HUB.state.nets.test.irc then
                T.ok(has_row(shown, '^    role: rank unknown, from history'), when .. ': rank')
            end
        end
    end
    control.set_view 'status'
    check 'in its buffer'
    chat.close('test', '#c')
    T.eq(chat.buffer('test', '#c'), nil, 'closed')
    check 'buffer closed'
    T.require 'hub.net.manager'.disconnect 'test'
    c:finish()
    T.eq(HUB.state.nets.test.irc, nil, 'down')
    check 'network down'
end)

T.case('the message detail sums up joins, parts, kicks, quits, nicks, modes and replies', function()
    local c = boot()
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=eIbq,k,flj,imnpst :are supported'
    c:recv ':me!u@h JOIN #c'
    c:recv ':srv 353 me = #c :me @alice +bob carol'
    c:recv ':srv 366 me #c :End of /NAMES list.'
    local chat = T.require 'hub.features.chat'
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local control = T.require 'hub.ui.control'
    control.set_view 'status'

    -- the summary of the newest line in #c, or of the newest console line
    local function summary(line, console)
        c:recv(line)
        local msg
        if console then
            local log = HUB.state.nets.test.console
            msg = OrderedMap.get(log, OrderedMap.last(log))
        else
            msg = chat.newest(chat.buffer('test', '#c')).msg
        end
        control.open_detail('message', 'test', msg)
        HUB.current.routes['ui.draw']()
        return rows_of(detail_pad())
    end
    local function expect(rows, wants)
        for _, want in ipairs(wants) do T.ok(has_row(rows, want), want) end
    end

    expect(summary ':dave!d@h JOIN #c acct :Dave \x02D\x02', {
        '^    from: dave d@h$',
        '^  joined: #c, at ',
        '^realname: Dave D$',
    })
    expect(summary ':alice!a@h MODE #c +o-v+bl dave bob *!*@x.example 10', {
        '^    role: @ %+o$',
        '^ changed: modes of #c, at ',
        '^   modes: %+o dave op$',
        '^          %-v bob voice$',
        '^          %+b %*!%*@x.example ban$',
        '^          %+l 10 limit$',
    })
    expect(summary ':alice!a@h KICK #c carol :be nice', {
        '^  kicked: carol from #c, at ',
        '^  reason: be nice$',
    })
    expect(summary ':dave!d@h PART #c :later', {
        '^    role: @ %+o$',
        '^    left: #c, at ',
        '^  reason: later$',
    })
    expect(summary ':alice!a@h NICK alicia', {
        '^    from: alice a@h$',
        '^ renamed: to alicia, at ',
    })
    expect(summary ':alicia!a@h CHGHOST new new.example', {
        '^    from: alicia a@h$',
        '^    host: now new@new.example, at ',
    })
    expect(summary ':alicia!new@new.example SETNAME :Alicia A.', {
        '^realname: changed, at ',
        '^      to: Alicia A.$',
    })
    expect(summary ':alicia!new@new.example ACCOUNT work', {
        '^ account: logged in as work, at ',
    })
    expect(summary ':alicia!new@new.example QUIT :hub.example leaf.example', {
        '^    quit: netsplit, at ',
        '^  reason: hub.example leaf.example$',
        '^    left: #c$',
    })
    expect(summary(':srv 401 me ghost :No such nick/channel', true), {
        '^    from: srv, server$',
        '^   error: ERR_NOSUCHNICK %(401%) to me, at ',
        '^    nick: ghost$',
        '^    text: No such nick/channel$',
    })
    expect(summary(':srv 211 me hub.example 0 10 2 12 3 :3600 30 TS QS', true), {
        '^    link: hub.example, at ',
        '^   sendq: 0$',
        '^    sent: 10 messages, 2 KiB$',
        '^received: 12 messages, 3 KiB$',
        '^    open: 60m, idle 30s$',
        '^    caps: TS QS$',
    })
    local set = (os.date('%Y-%m-%d %H:%M', 1700000000) --[[@as string]]):gsub('%-', '%%-')
    expect(summary(':srv 367 me #c *!*@bad.example alice!a@h 1700000000', true), {
        '^   reply: RPL_BANLIST %(367%) to me, at ',
        '^ channel: #c$',
        '^    mask: %*!%*@bad.example$',
        '^      by: alice!a@h$',
        '^     set: ' .. set .. ', ',
    })
    expect(summary(':srv 728 me #c q *!*@loud.example', true), {
        '^   reply: RPL_QUIETLIST %(728%) to me, at ',
        '^    mask: %*!%*@loud.example$',
    })
    expect(summary(':srv 368 me #c :End of Channel Ban List', true), {
        '^ channel: #c$',
        '^    text: End of Channel Ban List$',
    })
    expect(summary(':srv 215 me I staff.example <NULL> %=^*@*.example 0 opers :Staff', true), {
        '^    auth: %*@%*.example, class opers, at ',
        '^   flags: need_sasl %(%%%), spoof %(=%), kline_exempt %(%^%)$',
        '^   spoof: staff.example$',
        '^    desc: Staff$',
    })
    local rows = summary(':srv 215 me I irc.other.example secret *@255.255.255.255 6697 users :', true)
    expect(rows, {
        '^    auth: %*@%(hidden%), class users, at ',
        '^redirect: irc.other.example port 6697$',
        '^password: secret$',
    })
    T.ok(not has_row(rows, 'flags') and not has_row(rows, 'desc'), 'no flags, no description')
    -- a core module's origin holds the (core) after it
    expect(summary(':srv 702 me m_away 0x7f00 builtin (core) :[Version <none>] [Description: Provides AWAY]', true), {
        '^  module: m_away$',
        '^ address: 0x7f00$',
        '^  origin: builtin %(core%)$',
        '^    info: %[Version <none>%] %[Description: Provides AWAY%]$',
    })
    expect(summary(':srv 216 me k *.example * ~bad :Spam (2026/11/01)|ticket 42', true), {
        '^   reply: RPL_STATSKLINE %(216%) to me, at ',
        '^    type: temporary K%-Line$',
        '^    host: %*.example$',
        '^    user: ~bad$',
        '^  reason: Spam %(2026/11/01%)$',
        '^oper why: ticket 42$',
    })
    expect(summary(':srv 205 me User users alice[a@h.example] (192.0.2.7) 12 300', true), {
        '^   class: users$',
        '^  client: alice%[a@h.example%]$',
        '^      ip: 192.0.2.7$',
        '^   heard: 12s$',
        '^    idle: 5m$',
    })
    expect(summary(':srv 725 me K 0 *@bad.example :Spam', true), {
        '^    type: K%-Line$',
        '^    left: permanent$',
        '^    mask: %*@bad.example$',
    })
    expect(summary(':srv 324 me #c +ntk secret', true), {
        '^ channel: #c$',
        '^   modes: %+ntk secret$',
    })
    expect(summary(':srv 005 me CHANTYPES=# NICKLEN=16 :are supported by this server', true), {
        '^  tokens: CHANTYPES=# NICKLEN=16$',
        '^    text: are supported by this server$',
    })
    local message = T.require 'hub.ui.details.message'
    c:recv ':srv 999 me what :is this'
    local log = HUB.state.nets.test.console
    control.open_detail('message', 'test', OrderedMap.get(log, OrderedMap.last(log)))
    ---@diagnostic disable-next-line: param-type-mismatch
    T.eq(message.level(control.detail()), 'message', 'a reply not known has no summary')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the detail pane sits above the view, scrolls, and closes', function()
    boot()
    local control = T.require 'hub.ui.control'
    control.set_view 'status'
    HUB.current.routes['ui.draw']()

    -- a message with more rows than half the screen
    local tags = {}
    for i = 1, 40 do tags['t' .. i] = 'v' end
    local msg = snowcone.parse_irc ':a!b@c AWAY :gone'
    msg.tags = tags
    control.open_detail('message', 'test', msg)
    HUB.current.routes['ui.draw']()
    local detail = control.detail()
    T.eq(detail.max_scroll > 0, true, 'longer than the pane')
    -- 40 rows: 39 above the status bar, half of them for the pane
    -- with its rule, and a page keeps one row in view
    T.eq(detail.page, 17, 'a page of the pane')

    -- the paging keys scroll the pane, not the view
    key('pagedown')
    T.eq(detail.scroll, 17, 'paged down')
    T.eq(control.view_state 'status'.scroll, 0, 'the view stays')
    key('up')
    T.eq(detail.scroll, 16, 'a line up')

    -- the wheel scrolls what it is over
    local entry = HUB.current.routes['ui.entry']
    entry('on_wheel', 3, 10, -1)
    T.eq(detail.scroll, 19, 'wheeled down over the pane')
    entry('on_wheel', 3, 10, 1)
    T.eq(detail.scroll, 16, 'wheeled up over the pane')
    entry('on_wheel', 25, 10, -1)
    T.eq(detail.scroll, 16, 'the view takes the wheel below the pane')

    -- Home and End go all the way, in the pane
    key('end')
    T.eq(detail.scroll, detail.max_scroll, 'End to the bottom')
    key('home')
    T.eq(detail.scroll, 0, 'Home to the top')
    T.eq(control.view_state 'status'.scroll, 0, 'the view stays')

    -- the rule's [CLOSE] is clickable on the row below the pane
    entry('on_mouse', 18, 2, false)
    T.eq(control.detail(), nil, 'closed by click')

    -- Esc closes the pane before it resets the view
    control.open_detail('message', 'test', msg)
    control.view_state 'status'.filter = 'kept'
    key('esc')
    T.eq(control.detail(), nil, 'closed by Esc')
    T.eq(control.view_state 'status'.filter, 'kept', 'the view is untouched')
    key('esc')
    T.eq(control.view_state 'status'.filter, nil, 'the next Esc resets the view')

    -- an unknown kind, as after a reload that removed it, is dropped
    control.open_detail('nonesuch', nil, {})
    HUB.current.routes['ui.draw']()
    T.eq(control.detail(), nil, 'dropped')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a detail kind keeps a heading it marks on the top row, over its one rule', function()
    boot()
    local control = T.require 'hub.ui.control'
    local clicked = 0
    T.require 'hub.ui.details'.kinds.headed = {kind = 'headed', render = function(ctx, win)
        for i = 0, 39 do
            -- the second is the first row under the kept one at the very bottom
            if i == 0 or i == 23 then
                ctx.keep_heading(win)
                ctx.add_button(win, 'heading ' .. i, function() clicked = clicked + 1 end)
                win:waddstr '\n'
            else
                win:waddstr('row ' .. i .. '\n')
            end
        end
    end}
    control.open_detail('headed', nil, {})
    HUB.current.routes['ui.draw']()

    local screen = screen_row
    T.eq({screen(0), screen(1), screen(17)}, {'heading 0', 'row 1', 'row 17'}, 'at the top')
    key('down')
    HUB.current.routes['ui.draw']()
    T.eq({screen(0), screen(1), screen(17)}, {'heading 0', 'row 2', 'row 18'}, 'the first step moves the rows')
    key('down')
    HUB.current.routes['ui.draw']()
    T.eq({screen(0), screen(1), screen(17)}, {'heading 0', 'row 3', 'row 19'}, 'kept over the rows')
    T.ok(screen(18):find('rows 4-20 of 40', 1, true), screen(18))
    HUB.current.routes['ui.entry']('on_mouse', 0, 2, false)
    T.eq(clicked, 1, 'and still clicked')

    key('end')
    HUB.current.routes['ui.draw']()
    T.eq({screen(0), screen(1), screen(17)}, {'heading 0', 'heading 23', 'row 39'}, 'in sight by itself')
    T.ok(screen(18):find('rows 24-40 of 40', 1, true), screen(18))
end)

T.case('the rule shows modes as the status bar does, a tag or a tag and its value', function()
    boot()
    local control = T.require 'hub.ui.control'
    local got
    T.require 'hub.ui.details'.kinds.moded = {
        kind = 'moded',
        render = function(_, win) win:waddstr 'content\n' end,
        modes = function(ctx)
            got = ctx
            return {'plain', {'tag', 'value'}}
        end,
    }
    control.open_detail('moded', 'test', {})
    T.ok(detail_text():find('moded test plain tag value ', 1, true), detail_text())
    T.eq({got.id, got.net, got.vs == control.detail()}, {'detail', 'test', true}, "a view's context")
end)

T.case('a document drawn by rows is asked only for rows it has', function()
    boot()
    local control = T.require 'hub.ui.control'
    local asked = {}
    local record = {id = 'byrows', title = 'byrows', document = true, rows = function()
        return 100, function(win, i)
            table.insert(asked, i)
            win:waddstr('row ' .. i)
        end, function() return nil end
    end}
    HUB.current.views.byrows = record
    T.require 'hub.ui.details'.kinds.byrows = {kind = 'byrows', rows = record.rows}

    -- a view may draw by rows too
    control.set_view 'byrows'
    HUB.current.routes['ui.draw']()
    T.eq({asked[1], asked[#asked]}, {1, 39}, 'those shown')
    key('end')
    asked = {}
    HUB.current.routes['ui.draw']()
    T.eq(asked[#asked], 100, 'to the last, in the view')

    control.set_view 'status'
    control.open_detail('byrows', nil, {})
    HUB.current.routes['ui.draw']()
    key('end')
    asked = {}
    HUB.current.routes['ui.draw']()
    T.eq(asked[#asked], 100, 'and in the pane')
end)

T.case('clicking a buffer sender inspects the message in place', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':alice!a@h PRIVMSG #chan :hello'
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    HUB.current.routes['ui.draw']()
    local inspected = {}
    for y = 0, tty_height - 2 do
        HUB.current.routes['ui.entry']('on_mouse', y, 15, false)
        local detail = control.detail()
        if detail then
            table.insert(inspected, detail.data.command .. ' ' .. table.concat(detail.data, ' '))
            control.close_detail()
        end
    end
    T.eq(inspected, {'JOIN #chan', 'PRIVMSG #chan hello'}, 'each sender opens its message')
    T.eq(HUB.state.ui.view, 'buffer', 'still in the buffer')
    HUB.current.routes['ui.draw']()
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a WHOWAS opens in the detail pane', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'whowas old'
    T.eq(c:take(), {'WHOWAS old'}, 'sent')
    c:recv ':srv 314 me old u1 h1.example * :First'
    c:recv ':srv 312 me old srv.example :Fri Oct 30 10:00:00 2026'
    c:recv ':srv 314 me old u2 h2.example * :Second'
    c:recv ':srv 369 me old :End of WHOWAS'
    local detail = control.detail()
    T.eq({detail.kind, detail.net, #detail.data.entries}, {'whowas', 'test', 2}, 'shown')
    click_detail 'old!u2'
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'old'}, 'its nick opens its pane')
    control.back_detail()
    click_detail('old!u2', #'old')
    T.eq(control.detail().kind, 'whowas', 'its address does not')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a WHO opens in the detail pane as a table', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:recv ':srv 005 me BOT=B WHOX :are supported'
    c:take()
    cmdline.execute 'who #chan %tcuinfdlar,7'
    T.eq(c:take(), {'WHO #chan %tcuinfdlar,7'}, 'sent')
    c:recv ':srv 354 me 7 #chan ~a 255.255.255.255 alice H@ 0 0 acct :Alice A'
    c:recv ':srv 354 me 7 #chan b 255.255.255.255 bob GB 1 300 0 :Bob'
    c:recv ':srv 315 me #chan :End of /WHO list.'
    local detail = control.detail()
    T.eq({detail.kind, detail.net, #detail.data.rows}, {'who', 'test', 2}, 'shown')
    local text = detail_text()
    T.ok(text:find('nick  status channel user ip hops idle account realname', 1, true), 'a header per field given')
    T.ok(text:find('alice H@     #chan   ~a   -  0    -    acct    Alice A', 1, true), 'none and 0 idle are -')
    T.ok(text:find('bob   GB     #chan   b    -  1    5m   -       Bob', 1, true), 'idle as a duration')
    T.ok(text:find('who #chan %tcuinfdlar,7 (2 users)', 1, true), 'the title')

    -- a nick or channel cell opens its pane; ← comes back
    click_detail 'bob   GB'
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'bob'}, 'a nick')
    control.back_detail()
    click_detail('bob   GB     #chan', #'bob   GB     ')
    T.eq({control.detail().kind, control.detail().data.name}, {'channel', '#chan'}, 'a channel')
    control.back_detail()
    click_detail('bob   GB', #'bob   ')
    T.eq(control.detail().kind, 'who', 'a status is no name')

    control.set_filter('detail', 'Bob')
    text = detail_text()
    T.ok(not text:find 'alice H@', 'filtered out')
    T.ok(text:find('1 of 2 users match', 1, true), 'counted')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a HELP opens as one table of its lines', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'serverhelp'
    T.eq(c:take(), {'HELP'}, 'sent')
    c:recv ':srv 704 me index :Help topics available to users:'
    c:recv ':srv 705 me index :ADMIN    AWAY'
    c:recv ':srv 706 me index :End of /HELP.'
    T.eq(control.detail().kind, 'listing', 'shown')
    local text = detail_text()
    T.ok(text:find('RPL_HELPTXT 705  2', 1, true), 'one heading for both')
    T.ok(text:find('Help topics available to users:', 1, true), 'the first line')
    T.ok(text:find('ADMIN    AWAY', 1, true), 'the text as sent')
    T.ok(not text:find 'index', 'and not the topic')
end)

T.case('a MODLIST opens as a table of modules, the version and description apart', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'modlist'
    T.eq(c:take(), {'MODLIST'}, 'sent')
    c:recv ':srv 702 me m_away 0x7f0000001000 builtin (core) :[Version <none>] [Description: Provides AWAY]'
    c:recv ':srv 702 me ip_cloaking 0x7f0000002000 extension :[Version 1.0] [Description: Cloaks hosts]'
    c:recv ':srv 703 me :End of /MODLIST.'
    T.eq(control.detail().kind, 'listing', 'shown')
    local text = detail_text()
    T.ok(text:find('module      origin    core version description   address', 1, true), 'its columns')
    T.ok(text:find('m_away      builtin   core <none>  Provides AWAY 0x7f0000001000', 1, true), 'a core module')
    T.ok(text:find('ip_cloaking extension -    1.0     Cloaks hosts  0x7f0000002000', 1, true), 'not core is -')
end)

T.case('the accept list shows a nick a row, each with [×] to take it off', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local entry = HUB.current.routes['ui.entry']
    c:take()
    cmdline.execute 'accept'
    T.eq(c:take(), {'ACCEPT *'}, 'sent')
    c:recv ':srv 281 me alice bob '
    c:recv ':srv 282 me :End of /ACCEPT list.'
    T.eq(control.detail().kind, 'accept', 'shown')
    local text = detail_text()
    T.ok(text:find('2 nicks, as of', 1, true), 'how many, and how old')
    T.ok(text:find('%[×%] alice') and text:find('%[×%] bob'), 'each with [×]')
    click_detail('[×] alice', utf8.len '[×] ')
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'alice'}, 'a nick opens its pane')
    control.back_detail()

    control.set_filter('detail', 'al')
    text = detail_text()
    T.ok(text:find('[×] alice', 1, true) and not text:find('[×] bob', 1, true), 'filtered')
    T.ok(text:find('1 of 2 nicks match', 1, true), 'counted')
    control.set_filter('detail', nil)

    HUB.current.routes['ui.draw']()
    local rows = rows_of(detail_pad())
    local clicked = false
    for y = 0, #rows do
        local x = rows[y]:find('[×] bob', 1, true)
        if x then
            entry('on_mouse', y, utf8.len(rows[y], 1, x), false)
            clicked = true
        end
    end
    T.ok(clicked, "bob's [×] drawn")
    T.eq(c:take(), {'ACCEPT -bob', 'ACCEPT *'}, 'taken off, then asked for again')
    c:recv ':srv 281 me alice '
    c:recv ':srv 282 me :End of /ACCEPT list.'
    text = detail_text()
    T.ok(text:find('[×] alice', 1, true) and not text:find('bob', 1, true), 'the list as it is now')

    -- not connected, a click does nothing
    local logged = #T.log_lines 'accept'
    T.require 'hub.net.manager'.disconnect 'test'
    HUB.current.routes['ui.draw']()
    rows = rows_of(detail_pad())
    for y = 0, #rows do
        local x = rows[y]:find('[×] alice', 1, true)
        if x then entry('on_mouse', y, utf8.len(rows[y], 1, x), false) end
    end
    T.eq(#T.log_lines 'accept', logged, 'nothing asked for')
    T.eq(T.log_lines 'error', {}, 'and nothing raised')
end)

T.case('PRIVS shows a privilege a row, and LUSERS a table per reply', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'privs'
    c:take()
    c:recv ':srv 270 me me :* oper:general oper:kline'
    c:recv ':srv 270 me me :operator:me privset:admin'
    T.eq(control.detail().kind, 'listing', 'shown')
    local text = detail_text()
    T.ok(text:find('RPL_PRIVS 270  4', 1, true), 'a row each')
    T.ok(text:find('privilege', 1, true) and text:find('\noper:kline', 1, true), 'under its header')
    T.ok(not text:find('* oper', 1, true), 'without the more-to-come mark')
    control.set_filter('detail', 'oper:')
    T.ok(detail_text():find('2 of 4 rows match', 1, true), 'its rows counted, not its replies')
    control.set_filter('detail', nil)

    cmdline.execute 'lusers'
    c:take()
    c:recv ':srv 251 me :There are 1 users and 2 invisible on 3 servers'
    c:recv ':srv 252 me 4 :IRC Operators online'
    c:recv ':srv 265 me 3 10 :Current local users 3, max 10'
    c:recv ':srv 250 me :Highest connection count: 11'
    text = detail_text()
    T.ok(text:find('RPL_LUSEROP 252  1', 1, true), 'a table per reply')
    T.ok(text:find('count text', 1, true) and text:find('4     IRC Operators online', 1, true), 'by its fields')
    T.ok(text:find('users max text', 1, true), 'the local users by theirs')
end)

T.case('a STATS opens as tables by reply, read for what their fields mean, laid out once', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'stats L'
    T.eq(c:take(), {'STATS L'}, 'sent')
    c:recv ':srv 216 me K bad.example * ~u :spam|by alice'
    c:recv ':srv 216 me K worse.example * * :flood'
    c:recv ':srv 211 me hub.example 0 10 2 12 3 :3600 30 TS QS'
    c:recv ':srv 249 me L :a line of text'
    c:recv ':srv 219 me L :End of /STATS report'
    local detail = control.detail()
    T.eq({detail.kind, #detail.data.messages}, {'listing', 4}, 'shown')

    local text = detail_text()
    T.ok(text:find('STATS L (4 replies)', 1, true), 'the title')
    T.ok(text:find('RPL_STATSKLINE 216  2', 1, true), 'a heading per reply, with its count')
    T.ok(text:find('type   host          user reason oper reason', 1, true), 'its fields, the reasons apart')
    T.ok(text:find('K-Line bad.example   ~u   spam   by alice', 1, true), 'the ban type by name')
    T.ok(text:find('K-Line worse.example *    flood  -', 1, true), 'no oper reason is -')
    T.ok(text:find('link        sendq sent msgs sent KiB recv msgs recv KiB open idle caps', 1, true),
        'a link')
    T.ok(text:find('hub.example 0     10        2        12        3        60m  30s  TS QS', 1, true),
        'its times read out')
    T.ok(text:find('a line of text', 1, true), 'text as text')

    -- laid out once, and not again for a new filter
    local tables = T.require 'hub.ui.table'
    local layout, laid = tables.layout, 0
    ---@diagnostic disable-next-line: duplicate-set-field
    tables.layout = function(...) laid = laid + 1 return layout(...) end
    T.cleanup(function() tables.layout = layout end)
    detail_text()
    T.eq(laid, 0, 'kept')

    control.set_filter('detail', 'worse')
    text = detail_text()
    T.ok(not text:find 'bad.example', 'filtered out')
    T.ok(not text:find 'RPL_STATSLINKINFO', 'with the tables that have no match')
    T.ok(text:find('1 of 4 replies match', 1, true), 'counted')
    T.eq(laid, 0, 'the layout kept')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('an auth block reads out its flags, and MASKTRACE names the server', function()
    local c = boot()
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'stats I'
    c:take()
    c:recv ':srv 215 me I spoofed.example <NULL> =%~u@*.example 0 users :Some block'
    c:recv ':srv 219 me I :End of /STATS report'
    local text = detail_text()
    T.ok(text:find('~u@*.example spoof,need_sasl users spoofed.example', 1, true), 'flags, in order, and spoof')
    T.ok(text:find('Some block', 1, true), 'the description')

    T.require 'hub.features.oper'
    local listing = T.require 'hub.features.queries.listing'
    T.require 'hub.runtime.task'.spawn('masktrace', {net = 'test'}, listing.masktrace, '*@h.example')
    c:take()
    c:recv ':srv 709 me User leaf.example bob b h.example 192.0.2.2 :Bob'
    c:recv ':srv 709 me User leaf.example carol c h.example 0 :Carol'
    c:recv ':srv 262 me srv.example :End of TRACE'
    text = detail_text()
    T.ok(text:find('type server       nick  user host      ip        realname', 1, true), 'server, not class')
    T.ok(text:find('User leaf.example carol c    h.example -         Carol', 1, true), 'a hidden address is -')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("OFTC hybrid's reasons have spaces about the |, and a reason may be the oper's alone", function()
    local c = boot(nil, nil, 'oftc-hybrid')
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'stats k'
    c:take()
    c:recv ':srv 216 me K bad.example * ~u :spam | '
    c:recv ':srv 216 me K worse.example * * :|only opers'
    c:recv ':srv 219 me k :End of /STATS report'
    T.eq(control.detail().kind, 'listing', 'shown')
    local text = detail_text()
    T.ok(text:find('K-Line bad.example   ~u   spam   -', 1, true), 'no oper reason')
    T.ok(text:find('K-Line worse.example *    -      only opers', 1, true), 'only an oper reason')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("a table's header stays at the top as its rows scroll under it", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:recv ':srv 005 me WHOX :are supported'
    c:take()
    cmdline.execute 'who #chan %n'
    c:take()
    for i = 1, 100 do c:recv(string.format(':srv 354 me user%03d', i)) end
    c:recv ':srv 315 me #chan :End of /WHO list.'
    local detail = control.detail()
    local function screen()
        HUB.current.routes['ui.draw']()
        return rows_of(detail_pad())
    end

    T.eq(screen()[0]:match '^%S+', 'nick', 'the header, at the top')
    detail.scroll = 10
    local rows = screen()
    T.eq({rows[0]:match '^%S+', rows[1]:match '^%S+'}, {'nick', 'user011'}, 'pinned over the users scrolled')
    detail.scroll = 1e9
    rows = screen()
    local shown = {}
    for y = 0, #rows do
        local word = rows[y]:match '^(user%d+)'
        if word then table.insert(shown, word) end
    end
    T.eq({rows[0]:match '^%S+', shown[#shown]}, {'nick', 'user100'}, 'and the last user shows under it')

    -- a listing pins the header of the table at the top
    cmdline.execute 'trace'
    c:take()
    for i = 1, 60 do
        c:recv(string.format(':srv 205 me User users u%02d[u@192.0.2.1] (192.0.2.1) 9 60', i))
    end
    c:recv ':srv 209 me Class users 60'
    c:recv ':srv 262 me srv.example :End of TRACE'
    detail = control.detail()
    T.eq(detail.kind, 'listing', 'a listing')
    detail.scroll = 20
    rows = screen()
    T.eq({rows[0]:match '^%S+', rows[1]:match '^%S+'}, {'class', 'users'}, "the users' header")
    detail.scroll = 1e9
    rows = screen()
    T.ok(rows[0]:match '^class%s+client', "at the end, the users' header still pinned")
    T.ok(has_row(rows, '^class users$') and has_row(rows, '^users 60$'), 'over the classes, with their own')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("a click on a table's header sorts by the column, then reverses, then restores the order", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local entry = HUB.current.routes['ui.entry']
    local function screen()
        HUB.current.routes['ui.draw']()
        return rows_of(detail_pad())
    end
    local function click(header)
        local rows = screen()
        for y = 0, #rows do
            local at = rows[y]:find(header, 1, true)
            if at then
                entry('on_mouse', y, utf8.len(rows[y], 1, at) - 1, false)
                return
            end
        end
        error('no header ' .. header)
    end
    local function column(pattern)
        local out, rows = {}, screen()
        for y = 0, #rows do
            local word = rows[y]:match(pattern)
            if word then table.insert(out, word) end
        end
        return out
    end

    c:recv ':srv 005 me WHOX :are supported'
    c:take()
    cmdline.execute 'who #chan %nl'
    c:take()
    for _, u in ipairs {'n10 300', 'N2 90000', 'n1 0', 'n3 45'} do c:recv(':srv 354 me ' .. u) end
    c:recv ':srv 315 me #chan :End of /WHO list.'
    local nicks = '^([nN]%d+) '
    T.eq(column(nicks), {'n10', 'N2', 'n1', 'n3'}, 'as received')
    click 'nick'
    T.eq(column(nicks), {'n1', 'N2', 'n3', 'n10'}, 'without case, digits as numbers')
    T.ok(screen()[0]:find('nick▲idle', 1, true), 'marked, with the columns in place')
    click 'nick'
    T.eq(column(nicks), {'n10', 'n3', 'N2', 'n1'}, 'reversed')
    T.ok(screen()[0]:find('nick▼idle', 1, true), 'marked')
    control.set_filter('detail', '[N3]')
    T.eq(column(nicks), {'n3', 'N2'}, 'a filter keeps the order')
    click 'nick'
    T.eq(column(nicks), {'N2', 'n3'}, 'and follows it')
    control.set_filter('detail', nil)
    T.eq(column(nicks), {'n10', 'N2', 'n1', 'n3'}, 'as received again')
    click 'idle'
    T.eq(column(nicks), {'n3', 'n10', 'N2', 'n1'}, 'durations by length, none last')
    click 'idle'
    T.eq(column(nicks), {'N2', 'n10', 'n3', 'n1'}, 'none last reversed, too')

    -- the pinned header sorts too, and each of a reply's tables by itself
    cmdline.execute 'trace'
    c:take()
    for i = 1, 60 do
        c:recv(string.format(':srv 205 me User users u%02d[u@192.0.2.1] (192.0.2.1) 9 60', i))
    end
    c:recv ':srv 209 me Class zzz 60'
    c:recv ':srv 209 me Class aaa 60'
    c:recv ':srv 262 me srv.example :End of TRACE'
    local detail = control.detail()
    detail.scroll = 20
    click 'client'
    click 'client'
    local users = column '^users%s+(u%d%d)'
    T.ok(users[1] > users[2], 'reversed from the pinned header')
    detail.scroll = 1e9
    T.eq(column '^(%l+)%s+60%s*$', {'zzz', 'aaa'}, 'the classes unsorted')

    -- the choice outlives a reload, which works the tables out again
    T.ok(T.reload(), 'reloaded')
    detail.scroll = 20
    users = column '^users%s+(u%d%d)'
    T.ok(users[1] > users[2], 'still sorted')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("a table sorts numbers in text by value and the rest by bytes, and its wide headers can be clicked", function()
    boot()
    local tables = T.require 'hub.ui.table'
    local columns = {{header = 'a', value = function(r) return r[1] end}}
    local function order(texts)
        local rows = {}
        for i, text in ipairs(texts) do rows[i] = {text} end
        local t = tables.of {name = 't', vs = {scroll = 0, hscroll = 0}, columns = columns, rows = rows,
            sort = {column = 1, descending = false}}
        local out = {}
        for i, row in ipairs(t.shown) do out[i] = row[1] end
        return out
    end
    local n21, n20 = '1' .. string.rep('0', 21), '9' .. string.rep('0', 20)
    T.eq(order {'日本', '\xff', 'Иван', n21, 'bob', 'É', n20, 'Alice', 'анна', 'b\xe9'},
        {n20, n21, 'Alice', 'bob', 'b\xe9', 'É', 'Иван', 'анна', '日本', '\xff'}, 'by bytes past ASCII')

    -- a last column that runs past the window's edge
    local clicks = T.require 'hub.ui.clicks'
    local win = ncurses.newpad(2, 40)
    local vs = {}
    local wide = {{header = 'a', value = function(r) return r[1] end}, {header = 'b', value = function(r) return r[2] end},
        {header = 'c', value = function(r) return r[1] end}}
    clicks.reset()
    tables.draw_header(win, tables.of {name = 'wide', vs = vs, columns = wide,
        rows = {{string.rep('x', 20), string.rep('y', 60)}}})
    clicks.place(0, 2, 0)
    T.ok(clicks.hit(0, 21, false), 'clickable')
    T.eq(vs.sorts.wide, {column = 2, descending = false}, 'sorts')
    T.ok(not clicks.hit(1, 0, false), 'nothing past the edge')
end)

T.case("a table's columns align right, keep a width and a gap, and can be unsorted", function()
    T.boot_registered()
    local tables = T.require 'hub.ui.table'
    local clicks = T.require 'hub.ui.clicks'
    local columns = {
        {header = 'name', value = function(r) return r[1] end},
        {header = 'n', right = true, width = 5, gap = 2, none = '?', value = function(r) return r[2] end},
        -- drawn otherwise than it sorts and filters
        {header = 'cut', value = function(r) return r[3] end,
            cell = function(_, value) return {{value:sub(1, 1), bold = true}, '\x07'} end},
        {header = 'x', unsorted = true, none = '', cell = function(r) return r[2] and {'x', {'y'}} end},
    }
    local rows = {{'b', 1200, 'zeta'}, {'a', nil, 'zed'}, {'c', 7}}
    local vs = {}
    local spec = {name = 't', vs = vs, columns = columns, rows = rows, total = {'total', 1234567, 'q'},
        sort = {column = 2, descending = false}}
    local t = tables.of(spec)
    local win = ncurses.newpad(5, 40)
    clicks.reset()
    tables.draw_header(win, t)
    win:waddstr '\n'
    tables.draw_row(win, t, spec.total)
    for _, row in ipairs(t.shown) do
        win:waddstr '\n'
        tables.draw_row(win, t, row)
    end
    local drawn = rows_of(win)
    for y, want in pairs {
        [0] = 'name        n▲ cut x',
        'total 1234567  q␇  xy',
        'c           7  -   xy',
        'b        1200  z␇  xy',
        'a           ?  z␇',
    } do T.eq(drawn[y]:match '^(.-)%s*$', want, 'row ' .. y) end
    clicks.place(0, 4, 0)
    T.ok(not clicks.hit(0, 19, false), 'an unsorted header is no button')
    T.ok(clicks.hit(0, 6, false), "a right one's whole width is")
    T.eq(vs.sorts.t, {column = 2, descending = true}, 'reversed')

    local function names()
        local out = {}
        for i, row in ipairs(tables.of(spec).shown) do out[i] = row[1] end
        return out
    end
    T.eq(names(), {'b', 'c', 'a'}, 'none last reversed, too, and the total not among them')
    vs.sorts.t = {column = 3, descending = false}
    T.eq(names(), {'a', 'b', 'c'}, 'sorted by the value, not what is drawn')
    spec.filter = 'zeta'
    T.eq(names(), {'b'}, 'as it is filtered')
end)

T.case('a third click on a heading goes back to the order a table starts in', function()
    boot()
    local tables = T.require 'hub.ui.table'
    local clicks = T.require 'hub.ui.clicks'
    local columns = {{header = 'a', value = function(r) return r[1] end}, {header = 'b', value = function(r) return r[2] end}}
    -- what clicking a column's heading four times sorts by, from a start
    local function clicked(sort, x)
        local spec = {name = 't', vs = {}, columns = columns, rows = {{1, 2}}, sort = sort}
        local out = {}
        for i = 1, 4 do
            clicks.reset()
            tables.draw_header(ncurses.newpad(2, 40), tables.of(spec))
            clicks.place(0, 1, 0)
            T.ok(clicks.hit(0, x, false), 'a button')
            local now = tables.of(spec).sort
            out[i] = now and now.column .. (now.descending and 'v' or '^') or '-'
        end
        return table.concat(out, ' ')
    end
    T.eq(clicked(nil, 0), '1^ 1v - 1^', 'the order of the rows')
    T.eq(clicked({column = 1, descending = false}, 0), '1v 1^ 1v 1^', 'its own column')
    T.eq(clicked({column = 1, descending = false}, 2), '2^ 2v 1^ 2^', 'another')
    T.eq(clicked({column = 1, descending = true}, 0), '1^ 1v 1^ 1v', 'from descending')
    T.eq(clicked({column = 1, descending = true}, 2), '2^ 2v 1v 2^', 'another, back to descending')
end)

T.case('addresses sort by value, IPv4 before IPv6, in a WHO and a trace', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local address_key = T.require 'hub.lib.address_key'
    T.eq(address_key '192.0.2.1', '04c0000201', 'IPv4')
    T.eq(address_key '2001:DB8::1', '0620010db8' .. string.rep('0', 23) .. '1', 'IPv6')
    T.eq(address_key '0::1', address_key '::1', 'a zero before ::')
    T.eq(address_key '::ffff:192.0.2.1', address_key '::ffff:c000:201', 'IPv4 in IPv6')
    for _, bad in ipairs {'', 'h.example', '1.2.3', '1.2.3.256', '1:2', '1::2::3', ':1', '1:2:3:4:5:6:7::8', 'g::'} do
        T.eq(address_key(bad), nil, 'not an address: ' .. bad)
    end

    local given = {'2a02:1::1', '192.0.2.1', '2001:db8::a', '10.0.0.1', '2001:db8::9', '2600:1::2', '255.255.255.255',
        '2001:db8::10'}
    local ascending = {'10.0.0.1', '192.0.2.1', '2001:db8::9', '2001:db8::a', '2001:db8::10', '2600:1::2', '2a02:1::1'}
    local descending = {}
    for i = #ascending, 1, -1 do table.insert(descending, ascending[i]) end
    local function shown(index)
        HUB.current.routes['ui.draw']()
        local rows, out = rows_of(detail_pad()), {}
        for y = 0, #rows do
            -- the address is in the last column, unpadded, without an org
            local row = rows[y] .. ' '
            local word = row:match('^' .. string.rep('%S+%s+', index) .. '([%x:.]*[:.][%x:.]*)%s')
            if word then table.insert(out, word) end
        end
        return out
    end

    c:recv ':srv 005 me WHOX :are supported'
    c:take()
    cmdline.execute 'who #chan %ni'
    c:take()
    for i, addr in ipairs(given) do c:recv(string.format(':srv 354 me %s n%d', addr, i)) end
    c:recv ':srv 315 me #chan :End of /WHO list.'
    local detail = control.detail()
    detail.sorts = {who = {column = 2, descending = false}}
    T.eq(shown(1), ascending, 'a WHO')
    detail.sorts.who = {column = 2, descending = true}
    T.eq(shown(1), descending, 'reversed')

    cmdline.execute 'etrace'
    c:take()
    for i, addr in ipairs(given) do
        c:recv(string.format(':srv 709 me User users n%d u h.example %s :Real', i, addr))
    end
    c:recv ':srv 262 me srv.example :End of TRACE'
    detail = control.detail()
    detail.sorts = {[709] = {column = 6, descending = false}}
    T.eq(shown(5), ascending, 'a trace')
    detail.sorts[709] = {column = 6, descending = true}
    T.eq(shown(5), descending, 'reversed')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('whatever opens in the pane, back returns to what it showed', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local function name() return control.detail().data.name end

    -- a command over a command, and a reply nothing in the pane asked for
    cmdline.execute 'nickinfo alice'
    T.eq(control.can_go_back(), false, 'the first has nothing before it')
    cmdline.execute 'whois bob'
    cmdline.execute 'help list'
    c:recv ':srv 311 me bob b h.example * :Bob'
    c:recv ':srv 318 me bob :End of /WHOIS list.'
    T.eq(control.detail().kind, 'whois', 'the reply')
    control.back_detail()
    T.eq({control.detail().kind, name()}, {'command', 'list'}, 'back to the command')
    control.detail().scroll = 3

    -- what is shown already adds no step, and starts afresh
    cmdline.execute 'help list'
    T.eq(control.detail().scroll, 0, 'afresh')
    control.back_detail()
    T.eq({control.detail().kind, name()}, {'nick', 'alice'}, 'one step back')
    T.eq(control.can_go_back(), false, 'and no further')

    -- the tools go back once done
    key '?'
    key '?'
    T.eq(control.detail().kind, 'nick', '? again')
    key 'M-p'
    T.eq(control.detail().kind, 'format', 'the palette')
    key 'M-p'
    T.eq(control.detail().kind, 'nick', 'M-p again')

    -- closing forgets the rest
    cmdline.execute 'help list'
    control.close_detail()
    cmdline.execute 'help who'
    T.eq(control.can_go_back(), false, 'closed, history and all')

    -- and it keeps only so many
    for i = 1, 50 do control.open_detail('nick', 'test', {name = 'n' .. i}) end
    local steps = 0
    while control.can_go_back() do
        control.back_detail()
        steps = steps + 1
    end
    T.eq({steps, name()}, {20, 'n30'}, 'the newest 20')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('stepping through messages and jumping leave no steps back of their own', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    for i = 1, 3 do c:recv(':a!b@c PRIVMSG #chan :m' .. i) end
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    control.open_detail('nick', 'test', {name = 'alice'})
    key '['
    key '['
    T.eq({control.detail().kind, control.detail().data[2]}, {'message', 'm2'}, 'stepped')
    control.back_detail()
    T.eq({control.detail().kind, control.can_go_back()}, {'nick', false}, 'past them all')

    -- a jump goes back to the pane as it was
    key 'j'
    T.eq(control.detail().kind, 'jump', 'the buffers')
    key '0'
    T.eq(control.detail().kind, 'nick', 'jumped')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('a WHOIS opens in the detail pane, and from its status line', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'whois alice'
    T.eq(c:take(), {'WHOIS alice'}, 'sent')
    c:recv ':srv 311 me alice a h.example * :Alice A'
    c:recv ':srv 319 me alice :@#ops +#chan #lobby'
    c:recv ':srv 312 me alice srv.example :A server'
    c:recv ':srv 330 me alice acct :is logged in as'
    c:recv ':srv 317 me alice 75 1700000000 :seconds idle, signon time'
    c:recv ':srv 318 me alice :End of /WHOIS list.'

    T.eq(T.log_lines 'whois', {'alice!a@h.example account acct, 3 channels'}, 'one line')
    local detail = control.detail()
    T.eq({detail.kind, detail.net, detail.data.server, detail.data.idle}, {'whois', 'test', 'srv.example', 75}, 'shown')
    T.eq(detail.data.channels, {'@#ops', '+#chan', '#lobby'}, 'channels')
    HUB.current.routes['ui.draw']()

    -- its nick opens its pane, and a channel, past its prefix, its
    -- information; ← comes back
    click_detail 'alice!a@h.example'
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'alice'}, 'its nick')
    control.back_detail()
    click_detail '+#chan'
    T.eq({control.detail().kind, control.detail().data.name}, {'channel', '#chan'}, 'its channel')
    control.back_detail()
    T.eq(control.detail().kind, 'whois', 'back to the whois')

    -- the status line opens it again
    control.close_detail()
    control.set_view 'status'
    HUB.current.routes['ui.draw']()
    local opened
    for y = 0, tty_height - 1 do
        HUB.current.routes['ui.entry']('on_mouse', y, 40, false)
        if control.detail() then opened = true break end
    end
    T.ok(opened, 'clicked open')
    T.eq(control.detail().data.nick, 'alice', 'the same whois')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("a query's nick in the status bar opens what we know of it", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    c:recv ':srv 005 me PREFIX=(ov)@+ :are supported'
    c:recv ':me!u@h JOIN #ops'
    c:recv ':srv 353 me = #ops :@me @alice'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :me alice'
    T.require 'hub.features.chat'.open('test', 'alice')
    c:recv '@account=acct :alice!a@h.example PRIVMSG me :hi'
    c:recv ':srv 730 me :alice!a@h.example'
    c:take()
    talk.set_target('test', 'alice')
    control.set_view 'buffer'

    click_status 'alice'
    local detail = control.detail()
    T.eq({detail and detail.kind, detail and detail.data.name}, {'nick', 'alice'}, 'shown')
    T.eq(c:take(), {}, 'nothing asked of the server')
    local text = detail_text()
    T.ok(not text:find('address', 1, true), 'no address: [whois] asks for it')
    T.ok(text:find('presence: online', 1, true), 'online')
    T.ok(not text:find('account', 1, true), 'no account: the hub keeps none for other users')
    T.ok(text:find('channels: #chan @#ops', 1, true), 'shared channels, with its prefix')
    T.ok(text:find('last: %d'), 'when it last spoke')
    T.ok(not text:find('→buffer', 1, true), 'its buffer is on screen: no →buffer')
    talk.set_target('test', '#chan')
    click_detail '→buffer'
    T.eq(talk.target 'test', 'alice', '→buffer shows it')

    -- it follows the nick's renames
    c:recv ':alice!a@h.example NICK alicia'
    T.eq(control.detail().data.name, 'alicia', 'renamed')
    T.ok(detail_text():find('nick alicia', 1, true), 'titled anew')
    c:take()

    -- [whois] asks the server
    click_detail 'whois'
    T.eq(c:take(), {'WHOIS alicia'}, 'sent')
    c:recv ':srv 311 me alicia a h.example * :Alicia'
    c:recv ':srv 318 me alicia :End of /WHOIS list.'
    T.eq(control.detail().kind, 'whois', 'its reply shown')
    control.back_detail()
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'alicia'}, '← back to the nick')

    -- [wii] asks the nick's own server
    click_detail 'wii'
    T.eq(c:take(), {'WHOIS alicia alicia'}, 'sent remote')
    c:recv ':srv 311 me alicia a h.example * :Alicia'
    c:recv ':srv 318 me alicia :End of /WHOIS list.'
    T.eq(control.detail().kind, 'whois', 'its reply shown')
    control.back_detail()
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'alicia'}, '← back to the nick')

    -- [whowas] asks for its past uses
    click_detail 'whowas'
    T.eq(c:take(), {'WHOWAS alicia'}, 'sent whowas')
    c:recv ':srv 314 me alicia a h.example * :Alicia'
    c:recv ':srv 369 me alicia :End of WHOWAS'
    T.eq(control.detail().kind, 'whowas', 'its reply shown')
    control.back_detail()
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'alicia'}, '← back to the nick')

    -- close closes the buffer, keeping the pane
    control.open_detail('nick', 'test', {name = 'alicia'})
    click_detail 'close]'
    T.eq(chat.buffer('test', 'alicia'), nil, 'closed')
    T.ok(control.detail(), 'the pane stays')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("a query's nick that is gone still shows, offline", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    T.require 'hub.features.chat'.open('test', 'bob')
    c:recv ':bob!b@h.example PRIVMSG me :bye'
    c:recv ':srv 731 me :bob'
    control.open_detail('nick', 'test', {name = 'bob'})
    local text = detail_text()
    T.ok(text:find('presence: offline', 1, true), text)
    T.ok(text:find('last: %d'), 'from its last message')
    T.ok(text:find('channels: -', 1, true), 'none shared')
    T.ok(text:find('[open|close]', 1, true), 'its buffer open or not')
    T.ok(text:find('unseen: 1 message', 1, true), 'unseen')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('/nickinfo shows a nick, with or without a buffer, and [open|close] opens one', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :me carol'
    c:take()

    -- a nick with no buffer: what the channels say
    talk.set_target('test', '#chan')
    control.set_view 'buffer'
    cmdline.execute 'nickinfo carol'
    local detail = control.detail()
    T.eq({detail and detail.kind, detail and detail.data.name}, {'nick', 'carol'}, 'shown')
    local text = detail_text()
    T.ok(text:find('nick carol', 1, true), 'titled')
    T.ok(text:find('presence: online', 1, true) and text:find('channels: #chan', 1, true), text)
    T.ok(not text:find('last:', 1, true), 'no message to take it from')
    T.ok(text:find('[open|close]', 1, true), 'closed, to open')
    T.ok(not text:find('→buffer', 1, true), 'no buffer to go to')

    -- open opens it, as /talk does, without showing it
    click_detail 'open|'
    T.ok(chat.buffer('test', 'carol'), 'opened')
    T.eq(c:take(), {'MONITOR + carol'}, 'monitored')
    T.eq(talk.target 'test', '#chan', 'not shown')
    click_detail '→buffer'
    T.eq(talk.target 'test', 'carol', '→buffer shows it')

    -- no argument: the shown buffer's nick; a channel is refused
    control.close_detail()
    cmdline.execute 'nickinfo'
    T.eq(control.detail() and control.detail().data.name, 'carol', 'the shown nick')
    control.close_detail()
    talk.set_target('test', '#chan')
    cmdline.execute 'nickinfo'
    T.ok(T.log_lines 'error'[1]:find('not a nick: #chan', 1, true), 'not a channel')
    T.eq(control.detail(), nil, 'nothing shown')
end)

T.case("a nick pane follows its nick's changes without a buffer, and in the pane's history", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :me carol'
    control.open_detail('nick', 'test', {name = 'carol'})
    T.eq(chat.buffer('test', 'carol'), nil, 'no buffer')
    c:recv ':carol!c@h NICK caroline'
    T.eq(control.detail().data.name, 'caroline', 'followed')

    click_detail '#chan'
    T.eq(control.detail().kind, 'channel', 'its channel')
    c:recv ':caroline!c@h NICK carla'
    control.back_detail()
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'carla'}, 'followed in the history')
end)

T.case("the nick and channel panes ask services about their nick and channel", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :me carol'
    c:take()
    control.open_detail('nick', 'test', {name = 'carol'})
    click_detail 'nickserv'
    T.eq(c:take(), {'PRIVMSG NickServ :INFO =carol'}, 'NickServ, of the nick')
    control.open_detail('channel', 'test', {name = '#chan'})
    click_detail 'chanserv'
    T.eq(c:take(), {'PRIVMSG ChanServ :INFO #chan'}, 'ChanServ')
end)

T.case('a server buffer opens a server pane, from the status bar or /serverinfo, not /nickinfo', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    c:recv ':irc.example.net NOTICE me :*** a server notice'
    c:recv ':irc.example.net PRIVMSG me :from the server'
    talk.set_target('test', 'irc.example.net')
    control.set_view 'buffer'
    click_status 'irc.example.net'
    local detail = control.detail()
    T.eq({detail and detail.kind, detail and detail.data.name}, {'server', 'irc.example.net'}, 'from its name')
    local text = detail_text()
    T.ok(text:find('server irc.example.net', 1, true), 'titled')
    T.ok(text:find('last:', 1, true), 'when it last sent something')
    T.ok(text:find('[close]', 1, true), 'its buffer to close')

    control.close_detail()
    cmdline.execute 'serverinfo'
    T.eq(control.detail() and control.detail().kind, 'server', '/serverinfo: the shown buffer\'s')
    cmdline.execute 'nickinfo'
    T.ok(T.log_lines 'error'[1]:find('not a nick: irc.example.net', 1, true), '/nickinfo refused')
    cmdline.execute 'serverinfo bob'
    T.ok(T.log_lines 'error'[2]:find('not a server: bob', 1, true), '/serverinfo refuses a nick')
    cmdline.execute 'serverinfo a.example b.example'
    T.ok(T.log_lines 'error'[3]:find('usage: /serverinfo [server]', 1, true), 'and two: the usage')
    cmdline.execute 'serverinfo $$*.example'
    T.ok(T.log_lines 'error'[4]:find('not a server: $$*.example', 1, true), 'and a broadcast mask')
end)

T.case("a broadcast mask's buffer opens no pane and takes lines", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    cmdline.execute 'msg $$*.example hello'
    c:take()
    talk.set_target('test', '$$*.example')
    control.set_view 'buffer'
    click_status '$$*.example'
    T.eq(control.detail(), nil, 'no pane from its name')
    key('i')
    T.eq(control.detail(), nil, 'nor from i')
    key('t')
    T.eq(HUB.state.ui.input.mode, 'talk', 'it takes lines')
    T.eq(T.log_lines 'error', {}, 'nothing refused')
end)

T.case('a server pane shows its servers file entry and topology, its links opening theirs', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local topology = T.require 'hub.features.topology'.get 'test'
    topology.population['alpha.example'] = 42
    topology.links['alpha.example'] = {['hub.example'] = true, ['beta.example'] = true}
    topology.upstream['alpha.example'] = 'hub.example'
    topology.versions['alpha.example'] = 'solanum-1.0'
    topology.drains['alpha.example'] = true
    c:take()

    -- named in any case, shown as the servers file spells it
    cmdline.execute 'serverinfo ALPHA.example'
    T.eq(control.detail().data.name, 'alpha.example', 'as spelled')
    local text = detail_text()
    for _, want in ipairs {'alias: al', 'region: EU', 'address: 127.0.0.1  2001:db8::1', 'users: 42',
                           'upstream: hub.example', 'links: beta.example hub.example',
                           'version: solanum-1.0', 'emptying: drain'} do
        T.ok(text:find(want, 1, true), want .. ' in\n' .. text)
    end
    click_detail '[close]'
    T.eq({T.require 'hub.features.chat'.buffer('test', 'alpha.example'), T.log_lines 'error'}, {nil, {}},
        'no buffer to close')

    -- VERSION, as /version does, its table followed and ← back here;
    -- topology takes the version too
    click_detail '[version]'
    T.eq(c:take(), {'VERSION alpha.example'}, 'asked the server itself')
    T.eq(control.detail().kind, 'server', 'shown until the reply')
    c:recv ':alpha.example 351 me solanum-1.0(2.0) alpha.example :TS6ow'
    T.eq({control.detail().kind, control.detail().data.kind}, {'listing', 'version'}, 'its table')
    T.ok(detail_text():find('solanum-1.0(2.0)', 1, true), detail_text())
    T.eq(topology.versions['alpha.example'], '2.0', 'topology took it')
    control.back_detail()
    T.eq(control.detail().kind, 'server', 'back')

    -- ADMIN with nothing to say fails, logged, and the pane stays
    click_detail '[admin]'
    T.eq(c:take(), {'ADMIN alpha.example'}, 'ADMIN')
    c:recv ':alpha.example 423 me alpha.example :No administrative info available'
    T.eq(control.detail().kind, 'server', 'nothing to show')

    -- LUSERS, as /lusers does, its tables followed and ← back here
    click_detail '[lusers]'
    T.eq(c:take(), {'LUSERS * alpha.example'}, 'LUSERS names it second')
    c:recv ':alpha.example 251 me :There are 3 users'
    c:recv ':alpha.example 250 me :Highest connection count: 5'
    T.eq(control.detail().kind, 'listing', 'its tables')
    control.back_detail()
    T.eq(control.detail().kind, 'server', 'back')

    click_detail('upstream: hub.example', #'upstream: ')
    T.eq({control.detail().kind, control.detail().data.name}, {'server', 'hub.example'}, 'its upstream')
    T.ok(detail_text():find('role: primary hub', 1, true), 'the primary hub')
    control.back_detail()
    T.eq(control.detail().data.name, 'alpha.example', 'back')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a server pane shows what is unseen in its buffer, and a mention', function()
    boot()
    local control = T.require 'hub.ui.control'
    local buffer = T.require 'hub.features.chat'.open('test', 'a.example')
    control.open_detail('server', 'test', {name = 'a.example'})
    T.ok(not detail_text():find('unseen', 1, true), 'nothing unseen')
    buffer.activity = 2
    local text = detail_text()
    T.ok(text:find('unseen: 2 messages', 1, true), text)
    T.ok(not text:find('mention', 1, true), 'no mention')
    buffer.mention = true
    T.ok(detail_text():find('unseen: 2 messages  mention', 1, true), 'a mention')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('offline, a channel to rejoin is joined, and part means not rejoining it', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #chan'
    T.require 'hub.net.manager'.disconnect 'test'
    c:finish()
    T.ok(chat.joined('test', '#chan'), 'to be rejoined: joined')
    control.open_detail('channel', 'test', {name = '#chan'})
    -- the state it is in, lit
    local function lit()
        HUB.current.routes['ui.draw']()
        local pad = detail_pad()
        for y = 0, pad.y do
            if fake_ncurses.row(pad, y):find('[join|part|close]', 1, true) then
                return fake_ncurses.reversed(pad, y)
            end
        end
    end
    T.eq(lit(), {'join'}, 'join lit')
    click_detail 'part|'
    T.eq(lit(), {'part'}, 'part lit')
    T.ok(not chat.joined('test', '#chan'), 'not to be rejoined')
    T.ok(chat.buffer('test', '#chan'), 'its buffer kept')
    click_detail 'join|'
    T.ok(not chat.joined('test', '#chan'), 'join is disabled offline')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case("offline, a nick's pane takes when it last spoke from its own messages, not ours", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv ':me!u@mine.example PRIVMSG alice :hello'
    T.require 'hub.net.manager'.disconnect 'test'
    c:finish()
    control.open_detail('nick', 'test', {name = 'alice'})
    local text = detail_text()
    T.ok(not text:find('last:', 1, true), text)
    T.ok(text:find('presence: not connected', 1, true), text)
    T.eq(HUB.state.nets.test.irc, nil, 'no connection')
    click_detail 'whois'
    T.eq(control.detail().kind, 'nick', 'whois is disabled offline')
    click_detail 'wii'
    T.eq(control.detail().kind, 'nick', 'wii is disabled offline')
end)

T.case('← in the status bar goes back to the previous buffer', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #a'
    c:recv ':me!u@h JOIN #b'
    control.set_view 'buffer'
    talk.set_target('test', '#a')
    control.view_state 'buffer'.previous.test = nil
    T.ok(not status_bar():find('←', 1, true), 'nowhere to go back to')
    talk.set_target('test', '#b')
    click_status '←'
    T.eq(talk.target 'test', '#a', 'back')
    click_status '←'
    T.eq(talk.target 'test', '#b', 'and back again, as M-s goes')
end)

T.case('each event a detail kind names opens it, once, after a reload too', function()
    boot()
    T.ok(T.reload(), 'reloaded')
    local bus = T.require 'hub.runtime.bus'
    local control = T.require 'hub.ui.control'
    local reply, whois, whowas, value, certs = {}, {}, {}, {}, {}
    for _, case in ipairs {
        {'net.certs', {net = 'test', certs = certs}, 'certs', 'test', certs},
        {'quote.sent', {net = 'test', reply = reply}, 'reply', 'test', reply},
        {'query.whois', {net = 'test', whois = whois}, 'whois', 'test', whois},
        {'query.whowas', {net = 'test', whowas = whowas}, 'whowas', 'test', whowas},
        {'eval.result', {value = value}, 'value', nil, value},
    } do
        local topic, ev, kind, net, data = case[1], case[2], case[3], case[4], case[5]
        local opened = 0
        for _, s in ipairs(HUB.current.bus.topics[topic]) do
            if s.owner == 'hub.ui' then opened = opened + 1 end
        end
        T.eq(opened, 1, topic .. ': one subscription')
        control.close_detail()
        bus.emit(topic, ev)
        local detail = control.detail()
        T.ok(detail and detail.kind == kind and detail.net == net and detail.data == data, topic)
    end
    control.close_detail()
    bus.emit('chat.show_channel', {net = 'test', target = '#chan'})
    local detail = control.detail()
    T.eq({detail.kind, detail.net, detail.data}, {'channel', 'test', {name = '#chan'}}, 'chat.show_channel')
    control.close_detail()
    bus.emit('chat.show_nick', {net = 'test', target = 'alice'})
    detail = control.detail()
    T.eq({detail.kind, detail.net, detail.data}, {'nick', 'test', {name = 'alice'}}, 'chat.show_nick')
end)

T.case('an error from code logs one line that opens its traceback', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    HUB.boot.strict = false
    cmdline.execute 'eval error({}, 1)' -- caught by eval: not an error
    T.eq(T.log_lines 'error', {}, 'eval reports its own')

    -- a usage error is one line, with nothing more to show
    cmdline.execute 'quote'
    T.eq(T.tracebacks(), {}, 'no traceback')

    -- a bug in a command: one line, the traceback in its detail
    HUB.current.commands.boom = {name = 'boom', spec = '', help = '', pattern = function() return true end,
        fn = function() error 'kaboom' end}
    cmdline.execute 'boom'
    local errors = T.log_lines 'error'
    T.ok(errors[#errors]:find('^boom: .*kaboom$'), errors[#errors])
    T.eq(T.log_lines 'trace', {}, 'no trace lines')
    T.eq(#T.tracebacks(), 1, 'the traceback is in the detail')
    T.ok(HUB.state.log_last:find('^boom: '), 'the status bar has the first line')
    T.eq(control.detail(), nil, 'not opened by itself')

    control.set_view 'status'
    HUB.current.routes['ui.draw']()
    for y = 0, tty_height - 1 do
        HUB.current.routes['ui.entry']('on_mouse', y, 40, false)
        if control.detail() then break end
    end
    local detail = control.detail()
    T.ok(detail, 'the status line opens it')
    T.eq({detail.kind, detail.data.where}, {'error', 'boom'}, 'the error')
    T.ok(detail.data.traceback:find('^stack traceback:'), 'with its traceback')
    T.ok(not detail.data.message:find '\n', 'the message without it')
    HUB.current.routes['ui.draw']()
end)

T.case('key_show opens the pane: the key, what to send to services, and its public key', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.dir'.makepath(dir))
    local prompts = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'task.prompt', 'test', function(ev)
        table.insert(prompts, ev)
    end)
    local function flat()
        HUB.current.routes['ui.draw']()
        return (detail_text():gsub(' +', ' '))
    end

    cmdline.execute('key_new x25519 ' .. dir .. '/x.pem')
    T.require 'hub.runtime.task'.answer(prompts[1].task, '')
    local keys = control.detail().data
    T.eq({control.detail().kind, keys.type}, {'keys', 'X25519'}, 'shown')
    local text = flat()
    for _, want in ipairs {'type: X25519', 'from: key', 'public: ' .. keys.public, 'Send to services',
        '/msg NickServ SET X25519-PUBKEY ' .. keys.public, 'Public key', '-----BEGIN PUBLIC KEY-----'} do
        T.ok(text:find(want, 1, true), want .. ' in ' .. text)
    end
    T.ok(not text:find('PRIVATE', 1, true), 'no private key')

    -- a certificate's fingerprint, by its method; an EC key's curve
    cmdline.execute('key_new ed25519 ' .. dir .. '/ed.pem')
    T.require 'hub.runtime.task'.answer(prompts[2].task, '')
    cmdline.execute('cert_new ' .. dir .. '/ed.pem ' .. dir .. '/ed.crt')
    cmdline.execute('key_show ' .. dir .. '/ed.crt sha512')
    -- the fingerprint wraps at the pane's width
    text = flat():gsub('\n', '')
    keys = control.detail().data
    for _, want in ipairs {'type: ED25519', 'from: certificate', 'sha512: ' .. keys.fingerprint,
        '/msg NickServ CERT ADD ' .. keys.fingerprint} do
        T.ok(text:find(want, 1, true), want .. ' in ' .. text)
    end
    cmdline.execute('key_new ec:P-384 ' .. dir .. '/ec.pem')
    T.require 'hub.runtime.task'.answer(prompts[3].task, '')
    text = flat()
    T.ok(text:find('type: EC secp384r1', 1, true), text)
    T.ok(not text:find('Send to services', 1, true), 'nothing for services to take')

    -- the line reopens it
    control.close_detail()
    local log = T.require 'hub.runtime.log'
    T.ok(log.holds_detail(keys), 'a line holds it')
    T.eq(T.log_lines 'error', {}, 'drawn')
    require 'pl.dir'.rmtree(dir)
end)

T.case('/eval shows its values in the detail pane, tables as a tree', function()
    boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'

    -- the detail pane's pad: made just before the document views' pad
    local function detail_rows()
        HUB.current.routes['ui.draw']()
        local rows = rows_of(detail_pad())
        return table.concat(rows, '\n', 0, #rows)
    end

    cmdline.execute "eval return 1, 'two', nil, {a = {b = 1}, [2] = true}"
    T.eq(T.log_lines 'eval', {'1, "two", nil, table (2 entries)'}, 'one summary line')
    local detail = control.detail()
    T.eq({detail.kind, detail.data.n}, {'value', 4}, 'shown, nil included')
    local text = detail_rows()
    T.ok(text:find('  2: "two"', 1, true), text)
    T.ok(text:find('  4: ▾ table: ', 1, true), 'results start open')
    T.ok(text:find '     %[2%] = true\n     a = ▸ table: [^\n]* 1 entry', text)
    T.ok(not text:find('\n       b = 1', 1, true), 'not opened')

    -- the top result's toggle closes it, on the pane's rows
    HUB.current.routes['ui.entry']('on_mouse', 3, 6, false)
    T.ok(detail_rows():find('  4: ▸ table: ', 1, true), 'closed by a click')

    -- a long table stops at 50 entries; a cycle doesn't recurse
    cmdline.execute 'eval local t = {} for i = 1, 60 do t[i] = i end t.self = t return t'
    detail = control.detail()
    text = detail_rows()
    T.ok(text:find('[+11 more]', 1, true), 'the rest behind a button')
    T.ok(not text:find 'self', 'string keys after numbers')
    detail.all['1'] = true
    T.ok(detail_rows():find('     self = cycle: table: ', 1, true), 'a cycle')

    -- an error stays one line, with no pane
    control.close_detail()
    cmdline.execute 'eval error "boom"'
    T.eq(control.detail(), nil, 'no pane for an error')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("/certs shows each TLS layer's certificates, with the key a pin names", function()
    local server_der, server_pin = FakeTransport.cert 'irc.example'
    local client_der, client_pin = FakeTransport.cert 'me'
    local proxy_der, proxy_sha512 = FakeTransport.cert('proxy.example', 'sha512')
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'proxy.example', port = 443},
        layers = {
            {type = 'tls', pin = proxy_sha512},
            {type = 'http', host = 'irc.example', port = 6697},
            {type = 'tls', pin = server_pin:upper()},
        },
        identity = {nick = 'me'},
    }}}}
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'

    cmdline.execute 'certs'
    T.eq(control.detail(), nil, 'nothing to show before a TLS layer')
    T.ok(table.concat(T.log_lines 'error', '\n'):find('no TLS layer established', 1, true), 'said so')

    fake.last():con {
        {type = 'tls', server_cert = proxy_der},
        {type = 'http'},
        {type = 'tls', server_cert = server_der, client_cert = client_der,
         tls_version = 'TLSv1.3', cipher = 'TLS_AES_256_GCM_SHA384',
         group = 'X25519MLKEM768', server_signature = 'ecdsa_secp256r1_sha256',
         client_signature = 'ed25519'},
    }
    cmdline.execute 'certs'
    T.eq(T.log_lines('certs'), {'certificates of 2 TLS layers'}, 'one summary line')
    local detail = control.detail()
    T.eq(detail.kind, 'certs', 'shown')

    HUB.current.routes['ui.draw']()
    local rows = rows_of(detail_pad())
    local text = table.concat(rows, '\n', 0, #rows)
    local function at(needle)
        return T.ok(text:find(needle, 1, true), needle .. ' in\n' .. text)
    end
    local proxy, server, client = at 'layers[1] server', at 'layers[3] server', at 'layers[3] client'
    T.ok(proxy < server and server < client, 'in layer order, the server first')
    T.ok(not text:find('layers[1] client', 1, true), 'no client certificate')
    -- the handshake first, a row for each algorithm OpenSSL named
    local handshake = at 'layers[3] handshake'
    T.ok(proxy < handshake and handshake < server, 'the handshake before the certificate')
    at '  protocol: TLSv1.3\n'
    at '    cipher: TLS_AES_256_GCM_SHA384\n'
    at ' key group: X25519MLKEM768\n'
    at 'server sig: ecdsa_secp256r1_sha256\n'
    at 'client sig: ed25519\n'
    T.ok(not text:find('protocol: .*layers%[3%] handshake'), 'none for a layer OpenSSL said nothing of')
    -- sha256 always, then the digest the pin names
    local pin_lib = T.require 'hub.lib.pin'
    at('key: ' .. pin_lib.of(pin_lib.spki(proxy_der), 'sha256') .. '\n')
    T.ok(text:gsub('\n', ''):find(': ' .. proxy_sha512 .. '  pinned', 1, true), 'pinned, wrapped or not')
    at('key: ' .. server_pin .. '  pinned')
    at('key: ' .. client_pin .. '\n')
    at 'CN = proxy.example'
    at 'CN = me'
    at 'read while registering'

    -- after a pin fails, the certificate that failed it
    local wrong = FakeTransport.cert 'impostor.example'
    fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'irc.example', port = 6697},
        layers = {{type = 'tls', pin = server_pin}},
        identity = {nick = 'me'},
    }}}}
    fake.last():con {{type = 'tls', server_cert = wrong}}
    T.eq(HUB.state.nets.test.phase, 'idle', 'given up')
    cmdline.execute 'certs'
    HUB.current.routes['ui.draw']()
    rows = rows_of(detail_pad())
    text = table.concat(rows, '\n', 0, #rows)
    at 'read while idle'
    at 'CN = impostor.example'
    at 'does not match pin'
end)

-- Boot with labeled-response, which needs batch
local function boot_labeled()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test',
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local c = fake.last()
    T.register(c, {caps = 'batch labeled-response message-tags'})
    return c
end

-- The rows of the reply shown in the detail pane
local function reply_rows(control)
    local reply = control.detail().data
    local rows = {reply.state}
    for _, msg in ipairs(reply.messages) do
        table.insert(rows, tostring(msg.command) .. ' ' .. table.concat(msg, ' '))
    end
    return rows
end

T.case("a server pane's query goes labeled where it can, and ← comes back", function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    control.set_view 'status'
    cmdline.execute 'serverinfo irc.example'
    click_detail '[time]'
    T.eq(c:take(), {'@label=sc1 TIME irc.example'}, 'sent labeled')
    c:recv '@label=sc1 :irc.example 391 me irc.example :Monday'
    local detail = control.detail()
    T.eq({detail.kind, detail.data.kind, #detail.data.messages}, {'listing', 'time', 1}, 'its table')
    T.ok(detail_text():find('Monday', 1, true), detail_text())
    T.eq(T.log_lines 'error', {}, 'drawn')
    control.back_detail()
    T.eq({control.detail().kind, control.detail().data.name}, {'server', 'irc.example'}, 'back')
end)

T.case('a labeled /quote shows its reply batch in the detail pane', function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    control.set_view 'status'

    cmdline.execute 'quote @+draft/x=1 LUSERS'
    T.eq(c:take(), {'@+draft/x=1;label=sc1 LUSERS'}, 'sent with its tags and a label')
    T.eq(control.detail().kind, 'reply', 'shown at once')
    T.eq(reply_rows(control), {'waiting'}, 'waiting')
    HUB.current.routes['ui.draw']()

    c:recv '@label=sc1 :srv BATCH +q labeled-response'
    c:recv '@batch=q :srv 251 me :There are 3 users'
    c:recv '@batch=q :srv 255 me :I have 3 clients'
    c:recv ':srv BATCH :-q'
    T.eq(reply_rows(control), {'done', '251 me There are 3 users', '255 me I have 3 clients'}, 'filled in')
    T.eq(T.log_lines 'quote', {'LUSERS: 2 replies'}, 'one line')
    HUB.current.routes['ui.draw']()

    -- a reply's sender opens that message
    local opened
    for y = 0, tty_height - 2 do
        HUB.current.routes['ui.entry']('on_mouse', y, 5, false)
        if control.detail().kind == 'message' then
            opened = control.detail().data
            break
        end
    end
    T.eq(opened and opened.command, 251, 'inspected')
    T.eq(next(HUB.tasks), nil, 'finished')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("a /quote's reply shows as tables at [table|raw], and back again", function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    control.set_view 'status'

    cmdline.execute 'quote STATS k'
    c:take()
    T.ok(detail_text():find('[table|raw] >>> STATS k', 1, true), 'the control in its place while waiting')
    local top = rows_of(detail_pad())[0]
    HUB.current.routes['ui.entry']('on_mouse', 0, utf8.len(top, 1, top:find('table', 1, true)), false)
    T.eq(control.detail().table, nil, 'disabled: no table without a reply')
    c:recv '@label=sc1 :srv BATCH +s labeled-response'
    c:recv '@batch=s :srv 216 me K bad.example * ~u :spam|by alice'
    c:recv '@batch=s :srv 219 me k :End of /STATS report'
    c:recv '@batch=s :srv NOTICE me :a notice'
    c:recv ':srv BATCH -s'

    local function click(button)
        HUB.current.routes['ui.draw']()
        ---@diagnostic disable-next-line: redefined-local
        local top = rows_of(detail_pad())[0] -- luacheck: ignore 431
        local at = top:find(button, 1, true)
        if not at then error('no button ' .. button .. ' in ' .. top) end
        HUB.current.routes['ui.entry']('on_mouse', 0, utf8.len(top, 1, at), false)
    end
    T.ok(detail_text():find('[table|raw] >>> STATS k', 1, true), 'both views, raw lit')
    click 'table'
    local text = detail_text()
    T.ok(text:find('[table|raw] >>> STATS k', 1, true), 'the line sent, and the way back')
    T.ok(text:find('type   host        user reason oper reason', 1, true), 'a table per reply, by its fields')
    T.ok(text:find('K-Line bad.example ~u   spam   by alice', 1, true), 'read as STATS reads it')
    T.ok(text:find('RPL_ENDOFSTATS 219', 1, true), 'the end, a table of its own')
    T.ok(text:find('NOTICE  1', 1, true) and text:find('me a notice', 1, true),
        'a command, its arguments as text')

    local tables = T.require 'hub.ui.table'
    local layout, laid = tables.layout, 0
    ---@diagnostic disable-next-line: duplicate-set-field
    tables.layout = function(...) laid = laid + 1 return layout(...) end
    T.cleanup(function() tables.layout = layout end)
    detail_text()
    T.eq(laid, 0, 'the tables kept for the reply')

    click 'raw'
    text = detail_text()
    T.ok(text:find('[table|raw] >>> STATS k', 1, true) and text:find('216 RPL_STATSKLINE K bad.example', 1, true),
        'raw again')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a long reply draws the rows shown, all the way to its end', function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    control.set_view 'status'

    -- more rows than a pad that holds everything may grow to
    cmdline.execute 'quote STATS i'
    c:take()
    c:recv('@label=sc1 :srv BATCH +s labeled-response', false)
    for i = 1, 5000 do
        c:recv(string.format('@batch=s :srv 215 me I * * u%d@h 0 c', i), false)
    end
    c:recv ':srv BATCH -s'
    local detail = control.detail()
    HUB.current.routes['ui.draw']()
    local pad = detail_pad()
    T.ok(pad.h < tty_height, 'a pad for the rows shown')
    T.eq(detail.max_scroll, 5001 - detail.page - 1, 'every message in reach')

    detail.scroll = detail.max_scroll
    HUB.current.routes['ui.draw']()
    local rows = rows_of(pad)
    T.ok(rows[detail.page]:find 'u5000@h', 'the last message on the last row')
    T.ok(rows[detail.page + 1]:find 'rows 4984%-5001 of 5001', 'the rule counts them')

    -- a click on the last row's sender opens the message drawn there
    HUB.current.routes['ui.entry']('on_mouse', detail.page, 5, false)
    T.eq(control.detail().kind, 'message', 'inspected')
    T.eq(control.detail().data[5], 'u5000@h', 'the message on that row')

    -- ←BACK, on the rule beside [CLOSE], returns to the reply as it was
    HUB.current.routes['ui.draw']()
    local rule, back
    for y, row in pairs(rows_of(detail_pad())) do
        local at = row:find('←BACK', 1, true)
        if at then rule, back = y, utf8.len(row:sub(1, at - 1)) end
    end
    T.ok(rows_of(detail_pad())[rule]:find('[CLOSE]─←BACK', 1, true), 'beside [CLOSE]')
    HUB.current.routes['ui.entry']('on_mouse', rule, back + 1, false)
    T.ok(control.detail() == detail, 'back to the reply')
    T.eq(detail.scroll, detail.max_scroll, 'scrolled as it was')
    T.eq(control.can_go_back(), false, 'nothing further back')
    HUB.current.routes['ui.draw']()
    T.ok(not rows_of(pad)[detail.page + 1]:find('←BACK', 1, true), 'so no ←BACK')

    -- a filter counts what it shows below the messages
    control.close_detail()
    control.open_detail('reply', 'test', detail.data)
    control.set_filter('detail', 'u4999@')
    HUB.current.routes['ui.draw']()
    rows = rows_of(pad)
    T.ok(rows[1]:find 'u4999@h', 'the match')
    T.eq(rows[2], '1 of 5000 messages match', 'counted')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a labeled /quote takes a single reply, an ACK, or none', function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'

    cmdline.execute 'quote TIME'
    T.eq(c:take(), {'@label=sc1 TIME'}, 'labeled')
    c:recv '@label=sc1 :srv 391 me srv :Friday'
    T.eq(reply_rows(control), {'done', '391 me srv Friday'}, 'one message')

    cmdline.execute 'quote MODE me +i'
    c:take()
    c:recv '@label=sc2 :srv ACK'
    T.eq(reply_rows(control), {'done', 'ACK '}, 'acknowledged')

    cmdline.execute 'quote PRIVMSG #chan :hi there'
    T.eq(c:take(), {'@label=sc3 PRIVMSG #chan :hi there'}, 'one label, not two')
    local t = select(2, next(HUB.tasks))
    HUB.current.routes['task.wake'](t.id, t.seq)
    T.eq(reply_rows(control), {'timeout'}, 'no reply')
    T.eq(T.log_lines 'quote', {'TIME: 1 reply', 'MODE me +i: acknowledged', 'PRIVMSG #chan :hi there: no reply'},
        'summaries')

    -- the status line opens a reply again
    control.close_detail()
    control.set_view 'status'
    HUB.current.routes['ui.draw']()
    for y = 0, tty_height - 1 do
        HUB.current.routes['ui.entry']('on_mouse', y, 40, false)
        if control.detail() then break end
    end
    T.eq(control.detail() and control.detail().kind, 'reply', 'reopened')
end)

T.case("a /quote's time to be answered starts once its line is written", function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local advance = T.stop_clock()
    HUB.state.nets.test.cfg.rate_limit = {burst = 1, interval = 40}
    c:take()
    T.require 'hub.net.send'.send('test', 'VERSION')
    T.require 'hub.ui.cmdline'.execute 'quote TIME'
    T.eq(c:take(), {'VERSION'}, 'held back')

    local function time_out()
        local t = select(2, next(HUB.tasks))
        HUB.current.routes['task.wake'](t.id, t.seq)
        return control.detail().data.state
    end
    advance(30)
    T.eq(time_out(), 'waiting', 'not written yet')
    advance(15)
    HUB.state.nets.test.sendq.timer = nil
    HUB.current.routes['net.send_drain']('test', HUB.state.nets.test.attempt)
    T.eq(c:take(), {'@label=sc1 TIME'}, 'written')
    advance(15)
    T.eq(time_out(), 'waiting', 'written 15 s ago')
    advance(15)
    T.eq(time_out(), 'timeout', 'no reply in 30 s')
end)

T.case('/quote without labeled-response, or with a label typed, only sends', function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    cmdline.execute 'quote @label=mine TIME'
    T.eq(c:take(), {'@label=mine TIME'}, 'the label as typed')
    T.eq(control.detail(), nil, 'nothing shown')

    local c2 = boot()
    c2:take()
    cmdline = T.require 'hub.ui.cmdline'
    control = T.require 'hub.ui.control'
    cmdline.execute 'quote TIME'
    T.eq(c2:take(), {'TIME'}, 'unlabeled')
    T.eq(control.detail(), nil, 'nothing shown')
    T.eq(next(HUB.tasks), nil, 'nothing waits')
end)

T.case("a WHOIS shows an operator's block, TLS, real host, away and specials", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    c:take()
    cmdline.execute 'whois alice'
    c:recv ':srv 311 me alice a h.example * :Alice A'
    c:recv ':srv 313 me alice :is opered as admin, privset netadmin'
    c:recv ':srv 310 me alice :is available for help'
    c:recv ':srv 335 me alice :is a bot'
    c:recv ':srv 671 me alice :is using a secure connection [TLS_AES_256_GCM_SHA384]'
    c:recv ':srv 276 me alice :has client certificate fingerprint abc123'
    c:recv ':srv 378 me alice :is connecting from *@real.example 192.0.2.1'
    c:recv ':srv 301 me alice :gone fishing'
    c:recv ':srv 320 me alice :is a network administrator'
    c:recv ':srv 318 me alice :End of /WHOIS list.'

    T.eq(T.log_lines 'whois', {'alice!a@h.example oper admin, 0 channels, away, bot'}, 'one line')
    local w = control.detail().data
    T.eq({w.operator, w.privset, w.helpop, w.bot, w.secure, w.cipher, w.certfp, w.mask, w.ip},
        {'admin', 'netadmin', true, true, true, 'TLS_AES_256_GCM_SHA384', 'abc123', '*@real.example', '192.0.2.1'},
        'parsed')
    HUB.current.routes['ui.draw']()
    local text = detail_text()
    for _, want in ipairs {'operator admin', 'privset netadmin', 'helpop yes', 'bot yes',
        'mask: *@real.example', 'ip 192.0.2.1', 'cipher TLS_AES_256_GCM_SHA384', 'certfp abc123',
        'away: gone fishing', 'special: is a network administrator'} do
        T.ok(text:gsub(' +', ' '):find(want, 1, true), want .. ' in ' .. text)
    end

    -- an operator line naming no block is shown as the server sent it, and
    -- a block with no privset is the block alone
    cmdline.execute 'whois svc'
    c:recv ':srv 311 me svc s services.example * :Services'
    c:recv ':srv 313 me svc :is a Network Service'
    c:recv ':srv 318 me svc :End of /WHOIS list.'
    T.eq(control.detail().data.oper_text, 'is a Network Service', 'the text kept')
    HUB.current.routes['ui.draw']()
    T.ok(detail_text():gsub(' +', ' '):find('operator is a Network Service', 1, true), 'shown')
    cmdline.execute 'whois bob'
    c:recv ':srv 311 me bob b h.example * :Bob'
    c:recv ':srv 313 me bob :is opered as helper'
    c:recv ':srv 318 me bob :End of /WHOIS list.'
    T.eq({control.detail().data.operator, control.detail().data.privset}, {'helper', nil}, 'no privset')

    -- a spoofed user's real host, its address hidden from us
    cmdline.execute 'whois carol'
    c:recv ':srv 311 me carol c spoof/carol * :Carol'
    c:recv ':srv 378 me carol :is connecting from *@real.example 255.255.255.255'
    c:recv ':srv 318 me carol :End of /WHOIS list.'
    T.eq({control.detail().data.mask, control.detail().data.ip}, {'*@real.example', nil}, 'no address')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('[DISCARD] drops a detail from the log lines that hold it', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local log = T.require 'hub.runtime.log'
    c:take()
    T.require 'hub.ui.cmdline'.execute 'whois alice'
    c:recv ':srv 311 me alice a h.example * :Alice'
    c:recv ':srv 318 me alice :End of /WHOIS list.'
    local data = control.detail().data
    T.ok(log.holds_detail(data), 'the log holds it')

    -- [DISCARD] follows [CLOSE] on the rule, the row below the pane
    HUB.current.routes['ui.draw']()
    local rule
    for y = 0, tty_height - 2 do
        HUB.current.routes['ui.entry']('on_mouse', y, 10, false)
        if not control.detail() then rule = y break end
    end
    T.eq(control.detail(), nil, 'closed')
    T.ok(rule and rule > 0, 'from the rule')
    T.ok(not log.holds_detail(data), 'and dropped from the log')
    T.eq(T.log_lines 'whois', {'alice!a@h.example 0 channels'}, 'the line stays')

    -- a message, which no log line holds, has no [DISCARD]
    control.open_detail('message', 'test', snowcone.parse_irc ':a!b@c PRIVMSG #x :hi')
    HUB.current.routes['ui.draw']()
    HUB.current.routes['ui.entry']('on_mouse', rule, 10, false)
    T.ok(control.detail(), 'nothing there to click')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the modern theme draws the rule as a band: close and title left, DISCARD right', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local log = T.require 'hub.runtime.log'
    HUB.state.config.ui = {}
    c:take()
    T.require 'hub.ui.cmdline'.execute 'whois alice'
    c:recv ':srv 311 me alice a h.example * :Alice'
    c:recv ':srv 318 me alice :End of /WHOIS list.'
    local data, kind = control.detail().data, control.detail().kind

    HUB.current.routes['ui.draw']()
    local band
    for y = 0, detail_pad().h - 1 do
        local row = fake_ncurses.row(detail_pad(), y)
        if row:find('×', 1, true) then band = row end
    end
    T.ok(band, 'a close button')
    T.ok(not band:find('─', 1, true), 'no line')
    T.ok(band:find('^  ×  %S'), 'close first, then the title: ' .. band)
    T.ok(band:find(' DISCARD  $'), 'DISCARD at the right: ' .. band)

    -- the row of the band on the screen, found by clicking at a column
    local function click_band(column)
        for y = 0, tty_height - 2 do
            HUB.current.routes['ui.entry']('on_mouse', y, column, false)
            if not control.detail() then return y end
        end
    end

    T.ok(click_band(2), 'close at the left')
    T.ok(log.holds_detail(data), 'closed, not dropped')

    control.open_detail(kind, 'test', data)
    HUB.current.routes['ui.draw']()
    T.ok(click_band(utf8.len(band, 1, band:find('DISCARD', 1, true))), 'DISCARD at the right')
    T.ok(not log.holds_detail(data), 'closed and dropped')
end)

T.case('a long /quote line leaves room on the rule for the filter', function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    T.require 'hub.ui.cmdline'.execute('quote PRIVMSG #c :' .. string.rep('long ', 80))
    c:take()
    c:recv '@label=sc1 :srv ACK'
    control.detail().filter = 'x'
    HUB.current.routes['ui.draw']()
    local visible
    for y = 0, detail_pad().h - 1 do
        local row = fake_ncurses.row(detail_pad(), y)
        if row:find('[CLOSE]', 1, true) then
            visible = row:sub(1, (utf8.offset(row, tty_width + 1) or #row + 1) - 1)
        end
    end
    T.ok(visible and visible:find('filter "x"', 1, true), 'on screen: ' .. tostring(visible))
end)

T.case('the filter searches a /quote reply live, and leaves the view alone', function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    control.set_view 'status'
    control.view_state 'status'.filter = 'kept'

    cmdline.execute 'quote STATS o'
    c:take()
    c:recv '@label=sc1 :srv BATCH +q labeled-response'
    c:recv '@batch=q :srv 243 me O *@alpha.example * alice admin'
    c:recv '@batch=q :srv 243 me O *@beta.example * bob oper'
    c:recv '@batch=q :srv 243 me O *@gamma.example * carol admin'
    c:recv '@batch=q :srv 219 me o :End of /STATS report'
    c:recv ':srv BATCH :-q'
    T.ok(detail_text():find 'carol', 'every reply')

    -- C-s filters the pane as the pattern is typed
    key('C-s')
    T.eq(HUB.state.ui.input.filter_target, 'detail', 'the pane takes the filter')
    type_text 'admin'
    local text = detail_text()
    T.ok(text:find 'alice' and text:find 'carol' and not text:find 'bob', 'live')
    T.ok(text:find '2 of 4 messages match', 'counted')
    T.ok(text:find 'filter "admin"', 'on the rule')

    -- Enter keeps it on the pane; the view's own is untouched
    key('enter')
    T.eq(control.detail().filter, 'admin', 'saved on the detail')
    T.eq(control.view_state 'status'.filter, 'kept', 'not the view')
    T.ok(not detail_text():find 'bob', 'still filtered')

    -- Esc while filtering clears the pane's filter and keeps it open
    key('C-s')
    type_text 'bob'
    key('esc')
    T.eq({control.detail().filter, HUB.state.ui.input.mode}, {nil, nil}, 'cleared')
    T.ok(detail_text():find 'bob', 'everything again')
    T.eq(control.view_state 'status'.filter, 'kept', 'the view keeps its own')

    -- /filter goes to the pane too
    cmdline.execute 'filter beta'
    T.eq(control.detail().filter, 'beta', '/filter')

    -- a kind that doesn't filter leaves the filter to the view
    control.open_detail('message', 'test', snowcone.parse_irc ':a!b@c PRIVMSG #x :hi')
    key('C-s')
    T.eq(HUB.state.ui.input.filter_target, 'status', 'the view')
    type_text 'x'
    key('enter')
    T.eq(control.view_state 'status'.filter, 'x', 'saved on the view')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("a sent message's pane still says it was rejected once its buffer closes", function()
    local c = boot()
    local control, chat = T.require 'hub.ui.control', T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN #c'
    T.require 'hub.net.send'.send('test', 'PRIVMSG', '#c', 'hi')
    control.open_detail('message', 'test', chat.newest(chat.buffer('test', '#c')).msg)
    c:recv ':srv 404 me #c :Cannot send to nick/channel'
    local rejected = 'delivery: rejected: Cannot send to nick/channel'
    T.ok(detail_text():find(rejected, 1, true), detail_text())
    c:recv ':me!u@h PART #c'
    T.command 'close #c'
    T.eq(chat.buffer('test', '#c'), nil, 'closed')
    T.ok(detail_text():find(rejected, 1, true), detail_text())
end)

T.case('the filter shows the /whowas entries with a field that matches', function()
    boot()
    local control = T.require 'hub.ui.control'
    control.open_detail('whowas', 'test', {nick = 'old', at = os.time(), entries = {
        {nick = 'old', user = 'u1', host = 'h1.example', server = 'alpha.example'},
        {nick = 'old', user = 'u2', host = 'h2.example', server = 'beta.example', account = 'acct'},
    }})
    control.set_filter('detail', 'acct')
    local text = detail_text()
    T.ok(text:find 'h2.example' and not text:find 'h1.example', 'the matching entry')
    T.ok(text:find '1 of 2 entries match', 'counted')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('Left and Right scroll a wide detail, and never the view under it', function()
    local c = boot_labeled()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    control.set_view 'console'
    local unit = tty_width - 26

    -- a kind that wraps has nothing to the side
    control.open_detail('message', 'test', snowcone.parse_irc ':a!b@c PRIVMSG #x :hi')
    key('right')
    T.eq({control.detail().hscroll, control.view_state 'console'.hscroll}, {0, 0}, 'neither moves')

    -- a reply's rows don't wrap, and scroll
    cmdline.execute 'quote INFO'
    c:take()
    c:recv('@label=sc1 :srv 371 me :' .. string.rep('x', 300) .. 'END')
    T.eq(control.detail().kind, 'reply', 'the reply')
    key('right')
    T.eq(control.detail().hscroll, unit, 'the pane moves')
    T.eq(control.view_state 'console'.hscroll, 0, 'the view does not')
    T.ok(detail_text():find('cols +' .. unit, 1, true), 'the rule says how far')
    key('left')
    T.eq(control.detail().hscroll, 0, 'and back')

    -- closed, the keys are the view's again
    control.close_detail()
    key('right')
    T.eq(control.view_state 'console'.hscroll, unit, 'the view moves')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('clicks follow a wide detail scrolled sideways, and its rule stays put', function()
    boot()
    local control = T.require 'hub.ui.control'
    T.require 'hub.ui.cmdline'.execute 'eval return {a = 1}'
    local detail = control.detail()
    T.eq(detail.kind, 'value', 'a wide kind')
    local function shown_open() return detail.open['1'] end

    -- the toggle of row 0 is from column 5 to the count; scrolled 3 over,
    -- it ends 3 columns sooner
    detail.hscroll = 3
    HUB.current.routes['ui.draw']()
    T.ok(shown_open(), 'results start open')
    local ends = utf8.len(rows_of(detail_pad())[0]:match '^(.-) 1 entry')
    HUB.current.routes['ui.entry']('on_mouse', 0, ends - 1, false)
    T.ok(shown_open(), 'not where it was drawn')
    HUB.current.routes['ui.entry']('on_mouse', 0, 3, false)
    T.ok(not shown_open(), 'where it is shown')

    -- the rule doesn't scroll sideways: [CLOSE] is still at column 1
    HUB.current.routes['ui.draw']()
    local rule
    for y = 1, tty_height - 2 do
        HUB.current.routes['ui.entry']('on_mouse', y, 1, false)
        if not control.detail() then rule = y break end
    end
    T.eq(rule, 1, 'closed from the rule under the one row')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('channel information: topic, modes, members and lists, live', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local cmdline = T.require 'hub.ui.cmdline'
    c:recv ':srv 005 me CHANMODES=eIbq,k,flj,mnst PREFIX=(ov)@+ :are supported'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 332 me #chan :the \x02topic'
    c:recv ':srv 333 me #chan alice!a@h 1700000000'
    c:recv ':srv 353 me = #chan :@me +bob alice carol'
    c:take()
    talk.set_target('test', '#chan')

    cmdline.execute 'chaninfo'
    T.eq(c:take(), {'MODE #chan'}, 'asks for the modes it lacks')
    T.eq({control.detail().kind, control.detail().data.name}, {'channel', '#chan'}, 'shown')
    local text = detail_text()
    T.ok(text:find 'topic: the topic', text)
    T.ok(text:find 'set by: alice  on ', 'who set it')
    T.ok(text:find 'modes: not known', 'modes not yet known')
    T.ok(text:find 'members: 4  @ 1  %+ 1', 'counted by rank')
    T.ok(text:find('nicks: @me +bob alice carol', 1, true), 'ranked, then by name')
    T.ok(text:find('you: @me  as op', 1, true), 'our own status')
    c:recv ':srv MODE #chan +v me'
    T.ok(detail_text():find('you: @+me  as op, voice', 1, true), 'live')
    c:recv ':srv MODE #chan -ov me me'
    T.ok(detail_text():find('you: me  as member', 1, true), 'none')
    c:recv ':srv MODE #chan +o me'
    T.ok(text:find('bans: not fetched [↻]', 1, true), 'lists to fetch')

    -- replies fill it in as they come
    c:recv ':srv 324 me #chan +ntk sekrit'
    c:recv ':srv 329 me #chan 1600000000'
    c:recv ':carol!c@h TOPIC #chan :new topic'
    text = detail_text()
    T.ok(text:find('modes: k=sekrit n t', 1, true), text)
    T.ok(text:find 'created: ', 'created')
    T.ok(text:find 'topic: new topic' and text:find 'set by: carol', 'a new topic')

    -- [↻] asks for a list; its entries show newest first
    local fetched
    -- each [↻] in turn, past the modes', which asks for MODE again
    local y = 0
    for row in detail_text():gmatch '[^\n]*' do
        local x = row:find('[↻]', 1, true)
        if x then
            HUB.current.routes['ui.entry']('on_mouse', y, utf8.len(row, 1, x), false)
            local sent = c:take()
            if sent[1] and sent[1]:find '+' then fetched = sent[1] break end
        end
        y = y + 1
    end
    T.eq(fetched, 'MODE #chan +e', 'the first list, excepts')
    c:recv ':srv 367 me #chan *!*@old.example op!o@h 1600000000'
    c:recv ':srv 367 me #chan *!*@new.example op!o@h 1700000000'
    c:recv ':srv 368 me #chan :End of Channel Ban List'
    text = detail_text()
    T.ok(text:find('bans: ▸ 2 entries [↻]', 1, true), text)
    T.ok(not text:find('new.example', 1, true), 'folded')

    -- ▸ opens it, newest first; ▾ folds it again
    local function click_text(label)
        local rows = {}
        for row in detail_text():gmatch '[^\n]*' do table.insert(rows, row) end
        ---@diagnostic disable-next-line: redefined-local
        for y, row in ipairs(rows) do -- luacheck: ignore 431
            local x = row:find(label, 1, true)
            if x and row:find 'bans:' then
                HUB.current.routes['ui.entry']('on_mouse', y - 1, x, false)
                return
            end
        end
        error('no ' .. label)
    end
    click_text '▸ 2 entries'
    text = detail_text()
    T.ok(text:find('new.example', 1, true) < text:find('old.example', 1, true), 'newest first')
    T.ok(text:find('bans: ▾ 2 entries', 1, true), 'open')

    -- [×] removes an entry; the server's MODE takes it off the list
    click_detail '[×] *!*@old.example'
    T.eq(c:take(), {'MODE #chan -b *!*@old.example'}, 'removed by [×]')
    c:recv ':op!o@h MODE #chan -b *!*@old.example'
    T.ok(not detail_text():find('old.example', 1, true), 'gone from the list')
    c:recv ':op!o@h MODE #chan +b *!*@old.example'

    click_text '▾ 2 entries'
    T.ok(not detail_text():find('new.example', 1, true), 'folded again')

    -- the filter shows matching members and entries, folded or not
    control.set_filter('detail', 'old')
    text = detail_text()
    T.ok(text:find 'bans: 1 of 2' and text:find 'old.example' and not text:find 'new.example', 'entries')
    T.ok(text:find 'matching: %-', 'no member matches')
    control.set_filter('detail', nil)

    -- the channel name in the status bar opens it too
    control.close_detail()
    control.set_view 'buffer'
    HUB.current.routes['ui.draw']()
    for x = 0, tty_width - 1 do
        HUB.current.routes['ui.entry']('on_mouse', tty_height - 1, x, false)
        if control.detail() then break end
    end
    T.eq(control.detail() and control.detail().kind, 'channel', 'from the status bar')

    -- not a channel
    cmdline.execute 'chaninfo bob'
    T.ok(T.log_lines 'error'[1]:find 'not a channel: bob', 'refused')
end)

T.case("a channel's pane moves it between [join|part|close]", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local chat = T.require 'hub.features.chat'
    talk.set_target('test', '#other')
    control.set_view 'buffer'

    -- closed: close does nothing; part opens the buffer without joining
    control.open_detail('channel', 'test', {name = '#new'})
    T.ok(detail_text():find('[join|part|close]', 1, true), detail_text())
    T.ok(not detail_text():find('→buffer', 1, true), 'no buffer to go to')
    c:take()
    click_detail 'close]'
    T.eq(c:take(), {}, 'closed already')
    click_detail 'part|'
    T.ok(chat.buffer('test', '#new'), 'part: a buffer, not joined')
    T.eq(c:take(), {}, 'no JOIN')
    T.eq(talk.target 'test', '#other', 'not shown')
    T.ok(detail_text():find('→buffer', 1, true), '→buffer to it')

    -- parted: join joins
    click_detail 'join|'
    T.eq(c:take(), {'JOIN #new'}, 'joined')
    c:recv ':me!u@h JOIN #new'
    c:recv ':srv 366 me #new :End of /NAMES list.'
    c:take()
    click_detail 'join|'
    T.eq(c:take(), {}, 'joined already')

    -- joined: part keeps the buffer and isn't rejoined next time
    click_detail 'part|'
    T.eq(c:take(), {'PART #new'}, 'parted')
    c:recv ':me!u@h PART #new'
    T.ok(chat.buffer('test', '#new'), 'the buffer stays')
    T.eq(HUB.state.nets.test.intent.channels, {}, 'not rejoined next time')

    -- parted: close closes the buffer, keeping the pane
    click_detail 'close]'
    T.eq(chat.buffer('test', '#new'), nil, 'closed')
    T.ok(control.detail(), 'the pane stays')

    -- closed: join opens the buffer and joins, as /talk does
    click_detail 'join|'
    T.eq(c:take(), {'JOIN #new'}, 'joined from closed')
    T.ok(chat.buffer('test', '#new'), 'with its buffer')
    c:recv ':me!u@h JOIN #new'
    c:recv ':srv 366 me #new :End of /NAMES list.'
    c:take()

    -- joined: close parts and closes
    click_detail 'close]'
    T.eq(c:take(), {'PART #new'}, 'parted')
    T.eq(chat.buffer('test', '#new'), nil, 'and closed')

    -- not connected: join is disabled
    HUB.state.nets.test.irc = nil
    click_detail 'join|'
    T.eq({c:take(), chat.buffer('test', '#new')}, {{}}, 'nothing joined or opened')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case("a channel's members open their nick pane, and a nick's channels theirs, with ← back", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv ':srv 005 me PREFIX=(ov)@+ :are supported'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me +carol'
    c:recv ':me!u@h JOIN #other'
    c:recv ':srv 353 me = #other :me carol'
    c:take()

    control.open_detail('channel', 'test', {name = '#chan'})
    click_detail '+carol'
    local detail = control.detail()
    T.eq({detail.kind, detail.data.name}, {'nick', 'carol'}, 'a member opens its nick')
    T.ok(control.can_go_back(), 'with ← back')
    T.ok(detail_text():find('channels: +#chan #other', 1, true), detail_text())

    click_detail '#other'
    detail = control.detail()
    T.eq({detail.kind, detail.data.name}, {'channel', '#other'}, 'a channel opens its information')
    control.back_detail()
    control.back_detail()
    detail = control.detail()
    T.eq({detail.kind, detail.data.name}, {'channel', '#chan'}, 'back where it started')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a topic is not fetched, none, or set', function()
    local c = boot()
    local cmdline = T.require 'hub.ui.cmdline'
    local talk = T.require 'hub.ui.talk'
    c:recv ':me!u@h JOIN #chan'
    talk.set_target('test', '#chan')
    cmdline.execute 'chaninfo'
    T.ok(detail_text():find('topic: not fetched [↻]', 1, true), 'before the join is done')
    c:recv ':srv 366 me #chan :End of /NAMES list.'
    T.ok(detail_text():find('topic: none [↻]', 1, true), 'a join with no topic has none')

    c:recv ':alice!a@h TOPIC #chan :a topic'
    c:recv ':srv 333 me #chan alice!a@h 1700000000'
    T.ok(detail_text():find('topic: a topic [↻]', 1, true), 'set')
    T.ok(detail_text():find('set by: alice', 1, true), 'and by whom')
    c:recv ':srv 331 me #chan :No topic is set.'
    T.ok(detail_text():find('topic: none [↻]', 1, true), 'RPL_NOTOPIC empties it')
    T.ok(not detail_text():find('set by', 1, true), 'and who set it')

    -- a join's end of names leaves a topic alone
    c:recv ':srv 332 me #chan :again'
    c:recv ':srv 366 me #chan :End of /NAMES list.'
    T.ok(detail_text():find('topic: again', 1, true), 'kept')

    c:take()
    local y = 0
    for row in detail_text():gmatch '[^\n]*' do
        local x = row:find('topic:', 1, true) and row:find('[↻]', 1, true)
        if x then
            HUB.current.routes['ui.entry']('on_mouse', y, x, false)
            break
        end
        y = y + 1
    end
    T.eq(c:take(), {'TOPIC #chan'}, 'asked again from its button')
end)

T.case('long text in a channel or WHOIS wraps under its value column', function()
    local c = boot()
    local cmdline = T.require 'hub.ui.cmdline'
    local talk = T.require 'hub.ui.talk'
    local long = string.rep('word ', 60) .. 'end'
    -- every row of a field's text past its first starts under the values
    local function under(label)
        local rows, at = {}, nil
        for row in detail_text():gmatch '[^\n]*' do
            if at then
                if not row:find '^            %S' then break end
                table.insert(rows, row)
            elseif row:find('^ *' .. label .. ': ') then
                at = row
            end
        end
        return at, rows
    end

    c:recv ':me!u@h JOIN #chan'
    c:recv(':srv 332 me #chan :' .. long)
    c:recv ':srv 366 me #chan :End of /NAMES list.'
    talk.set_target('test', '#chan')
    cmdline.execute 'chaninfo'
    local first, rest = under 'topic'
    T.ok(first and #rest > 0, 'the topic wraps: ' .. detail_text())
    T.ok(rest[#rest]:find('end [↻]', 1, true), 'its button after it: ' .. detail_text())

    cmdline.execute 'whois alice'
    c:recv(':srv 311 me alice a h.example * :' .. long)
    c:recv ':srv 318 me alice :End of /WHOIS list.'
    first, rest = under 'gecos'
    T.ok(first and #rest > 0 and rest[#rest]:find 'end$', 'the gecos wraps: ' .. detail_text())
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('channel information for a channel we are not in is a snapshot', function()
    local c = boot()
    local chat = T.require 'hub.features.chat'
    local cmdline = T.require 'hub.ui.cmdline'
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    local irc_model = T.require 'hub.net.irc'
    local irc = HUB.state.nets.test.irc ---@type hub.Irc
    c:recv ':srv 005 me CHANMODES=eIbq,k,flj,mnst PREFIX=(ov)@+ :are supported'
    c:recv ':me!u@h JOIN #home'
    c:recv ':srv 366 me #home :End of /NAMES list.'
    c:take()
    talk.set_target('test', '#home')

    -- replies for a channel nobody asked about aren't kept
    c:recv ':srv 324 me #other +nt'
    T.eq(irc_model.known_channel(irc, '#other'), nil, 'unasked')

    -- the buffer opens in the background, without joining
    cmdline.execute 'chaninfo #Ext'
    T.eq(c:take(), {'MODE #Ext', 'TOPIC #Ext'}, 'asks for modes and topic')
    T.ok(chat.buffer('test', '#ext'), 'a buffer')
    T.eq(talk.target('test'), '#home', 'focus stays')
    T.eq(irc_model.get_channel(irc, '#ext'), nil, 'not joined')
    T.eq({control.detail().kind, control.detail().data.name}, {'channel', '#Ext'}, 'shown')
    local text = detail_text()
    T.ok(text:find('[join|part|close]', 1, true) and not text:find('status:', 1, true), text)
    T.ok(text:find('topic: not fetched [↻]', 1, true), 'nothing yet')
    T.ok(text:find('modes: not known', 1, true), 'nothing yet')
    T.ok(not text:find('members:', 1, true), 'no members')
    T.ok(not text:find('you:', 1, true), 'not us')

    c:recv ':srv 324 me #ext +ntk sekrit'
    c:recv ':srv 329 me #ext 1600000000'
    c:recv ':srv 332 me #ext :their topic'
    c:recv ':srv 333 me #ext alice!a@h 1700000000'
    c:recv ':srv 367 me #ext *!*@bad.example op!o@h 1700000000'
    c:recv ':srv 368 me #ext :End of Channel Ban List'
    text = detail_text()
    T.ok(text:find 'topic: their topic fetched %d+s ago', text)
    T.ok(text:find 'modes: k=sekrit n t fetched %d+s ago', text)
    T.ok(text:find 'bans: ▸ 1 entry fetched %d+s ago', text)
    T.ok(text:find('created: ', 1, true), 'created')

    -- /chaninfo again asks for the lists it has too
    cmdline.execute 'chaninfo #Ext'
    T.eq(c:take(), {'MODE #Ext', 'TOPIC #Ext', 'MODE #Ext +b'}, 'again')

    -- modes whose arguments only members are shown are still set
    c:recv ':srv 324 me #ext +ntlk'
    T.ok(detail_text():find('modes: k l n t fetched', 1, true), detail_text())

    -- no topic: said so, not left as it was
    c:recv ':srv 331 me #ext :No topic is set.'
    T.ok(detail_text():find('topic: none', 1, true), 'none')

    -- our changes ask again, since no broadcast comes back
    T.command('mode +m', 'test', '#Ext')
    T.eq(c:take(), {'MODE #Ext +m', 'MODE #Ext', 'TOPIC #Ext', 'MODE #Ext +b'}, '/mode')
    T.command('topic new', 'test', '#Ext')
    T.eq(c:take(), {'TOPIC #Ext new', 'MODE #Ext', 'TOPIC #Ext', 'MODE #Ext +b'}, '/topic')
    T.command('ban *!*@x', 'test', '#Ext')
    T.eq(c:take(), {'MODE #Ext +b *!*@x', 'MODE #Ext', 'TOPIC #Ext', 'MODE #Ext +b'}, '/ban')
    chat.unset_list('test', '#Ext', 'b', '*!*@bad.example')
    T.eq(c:take(), {'MODE #Ext -b *!*@bad.example', 'MODE #Ext', 'TOPIC #Ext', 'MODE #Ext +b'}, '[×]')
    T.eq(T.log_lines 'error', {}, 'no errors')

    -- a refusal shows in the buffer
    c:recv ':srv 482 me #ext :You are not a channel operator'
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    T.ok(OrderedMap.size(chat.buffer('test', '#ext').lines) > 0, 'refused, in the buffer')

    -- closing the buffer forgets it and sends no PART
    chat.close('test', '#ext')
    T.eq(c:take(), {}, 'no PART')
    T.eq(irc_model.known_channel(irc, '#ext'), nil, 'forgotten')
    T.ok(detail_text():find('Not in this channel', 1, true), 'the pane says so')
    click_detail '[↻]'
    T.eq(c:take(), {'MODE #Ext', 'TOPIC #Ext'}, 'its button looks again')
    T.ok(chat.buffer('test', '#ext'), 'with a buffer again')

    -- joining replaces the snapshot, and a join's PART doesn't bring it back
    c:recv ':srv 324 me #ext +nt'
    c:recv ':me!u@h JOIN #ext'
    c:recv ':srv 366 me #ext :End of /NAMES list.'
    T.eq(irc_model.observed_channel(irc, '#ext'), nil, 'no snapshot once joined')
    T.ok(irc_model.get_channel(irc, '#ext'), 'joined')
    T.ok(not detail_text():find('not joined', 1, true), 'the pane follows')
    c:take()
    T.command('mode +m', 'test', '#ext')
    T.eq(c:take(), {'MODE #ext +m'}, 'broadcasts tell us now')
    c:recv ':me!u@h PART #ext'
    T.eq(irc_model.known_channel(irc, '#ext'), nil, 'parted')
end)

T.case('a LIST shows its channels biggest first, and a click on one opens its information', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local cmdline = T.require 'hub.ui.cmdline'
    local talk = T.require 'hub.ui.talk'
    c:take()
    cmdline.execute 'list'
    T.eq(c:take(), {'LIST'}, 'sent')
    c:recv ':srv 321 me Channel :Users  Name'
    c:recv ':srv 322 me #small 3 :\x02bold\x02 topic'
    c:recv ':srv 322 me #lobby 120 :come in'
    c:recv ':srv 322 me #mid 15 :'
    c:recv ':srv 323 me :End of /LIST'
    T.eq(control.detail().kind, 'listing', 'shown')

    HUB.current.routes['ui.draw']()
    local rows = rows_of(detail_pad())
    local order = {}
    for y = 0, #rows do
        local name = rows[y]:match '^(#%S+)'
        if name then table.insert(order, name) end
    end
    T.eq(order, {'#lobby', '#mid', '#small'}, 'by users, descending')
    T.ok(has_row(rows, 'users▼'), 'marked')
    T.ok(has_row(rows, '^#small%s+3%s+bold topic$'), 'the topic formatted')
    T.ok(has_row(rows, '^#mid%s+15%s+%-$'), 'no topic is -')

    for y = 0, #rows do
        local x = rows[y]:find('#lobby', 1, true)
        if x then
            HUB.current.routes['ui.entry']('on_mouse', y, x - 1, false)
            break
        end
    end
    local detail = control.detail()
    T.eq({detail.kind, detail.data.name}, {'channel', '#lobby'}, 'its information')
    T.ok(control.can_go_back(), 'with ← back to the list')
    T.ok(talk.target 'test' ~= '#lobby', 'not shown')
    T.ok(not table.concat(c:take(), ' '):find('JOIN', 1, true), 'nor joined')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

-- Boot the UI on a configuration file in a fresh directory, and open
-- /config on it; returns the file
local function config_pane(text)
    local dir = os.tmpname()
    os.remove(dir)
    assert(V.path.mkdir(dir))
    T.cleanup(function() require 'pl.dir'.rmtree(dir) end)
    local file = dir .. '/hub.toml'
    assert(require 'pl.file'.write(file, text))
    T.boot {ui = true, transport = FakeTransport.new()}
    T.ok(T.reload {config_file = file}, 'loaded from the file')
    T.command 'config'
    detail_text()
    return file
end

local config_toml <const> = [==[
[ui]
profile = 'chat'

[[networks]]
id = 'test'
socket = {type = 'tcp', host = 'test.example', port = 6667}
identity = {nick = 'me'}
autoconnect = false
registration.password = 'hunter2'
]==]

T.case('the config pane shows the file by its schema', function()
    config_pane(config_toml)
    local vs = T.require 'hub.ui.control'.detail()
    vs.open['networks.test'] = true
    vs.open['networks.test.registration'] = true
    local text = detail_text()
    T.ok(text:find('nothing changed', 1, true), text)
    T.ok(text:find('profile', 1, true) and text:find('dashboard', 1, true), 'a choice: ' .. text)
    T.ok(text:find('1 test', 1, true), 'a network by its id')
    T.ok(text:find('quit_message "quitting" default', 1, true), 'what is not set, with its default')
    T.ok(text:find('password text hidden ', 1, true), 'a secret by its form, its text hidden: ' .. text)
    T.ok(not text:find('hunter2', 1, true), 'nowhere: ' .. text)
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the config pane shows a setting the file has as false in yellow only once changed', function()
    config_pane(config_toml)
    local vs = T.require 'hub.ui.control'.detail()
    vs.open.ui = nil
    vs.open['networks.test'] = true
    -- the color of the setting's name, on the screen
    local function color()
        detail_text()
        for _, row in pairs(fake_ncurses.screen) do
            local text = {}
            for x = 0, tty_width - 1 do text[x + 1] = row[x] and row[x][1] or ' ' end
            local at = table.concat(text):match '^ *()autoconnect '
            if at then return row[at - 1][2] end
        end
        error('no autoconnect in ' .. detail_text())
    end
    T.eq(color(), ncurses.COLOR_CYAN, 'as the file has it')
    T.require 'hub.runtime.config_edit'.set('networks.test.autoconnect', true)
    T.eq(color(), ncurses.COLOR_YELLOW, 'changed')
end)

T.case('the config pane marks what a command-line override covers', function()
    config_pane(config_toml)
    local saved = HUB.boot.args
    HUB.boot.args = {'ui.profile=all'}
    T.cleanup(function() HUB.boot.args = saved end)
    -- they don't change while hub runs, so the view keeps what it found
    T.require 'hub.runtime.config_edit'.refresh()
    local vs = T.require 'hub.ui.control'.detail()
    local text = detail_text()
    T.ok(text:find('profile override ', 1, true), 'the setting it covers: ' .. text)
    T.ok(not text:find('theme override', 1, true), 'and no other: ' .. text)
    vs.docs = true
    text = detail_text()
    T.ok(text:find('loads as the command line has it: ui.profile=all', 1, true), 'the override, with [?]: ' .. text)
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the config pane stages from its controls, and saves', function()
    local file = config_pane(config_toml)
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local edit = T.require 'hub.runtime.config_edit'
    click_detail 'classic'
    T.eq(edit.changes()[1], {op = 'set', path = 'ui.theme', value = 'classic'}, 'a choice staged')
    T.ok(detail_text():find('1 setting changed', 1, true), detail_text())

    -- near the top, where the pane shows it
    local vs = control.detail()
    vs.open.ui = nil
    vs.open['networks.test'] = true
    detail_text()
    click_detail('id "test"', #'id "test" ')
    T.eq({HUB.state.ui.input.mode, editor.content(control.editor())},
        {'command', 'set networks.test.id "test"'}, '[edit] puts /set in the input line')

    vs.diff = true
    local diff = detail_text()
    T.ok(diff:find('+ theme = "classic"', 1, true), diff)

    local generation = HUB.current.id
    click_detail 'save'
    T.eq(#edit.changes(), 0, 'saved')
    T.ok(require 'pl.file'.read(file):find('theme = "classic"', 1, true), 'into the file')
    T.wait_until(function() return HUB.current.id ~= generation end, 'reloaded')
    T.eq(HUB.state.config.ui.theme, 'classic', 'in effect')
end)

T.case('a save the config pane cannot make is logged', function()
    config_pane(config_toml)
    local edit = T.require 'hub.runtime.config_edit'
    click_detail 'classic'
    ---@diagnostic disable-next-line: duplicate-set-field
    edit.save = function() T.require 'hub.lib.fail'.raise 'disk full' end
    click_detail 'save'
    T.eq(T.log_lines 'error', {'config: disk full'}, 'why')
end)

T.case('what the config pane adds starts open', function()
    config_pane(config_toml)
    local vs = T.require 'hub.ui.control'.detail()
    -- the list's +add in view, below its one network
    vs.open.ui = nil
    detail_text()
    click_detail '+add'
    T.ok(vs.open['networks.2'], 'a new network, by its number')
    local text = detail_text()
    T.ok(text:find('2 ', 1, true) and text:find('id required', 1, true), 'open, its fields to fill: ' .. text)
    -- named, it stays open
    T.command "set networks.2.id='new'"
    T.ok(detail_text():find('server', 1, true), 'still open')
end)

T.case('a list entry named by its number opens and closes', function()
    config_pane(config_toml .. "\n[[networks.layers]]\ntype = 'tls'\n")
    local vs = T.require 'hub.ui.control'.detail()
    vs.open.ui = nil
    vs.open['networks.test'] = true
    vs.open['networks.test.layers'] = true
    detail_text()
    -- its title, after its marker
    click_detail '▸ 1 tls'
    T.ok(vs.open['networks.test.layers.1'], 'opened')
    T.ok(detail_text():find('verify_host', 1, true), 'its settings shown')
    click_detail '▾ 1 tls'
    T.ok(not vs.open['networks.test.layers.1'], 'closed')
end)

T.case("a secret's form is chosen as it is added, and a table form shows its settings", function()
    -- the classic theme, to find the chips by their brackets
    config_pane((config_toml:gsub("registration.password = 'hunter2'\n",
        "registration.password = {command = 'pass', arguments = ['show', 'irc']}\n")
        :gsub("profile = 'chat'\n", "profile = 'chat'\ntheme = 'classic'\n")))
    local control = T.require 'hub.ui.control'
    local edit = T.require 'hub.runtime.config_edit'
    local vs = control.detail()
    vs.open.ui = nil
    vs.open['networks.test'] = true
    vs.open['networks.test.registration'] = true
    local text = detail_text()
    T.ok(text:find('password command [×]', 1, true), 'its form, and x: ' .. text)
    T.ok(text:find('command "pass"', 1, true) and text:find('▸ arguments 2 entries', 1, true), 'its settings: ' .. text)
    T.ok(text:find('multiline [true|false] default', 1, true), 'a switch of its own: ' .. text)

    -- another form: x, then add it
    click_detail('password command [×]', #'password command [')
    text = detail_text()
    T.ok(text:find('password [+text] [+command] [+prompt] [+file]', 1, true), 'its forms to add: ' .. text)
    click_detail '[+file]'
    T.eq(edit.view().preview.networks[1].registration.password, {}, 'a file to fill in')
    text = detail_text()
    T.ok(text:find('password file [×]', 1, true), text)
    T.ok(text:find('file required [edit]', 1, true), 'what it needs, in red: ' .. text)
end)

T.case('a list entry moves with its arrows, the ends disabled', function()
    config_pane((config_toml .. "\n[[networks.layers]]\ntype = 'tls'\n\n[[networks.layers]]\ntype = 'socks5'\nhost = 'p'\nport = 1\n")
        :gsub("profile = 'chat'\n", "profile = 'chat'\ntheme = 'classic'\n"))
    local vs = T.require 'hub.ui.control'.detail()
    local edit = T.require 'hub.runtime.config_edit'
    vs.open.ui = nil
    vs.open['networks.test'] = true
    vs.open['networks.test.layers'] = true
    vs.open['networks.test.layers.1'] = true
    -- the first can't go up; columns are counted in characters
    click_detail('1 tls [↑]', utf8.len '1 tls [')
    T.eq(#edit.changes(), 0, 'the end does nothing')
    click_detail('1 tls [↑] [↓]', utf8.len '1 tls [↑] [')
    local layers = edit.view().preview.networks[1].layers
    T.eq({layers[1].type, layers[2].type}, {'socks5', 'tls'}, 'moved down')
    T.ok(vs.open['networks.test.layers.2'] and not vs.open['networks.test.layers.1'], 'open where it went')
end)

T.case('a list of values has a row for each, and adds through the input line', function()
    config_pane((config_toml .. "mention.patterns = ['one', 'two']\n")
        :gsub("profile = 'chat'\n", "profile = 'chat'\ntheme = 'classic'\n"))
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    local edit = T.require 'hub.runtime.config_edit'
    local vs = control.detail()
    vs.open.ui = nil
    vs.open['networks.test'] = true
    vs.open['networks.test.mention'] = true
    vs.open['networks.test.mention.patterns'] = true
    local text = detail_text()
    T.ok(text:find('1 "one" [edit] [↑] [↓] [×]', 1, true) and text:find('2 "two" [edit]', 1, true), text)
    click_detail('2 "two" [edit] [↑]', utf8.len '2 "two" [edit] [')
    local preview = edit.view().preview
    T.eq(preview.networks[1].mention.patterns, {'two', 'one'}, 'moved up')
    click_detail('[+add]', 1)
    T.eq(editor.content(control.editor()), "set networks.test.mention.patterns.+ ''", '+add is /set of one more')
    click_detail('1 "two" [edit]', utf8.len '1 "two" [')
    T.eq(editor.content(control.editor()), 'set networks.test.mention.patterns.1 "two"', 'edit is /set of it')
end)

T.case('a required setting with several forms can be removed, to add another', function()
    config_pane((config_toml .. "\n[[networks.oper.credentials]]\nmechanism = 'challenge'\nusername = 'op'\nkey.file = 'k.pem'\n")
        :gsub("profile = 'chat'\n", "profile = 'chat'\ntheme = 'classic'\n"))
    local vs = T.require 'hub.ui.control'.detail()
    local edit = T.require 'hub.runtime.config_edit'
    vs.open.ui = nil
    vs.open['networks.test'] = true
    vs.open['networks.test.oper'] = true
    vs.open['networks.test.oper.credentials'] = true
    vs.open['networks.test.oper.credentials.1'] = true
    local text = detail_text()
    T.ok(text:find('key file [×]', 1, true), 'x on the key: ' .. text)
    T.ok(text:find('username "op" [edit] [×]\n', 1, true), 'x on a required setting too, as /unset takes: ' .. text)
    T.ok(text:find('mechanism "challenge"\n', 1, true), 'nor anything on what says its kind: ' .. text)
    click_detail('key file [×]', utf8.len 'key file [')
    T.ok(detail_text():find('key required [+text]', 1, true), 'required, its forms to add: ' .. detail_text())
    click_detail '[+store]'
    T.eq(edit.view().preview.networks[1].oper.credentials[1].key, {}, 'another form')
    T.ok(detail_text():find('store required [edit]', 1, true), detail_text())
end)

T.case('a required table not set reads so, and a socket is added as one of its kinds', function()
    config_pane((config_toml:gsub("profile = 'chat'\n", "profile = 'chat'\ntheme = 'classic'\n")))
    local vs = T.require 'hub.ui.control'.detail()
    local edit = T.require 'hub.runtime.config_edit'
    vs.open.ui = nil
    vs.open['networks.test'] = true
    edit.unset 'networks.test.identity'
    edit.unset 'networks.test.socket'
    local text = detail_text()
    T.ok(text:find('identity required [add]', 1, true), 'identity: ' .. text)
    T.ok(text:find('socket required [+tcp] [+sctp] [+unix]\n', 1, true), 'socket: ' .. text)
    click_detail '[+unix]'
    T.eq(edit.view().preview.networks[1].socket, {type = 'unix'}, 'added, its type set')
    text = detail_text()
    T.ok(text:find('socket unix [×]', 1, true) and text:find('path required [edit]', 1, true), 'open to fill in: ' .. text)
end)

T.case('the config pane keeps the row of the open table its first row is in', function()
    local more = {}
    for i = 1, 30 do table.insert(more, string.format("\n[[networks.buffers]]\nname = '#c%02d'\n", i)) end
    config_pane(config_toml .. table.concat(more))
    local vs = T.require 'hub.ui.control'.detail()
    vs.open.ui = nil
    vs.open['networks.test'] = true
    vs.open['networks.test.buffers'] = true
    vs.open['networks.test.buffers.3'] = true

    -- the row kept over the first that has `label`, or over the row `after`
    -- it
    local function kept(label, after)
        local y = 0
        for row in detail_text():gmatch '([^\n]*)\n?' do
            if row:find(label, 1, true) then break end
            y = y + 1
        end
        local scroll = y + (after or 0) - 1
        vs.scroll = scroll
        HUB.current.routes['ui.draw']()
        T.eq(vs.scroll, scroll, 'far enough from the bottom')
        return screen_row(0)
    end
    T.ok(kept('▸ 2 #c02'):find '▾ buffers 30 entries', "the list's: " .. screen_row(0))
    T.ok(screen_row(1):find('▸ 2 #c02', 1, true), 'over the row scrolled to: ' .. screen_row(1))
    T.ok(kept('▾ 3 #c03', 1):find('▾ 3 #c03', 1, true), "the entry's: " .. screen_row(0))
    T.ok(kept '▸ 4 #c04':find '▾ buffers 30 entries', "the list's again after it: " .. screen_row(0))
    T.ok(kept '▸ ui':find '^config ', "the file's, in no table: " .. screen_row(0))

    -- what is kept still folds
    kept '▸ 9 #c09'
    local x = utf8.len(screen_row(0), 1, (screen_row(0):find '▾')) - 1
    HUB.current.routes['ui.entry']('on_mouse', 0, x, false)
    T.eq(vs.open['networks.test.buffers'], nil, 'folded from the kept row')
end)

T.case('the whowas, certs and ban panes keep the heading of the section scrolled', function()
    boot()
    local control = T.require 'hub.ui.control'
    local function at_end(kind, data)
        control.open_detail(kind, 'test', data)
        HUB.current.routes['ui.draw']()
        T.ok(control.detail().max_scroll > 0, kind .. ' is long enough')
        key 'end'
        HUB.current.routes['ui.draw']()
        return screen_row(0)
    end

    local entries = {}
    for i = 1, 11 do
        entries[i] = {nick = 'n' .. i, user = 'u', host = 'h', gecos = 'g', ip = '192.0.2.1', server = 's', signoff = 'x'}
    end
    -- 5 rows an entry and a blank between: the last rows start in the 8th
    T.eq(at_end('whowas', {nick = 'n', entries = entries}), 'n8!u@h', 'whowas')
    HUB.current.routes['ui.entry']('on_mouse', 0, 0, false)
    T.eq({control.detail().kind, control.detail().data.name}, {'nick', 'n8'}, 'its nick still opens')

    -- the count under a filter is of all the entries, in a pane so short that
    -- only it is under the top row
    local height = tty_height
    tty_height = 7
    control.set_filter('detail', nil)
    control.open_detail('whowas', 'test', {nick = 'n', entries = entries})
    control.set_filter('detail', 'n')
    HUB.current.routes['ui.draw']()
    key 'end'
    HUB.current.routes['ui.draw']()
    T.eq({screen_row(0), screen_row(1)}, {'', '11 of 11 entries match'}, "not under the last entry's heading")
    tty_height = height

    local hits = {}
    for i = 1, 40 do hits[string.format('n%02d', i)] = {count = 1, user = 'u', host = 'h'} end
    T.eq(at_end('ban', {entry = {kind = 'kline', mask = '*@h', hits = hits}}), 'hit 40 users, 40 times', 'ban')

    local layers = {}
    for i = 1, 12 do layers[i] = {layer = i, handshake = {version = 'TLSv1.3', cipher = 'c'},
        server = {keys = {'sha256:00'}, text = 'subject\nissuer'}} end
    T.ok(at_end('certs', {net = 'test', phase = 'connected', layers = layers}):find '^layers%[%d+%] ', 'certs: ' .. screen_row(0))
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('the channel pane keeps the row of the list scrolled, and the key listing its heading', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    c:recv ':srv 005 me CHANMODES=eIbq,k,flj,mnst PREFIX=(ov)@+ :are supported'
    c:recv ':me!u@h JOIN #chan'
    for i = 1, 60 do c:recv(string.format(':srv 367 me #chan *!*@h%02d.example op!o@h 1700000000', i)) end
    c:recv ':srv 368 me #chan :End of Channel Ban List'
    control.open_detail('channel', 'test', {name = '#chan'})
    detail_text()
    local vs = control.detail()
    vs.scroll = 2
    HUB.current.routes['ui.draw']()
    T.eq(screen_row(0), '#chan', 'the channel')
    vs.open_lists = {b = true}
    detail_text()
    vs.scroll = 30
    HUB.current.routes['ui.draw']()
    T.ok(screen_row(0):find('bans: ▾ 60 entries', 1, true), 'the list: ' .. detail_text())
    T.ok(screen_row(1):find('.example', 1, true), 'over its entries')

    control.open_detail('bindings', nil, {})
    HUB.current.routes['ui.draw']()
    local first = screen_row(0)
    T.ok(first:find '^The .* view$', first)
    key 'end'
    HUB.current.routes['ui.draw']()
    T.eq(screen_row(0), 'While picking a color', 'the map its first row is in; the last is in sight')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

T.case('a list not set reads so, and open entries keep their place as others go', function()
    config_pane((config_toml .. "\n[[networks.buffers]]\nname = '#a'\n\n[[networks.buffers]]\nname = '#b'\n")
        :gsub("profile = 'chat'\n", "profile = 'chat'\ntheme = 'classic'\n"))
    local vs = T.require 'hub.ui.control'.detail()
    vs.open.ui = nil
    vs.open['networks.test'] = true
    vs.open['networks.test.buffers'] = true
    vs.open['networks.test.buffers.2'] = true
    vs.open['networks.test.buffers.2.mention'] = true
    local text = detail_text()
    T.ok(text:find('hide not set [+add]', 1, true), 'not set, unlike empty: ' .. text)
    -- the first goes: the second is first now, still open with its mention
    click_detail('1 #a [↑] [↓] [×]', utf8.len '1 #a [↑] [↓] [')
    T.eq({vs.open['networks.test.buffers.1'], vs.open['networks.test.buffers.1.mention'],
          vs.open['networks.test.buffers.2']}, {true, true, nil}, 'open state moved up with #b')
end)

T.case('? or M-? lists the keys that act here, over the pane it replaced, and again goes back', function()
    boot()
    local control = T.require 'hub.ui.control'
    control.set_view 'console'

    key('?')
    T.eq(control.detail().kind, 'bindings', 'opened')
    local text = detail_text()
    T.ok(text:find 'The console view', 'the view first')
    T.ok(text:find 'M%-h +show server notices', "the view's keys")
    T.ok(text:find 'Everywhere' and text:find 'M%-a +the next buffer', 'the global keys')
    T.ok(text:find 'While typing' and text:find 'C%-w +kill back', 'the keys of typing')
    T.ok(text:find('F1..F12', 1, true), 'a range by its label')
    T.ok(not text:find 'pane, back', 'no pane replaced')

    -- the keys it lists keep working while it is shown
    key('M-h')
    T.eq(control.view_state 'console'.show_snow, true, 'the view took M-h')
    T.eq(control.detail().kind, 'bindings', 'still shown')

    -- C-s filters the keys and what they do
    key('C-s')
    T.eq(HUB.state.ui.input.filter_target, 'detail', 'the pane takes the filter')
    type_text 'palette'
    key('enter')
    text = detail_text()
    T.ok(text:find 'M%-p +the formatting palette', 'kept')
    T.ok(not text:find 'M%-a' and not text:find 'The console view', 'the rest, and empty sections, left out')
    control.detail().filter = nil

    key('?')
    T.eq(control.detail(), nil, 'again, closed')

    -- over another pane, its keys come first, and ? goes back to it
    control.open_detail('jump', 'test', {})
    local jump = control.detail()
    key('?')
    text = detail_text()
    T.ok(text:find 'The jump pane, back with ←', 'the pane it replaced')
    T.ok(text:find('0-9, a-z, A-Z', 1, true), 'what its keypress takes')
    T.ok(text:find 'The jump pane' < text:find 'The console view', 'before the view')
    key('?')
    T.eq(control.detail(), jump, 'back to the jump pane')
    control.close_detail()

    -- while typing, ? is text and M-? opens it, the keys of typing first
    key('/')
    key('?')
    T.eq(control.detail(), nil, '? typed')
    key('M-?')
    T.eq(control.detail().kind, 'bindings', 'opened by M-?')
    text = detail_text()
    T.ok(text:find 'While typing' < text:find 'The console view', 'typing first')
    T.eq(HUB.state.ui.input.mode, 'command', 'still typing')
    key('M-?')
    T.eq(control.detail(), nil, 'closed by M-?')
    T.eq(T.log_lines 'error', {}, 'drawn')
end)

-- The ban pane ======================================================

local function snotice(c, server, text)
    c:recv(':' .. server .. ' NOTICE * :*** Notice -- ' .. text)
end

-- The ban pane's rows, drawn now
local function pane_rows()
    HUB.current.routes['ui.draw']()
    return rows_of(detail_pad())
end

-- Open the ban pane on the store's entry under a ban_key
local function show_ban(ban_key)
    local S = T.require 'hub.features.snotice.stores'.get 'test'
    local entry = T.require 'hub.lib.OrderedMap'.lookup(S.klines, ban_key)
    T.ok(entry, 'an entry ' .. ban_key)
    T.require 'hub.ui.control'.open_detail('ban', 'test', {entry = entry})
    return entry
end

T.case('the ban pane shows a ban and the users it hit, live', function()
    local c = boot()
    snotice(c, 'a.example', 'Client connecting: n1 (~u@h1) [192.0.2.9] {users} <*> [g]')
    snotice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [spam]')
    snotice(c, 'a.example', 'Disconnecting K-Lined user n1[~u@h1] (*@192.0.2.9)')
    show_ban 'kline *@192.0.2.9'
    local text = detail_text()
    T.ok(text:find('K-Line *@192.0.2.9', 1, true), text)
    for _, row in ipairs {
        '^ +state: in force$',
        '^ +by: op %(op!o@staff/op%)$',
        '^ +reported: a%.example$',
        '^ +duration: 1%.0 h$',
        '^ +reason: spam$',
        '^hit 1 user, 1 time$',
        '^  n1      ~u@h1$',
    } do
        T.ok(has_row(pane_rows(), row), row .. ' in ' .. text)
    end

    snotice(c, 'b.example', 'Rejecting K-Lined user n2[~u@h2] [192.0.2.9] (*@192.0.2.9)')
    snotice(c, 'b.example', 'Rejecting K-Lined user n2[~u@h2] [192.0.2.9] (*@192.0.2.9)')
    local rows = pane_rows()
    T.ok(has_row(rows, '^hit 2 users, 3 times$'), 'a later hit shows')
    T.ok(has_row(rows, '^  n2   ×2 ~u@h2  192%.0%.2%.9$'), 'most hits first, with the address apart')

    snotice(c, 'a.example', 'op!o@staff/op{op} has removed the global K-Line for: [*@192.0.2.9]')
    T.ok(has_row(pane_rows(), '^ +state: removed  by op %(op!o@staff/op%)$'), 'and its end')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case("the nick pane's kline chip works while the network is down for a nick cliconn has", function()
    local c = boot()
    local oper = T.require 'hub.features.oper'
    local bus = T.require 'hub.runtime.bus'
    snotice(c, 'a.example', 'Client connecting: known (u@h.example) [192.0.2.1] {users} <*> [g]')
    c:finish 'reset'
    bus.emit('chat.show_nick', {net = 'test', target = 'Someone'})
    click_detail('[kline]', 1)
    T.eq({oper.get('test').staged, T.log_lines 'error'}, {nil, {}}, 'disabled: a lookup needs the server')
    bus.emit('chat.show_nick', {net = 'test', target = 'known'})
    click_detail('[kline]', 1)
    T.eq(oper.get('test').staged.mask, 'u@192.0.2.1', 'staged')
end)

T.case("the ban pane stages its ban's removal, and cancels or sends it", function()
    local c = boot()
    local oper = T.require 'hub.features.oper'
    snotice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [spam]')
    snotice(c, 'a.example', 'op!o@staff/op{op} added D-Line for [198.51.100.0/24] [x]')
    snotice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. X-Line for [*bot*] [bots]')
    snotice(c, 'a.example', 'op!o@staff/op{op} added RESV for [#spam] [spam]')
    c:take()

    show_ban 'kline *@192.0.2.9'
    click_detail '[unkline]'
    T.eq(c:take(), {'TESTKLINE *@192.0.2.9'}, 'checked with TESTKLINE')
    c:recv ':srv 725 me k 60 *@192.0.2.9 :spam'
    local text = detail_text()
    T.ok(text:find('[CANCEL UNKLINE] [UNKLINE *@192.0.2.9]', 1, true), text)
    click_detail '[CANCEL UNKLINE]'
    T.eq(oper.get('test').staged, nil, 'canceled')
    T.ok(detail_text():find('[unkline]', 1, true), 'to stage again')

    for _, case in ipairs {
        {'kline *@192.0.2.9', 'unkline', 'UNKLINE *@192.0.2.9'},
        {'dline 198.51.100.0/24', 'undline', 'UNDLINE 198.51.100.0/24'},
        {'xline *bot*', 'unxline', 'UNXLINE *bot*'},
        {'resv #spam', 'unresv', 'UNRESV #spam'},
    } do
        local ban_key, chip, line = case[1], case[2], case[3]
        show_ban(ban_key)
        click_detail('[' .. chip .. ']')
        c:take()
        click_detail('[' .. line .. ']')
        T.eq(c:take(), {line}, 'sent: ' .. line)
        T.eq(oper.get('test').staged, nil, 'and no longer staged')
    end

    -- a ban that has ended has nothing to remove
    snotice(c, 'a.example', 'Temporary X-line for [*bot*] expired')
    show_ban 'xline *bot*'
    click_detail '[unxline]'
    T.eq({oper.get('test').staged, c:take()}, {nil, {}}, 'disabled once ended')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('the ban pane tests a ban as its kind is tested, and comes back', function()
    local c = boot()
    snotice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [spam]')
    snotice(c, 'a.example', 'op!o@staff/op{op} added D-Line for [198.51.100.0/24] [x]')
    snotice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. X-Line for [*bot*] [bots]')
    snotice(c, 'a.example', 'op!o@staff/op{op} added RESV for [#spam] [spam]')
    snotice(c, 'a.example', 'op!o@staff/op{op} added RESV for [spambot] [spam]')
    c:take()
    local control = T.require 'hub.ui.control'

    show_ban 'kline *@192.0.2.9'
    click_detail '[test]'
    T.eq(c:take(), {'TESTKLINE *@192.0.2.9'}, 'a K-Line by TESTKLINE')
    c:recv ':srv 725 me k 60 *@192.0.2.9 :spam'
    T.eq(HUB.state.ui.detail.kind, 'listing', 'the reply')
    T.ok(control.can_go_back(), 'followed from the pane')

    for ban_key, line in pairs {
        ['dline 198.51.100.0/24'] = 'TESTKLINE 198.51.100.0/24',
        ['xline *bot*'] = 'TESTGECOS *bot*',
        ['resv #spam'] = 'TESTLINE #spam',
        ['resv spambot'] = 'TESTLINE spambot!*@*',
    } do
        show_ban(ban_key)
        click_detail '[test]'
        T.eq(c:take(), {line}, ban_key)
        c:recv ':srv 726 me x :No matches'
    end
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case("the ban pane's →cliexit shows the users the ban disconnected", function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    snotice(c, 'a.example', 'Client connecting: n1 (~u@h1) [192.0.2.9] {users} <*> [g]')
    snotice(c, 'a.example', 'Client connecting: n2 (~u@h2) [192.0.2.8] {users} <*> [g]')
    snotice(c, 'a.example', "op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [it's spam]")
    snotice(c, 'a.example', 'Disconnecting K-Lined user n1[~u@h1] (*@192.0.2.9)')
    snotice(c, 'a.example', 'Client exiting: n1 (~u@h1) [K-Lined] [192.0.2.9]')
    snotice(c, 'a.example', 'Client exiting: n2 (~u@h2) [Quit: bye] [192.0.2.8]')
    show_ban 'kline *@192.0.2.9'
    click_detail '→cliexit'
    T.eq(HUB.state.ui.view, 'cliexit', 'cliexit')
    local query = control.view_state('cliexit').prefilter
    T.eq(query, "ban 'kline *@192.0.2.9'", 'prefiltered by the ban')
    local matches = T.require 'hub.lib.matchdsl'.compile(query)
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local shown = {}
    for exit in OrderedMap.each(T.require 'hub.features.snotice.stores'.get('test').exits) do
        if matches(exit) then table.insert(shown, exit.nick) end
    end
    T.eq(shown, {'n1'}, 'the user it disconnected, not the other')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('the ban pane shows a kill, and has nothing to stage without oper', function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {{
        id = 'test', features = {oper = false, admin = false, topology = false},
        socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'},
    }}}}
    local c = fake.last()
    T.register(c)
    c:recv ':srv 221 me +o'
    snotice(c, 'a.example', 'Received KILL message for v!u@h.example. From killer Path: x!killer (go away)')
    snotice(c, 'a.example', 'op!o@staff/op{op} added global 60 min. K-Line for [*@192.0.2.9] [spam]')
    c:take()

    show_ban 'kill v'
    local rows = pane_rows()
    T.ok(has_row(rows, '^ +by: killer$') and has_row(rows, '^ +user: v!u@h%.example$')
        and has_row(rows, '^ +reason: go away$'), detail_text())
    T.eq(detail_text():find('[test]', 1, true), nil, 'no chips for a kill')

    show_ban 'kline *@192.0.2.9'
    click_detail '[unkline]'
    click_detail '[test]'
    T.eq(c:take(), {}, 'disabled without oper')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case("shift-clicking a network on the status bar dismisses its unseen chat", function()
    local c = boot()
    local chat = T.require 'hub.features.chat'
    T.require 'hub.ui.control'.set_view 'console'
    c:recv ':me!u@h JOIN #c'
    c:recv ':alice!a@h PRIVMSG #c :hello me'
    local alice = chat.buffer('test', '#c')
    T.eq(chat.unseen 'test', 'activity', 'unseen chat waiting')
    T.ok(status_bar():find('test+', 1, true), 'marked on the bar')

    local bar = status_bar()
    local at = bar:find('test+', 1, true)
    HUB.current.routes['ui.entry']('on_mouse', tty_height - 1, utf8.len(bar, 1, at) - 1, true)
    T.eq({chat.unseen 'test', alice.activity, alice.mention}, {nil, 0, false}, 'dismissed')
    T.ok(alice.first_unseen, 'where reading left off is kept')
    T.ok(not status_bar():find('test+', 1, true), 'unmarked')
    T.eq(HUB.state.ui.view, 'console', 'and we stay where we were')
end)

T.case("shift-clicking a buffer the buffer view lists as unseen dismisses it", function()
    local c = boot()
    local chat = T.require 'hub.features.chat'
    local control = T.require 'hub.ui.control'
    control.set_view 'buffer'
    c:recv ':me!u@h JOIN #here'
    c:recv ':me!u@h JOIN #there'
    T.require 'hub.ui.talk'.set_target('test', '#here')
    c:recv ':alice!a@h PRIVMSG #there :over there'
    local there = chat.buffer('test', '#there')
    T.ok(status_bar():find(' #there', 1, true), 'listed as unseen')

    local bar = status_bar()
    local at = bar:find(' #there', 1, true) + 1
    HUB.current.routes['ui.entry']('on_mouse', tty_height - 1, utf8.len(bar, 1, at) - 1, true)
    T.eq({there.activity, there.mention}, {0, false}, 'dismissed')
    T.ok(there.first_unseen, 'where reading left off is kept')
    T.ok(not status_bar():find(' #there', 1, true), 'no longer listed')
    T.eq(T.require 'hub.ui.talk'.target 'test', '#here', 'and we stay in the buffer we were in')
end)

T.case("the ban pane's →cliexit shows its own network's, after a switch to another", function()
    local fake = FakeTransport.new()
    T.boot {ui = true, transport = fake, config = {networks = {T.network('test'), T.network('other')}}}
    local control = T.require 'hub.ui.control'
    control.open_detail('ban', 'test', {entry = {kind = 'kline', mask = '*@192.0.2.9', timestamp = 0}})
    control.set_current_net 'other'
    click_detail '→cliexit'
    T.eq({control.current_net(), HUB.state.ui.view}, {'test', 'cliexit'}, "the ban's network")
end)

T.run()
