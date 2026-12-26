-- Chat buffers, routing, history, CTCP, notifications and the crypto
-- commands.
--
-- Run with:  snowcone tests/hub/test-chat.lua

-- A test reads what it expects to be there, and a nil fails it
---@diagnostic disable: need-check-nil

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local FakeTransport = dofile(here .. '/fake_transport.lua')
-- for the keymap, which Tab completion goes through
dofile(here .. '/fake_ncurses.lua').install()

local function boot(extra, global, overrides)
    local c, _, fake = T.boot_registered {net = extra, config = global, overrides = overrides,
        caps = 'draft/chathistory', isupport = 'CHANTYPES=# MONITOR=100 CHATHISTORY=50 STATUSMSG=@+'}
    return c, T.require 'hub.features.chat', fake
end

local function tablex_find(list, value)
    for _, v in ipairs(list) do if v == value then return true end end
    return false
end

local function texts(buffer)
    local list = {}
    for line in T.require 'hub.lib.OrderedMap'.reveach(buffer.lines) do
        local msg = line.msg
        table.insert(list, tostring(msg.command) .. ' ' .. table.concat(msg, ' '))
    end
    return list
end

T.case('buffers fold with the casemapping the server announces, before and after', function()
    local c, chat, fake = boot()
    local function keys()
        local list = {}
        for key in pairs(chat.get('test').buffers) do table.insert(list, key) end
        table.sort(list)
        return list
    end
    chat.open('test', '#a{b}')
    c:recv ':srv 005 me CASEMAPPING=ascii :are supported'
    c:recv ':me!u@h JOIN #a{b}'
    T.eq(keys(), {'#A{B}'}, 'one buffer for the channel')
    T.ok(chat.buffer('test', '#A{B}'), 'found in either case')
    T.eq(chat.buffer('test', '#a[b]'), nil, 'not a different channel')

    -- between connections the last casemapping still holds
    local manager = T.require 'hub.net.manager'
    manager.disconnect 'test'
    c:finish()
    chat.open('test', '#c{d}')
    T.ok(chat.buffer('test', '#C{D}'), 'ascii while disconnected')
    T.eq(chat.buffer('test', '#c[d]'), nil, 'not rfc1459')

    -- a coarser casemapping merges what now folds alike
    chat.open('test', '#a[b]')
    T.eq(#keys(), 3, 'apart under ascii')
    manager.connect 'test'
    c = fake.last()
    c:con()
    c:recv ':srv CAP * LS :'
    c:recv ':srv 001 me :Welcome'
    c:recv ':srv 005 me CASEMAPPING=rfc1459 :are supported'
    T.eq(keys(), {'#A[B]', '#C[D]'}, 'merged')
end)

T.case("an error about a change in a channel shows in its buffer", function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #c'
    chat.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :hi'
    c:take()
    c:recv ":srv 482 me #c :You're not a channel operator"
    c:recv ":srv 441 me alice #c :They aren't on that channel"
    c:recv ':srv 478 me #c b :Channel ban list is full'
    c:recv ':srv 437 me bob :Nick/channel is temporarily unavailable'
    T.eq(texts(chat.buffer('test', '#c')), {
        'JOIN #c',
        "482 me #c You're not a channel operator",
        "441 me alice #c They aren't on that channel",
        '478 me #c b Channel ban list is full',
    }, 'the channel, found where each numeric names it')
    T.eq(#texts(chat.buffer('test', 'bob')), 1, 'a nick named where a channel can be is not one')
end)

T.case('without labeled-response, a refusal marks our newest line there', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #m'
    chat.say('test', '#m', 'first')
    chat.say('test', '#m', 'second')
    chat.say('test', '#m', 'third')
    c:take()
    local buffer = chat.buffer('test', '#m')
    local function receipts()
        local list = {}
        for line in T.require 'hub.lib.OrderedMap'.reveach(buffer.lines) do
            local msg = line.msg
            if msg.source == '>>>' then table.insert(list, line.receipt or '-') end
        end
        return list
    end
    c:recv ':srv 404 me #m :Cannot send to nick/channel'
    T.eq(receipts(), {'-', '-', 'rejected'}, 'the newest')
    T.eq(chat.newest(buffer).rejection, 'Cannot send to nick/channel', 'with the reason')
    c:recv ':srv 404 me #m :Cannot send to nick/channel'
    T.eq(receipts(), {'-', 'rejected', 'rejected'}, 'a second error reaches the line before')
    c:recv ':srv 404 me #other :Cannot send to nick/channel'
    T.eq(receipts(), {'-', 'rejected', 'rejected'}, 'another target marks nothing here')
end)

T.case('a refused or forwarded JOIN shows in the buffer', function()
    local c, chat = boot()
    chat.talk('test', '#ban')
    c:take()
    c:recv ':srv 474 me #ban :Cannot join channel (+b) - you are banned'
    T.eq(texts(chat.buffer('test', '#ban')), {'474 me #ban Cannot join channel (+b) - you are banned'}, 'refused')
    c:recv ':srv 474 me #other :Cannot join channel (+b) - you are banned'
    T.eq(chat.buffer('test', '#other'), nil, 'no buffer opened for a refusal')

    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'chat.forward', 'test', function(ev) table.insert(events, ev) end)
    chat.talk('test', '#angularjs')
    c:take()
    c:recv ':srv 470 me #angularjs #angular :Forwarding to another channel'
    c:recv ':me!u@h JOIN #angular'
    local line = '470 me #angularjs #angular Forwarding to another channel'
    T.eq(texts(chat.buffer('test', '#angularjs')), {line}, 'in the buffer joined')
    T.eq(texts(chat.buffer('test', '#angular')), {line, 'JOIN #angular'}, 'and the one forwarded to')
    T.eq(#events, 1, 'one forward')
    T.eq({events[1].from, events[1].to}, {'#angularjs', '#angular'}, 'reported')
end)

T.case('channel and private messages go to buffers', function()
    local c, chat = boot({mention = {patterns = {'%f[%w]me%f[^%w]'}}})
    c:recv ':me!u@h JOIN #chan'
    T.eq(c:take(), {'CHATHISTORY LATEST #chan * 50'}, 'history for a new buffer')
    c:recv ':alice!a@h PRIVMSG #chan :hello all'
    c:recv ':alice!a@h PRIVMSG #chan :hello me'
    c:recv ':bob!b@h PRIVMSG me :psst'
    c:recv ':srv NOTICE * :*** Notice -- not chat'

    local chan = chat.buffer('test', '#CHAN')
    T.eq(texts(chan), {'JOIN #chan', 'PRIVMSG #chan hello all', 'PRIVMSG #chan hello me'}, 'channel')
    T.eq({chan.activity, chan.mention}, {2, true}, 'activity and mention')
    local inbox = chat.buffer('test', chat.inbox)
    T.eq(texts(inbox), {'PRIVMSG me psst'}, 'a private message from someone without a buffer in the inbox')
    T.eq(inbox.mention, true, 'private messages mention')
    T.eq(chat.buffer('test', 'bob'), nil, 'no buffer for its sender')
    T.eq(chat.buffer('test', '*'), nil, 'server notices are not chat')

    chat.look(chan)
    T.eq({chan.activity, chan.mention}, {0, false}, 'seen')
end)

T.case('mentions match the text without formatting or action framing', function()
    local c, chat = boot({mention = {patterns = {'^me:', '^waves at me$'}}})
    c:recv ':me!u@h JOIN #chan'
    local chan = chat.buffer('test', '#chan')
    c:recv ':alice!a@h PRIVMSG #chan :\x02me\x02: hi'
    T.eq(chan.mention, true, 'formatting ignored')
    chat.look(chan)
    c:recv ':alice!a@h PRIVMSG #chan :\x01ACTION waves at \x0304me\x01'
    T.eq(chan.mention, true, 'an action matched by its text')
    chat.look(chan)
    c:recv ':alice!a@h PRIVMSG #chan :\x01ACTION waves at me'
    T.eq(chan.mention, true, 'the closing \\x01 may be missing')
end)

T.case("the server's answer to our ban is a server notice, not chat", function()
    local c, chat = boot()
    c:recv ':srv.example NOTICE me :Added global 1440 min. K-Line [*@192.0.2.1]'
    c:recv ':srv.example NOTICE me :Un-klined [*@192.0.2.1] from global k-lines'
    T.eq(chat.buffer('test', 'srv.example'), nil, 'no buffer for the server')
    c:recv ':srv.example NOTICE me :something else'
    T.eq(texts(chat.buffer('test', 'srv.example')), {'NOTICE me something else'}, 'its other notices are chat')
end)

T.case("a buffer's own mention patterns and activity = false change how its messages count", function()
    local buffers = {
        {name = '#Every', mention = {patterns = {''}}}, {name = '#none', mention = {patterns = {}}},
        {name = '#quiet', activity = false}, {name = '#silent', mention = {patterns = {}}, activity = false},
        {name = '#plain'}, {name = 'Bob', mention = {patterns = {}}}, {name = 'carol', mention = {patterns = {'urgent'}}},
    }
    local c, chat = boot({buffers = buffers, mention = {patterns = {'ping'}}})
    local function counts(name)
        local buffer = chat.buffer('test', name)
        return {buffer.activity, buffer.mention}
    end
    for _, name in ipairs {'#every', '#none', '#quiet', '#silent', '#plain'} do
        c:recv(':me!u@h JOIN ' .. name)
        c:recv(':alice!a@h PRIVMSG ' .. name .. ' :hello')
    end
    T.eq(counts '#every', {1, true}, "[''] makes every message a mention, the name in any case")
    T.eq(counts '#none', {1, false}, 'an ordinary message')
    T.eq(counts '#quiet', {0, false}, 'activity = false: an ordinary message is seen')
    T.eq(counts '#silent', {0, false}, 'both')
    T.eq(counts '#plain', {1, false}, 'no settings')
    T.eq(#texts(chat.buffer('test', '#quiet')), 2, 'its messages are kept')

    for _, name in ipairs {'#none', '#quiet', '#silent', '#plain'} do
        c:recv(':alice!a@h PRIVMSG ' .. name .. ' :ping me')
    end
    T.eq(counts '#none', {2, false}, "[] replaces the network's patterns")
    T.eq(counts '#quiet', {1, true}, 'activity = false: a mention marks it')
    T.eq(counts '#silent', {0, false}, 'nothing marks it')
    T.eq(counts '#plain', {2, true}, "the network's patterns")

    -- a private buffer's patterns replace "every message to us"
    c:recv ':bob!b@h PRIVMSG me :psst'
    T.eq(counts 'bob', {1, false}, 'not a mention')
    c:recv ':carol!c@h PRIVMSG me :hi'
    T.eq(counts 'carol', {1, false}, 'not matching')
    c:recv ':carol!c@h PRIVMSG me :urgent'
    T.eq(counts 'carol', {2, true}, 'matching')
    c:recv ':dave!d@h PRIVMSG me :hi'
    T.eq(counts(chat.inbox), {1, true}, 'without settings, in the inbox, a mention')

    -- a reload applies to later messages
    buffers[4] = {name = '#silent', mention = {patterns = {''}}}
    T.ok(T.reload {config = {networks = {{id = 'test', socket = {type = 'tcp', host = 'test.example', port = 6667},
        identity = {nick = 'me'}, buffers = buffers}}}}, 'reloaded')
    c:recv ':alice!a@h PRIVMSG #silent :now'
    T.eq(counts '#silent', {1, true}, 'the new settings')
end)

T.case('global mention patterns apply without network ones', function()
    local c, chat = boot(nil, {mention = {patterns = {'snowcone'}}})
    c:recv ':alice!a@h PRIVMSG #c :I like snowcone'
    T.eq(chat.buffer('test', '#c').mention, true, 'global pattern')
end)

T.case('mention regexes, and a level setting either list replaces both below it', function()
    if not pcall(require, 'rex_pcre2') then return end
    local buffers = {
        {name = '#own', mention = {regexes = {'^deploy (failed|stuck)$'}}},
        {name = 'bob', mention = {regexes = {'(?i)^URGENT'}}},
    }
    local c, chat = boot({buffers = buffers, mention = {regexes = {'\\bme\\b'}}},
        {mention = {patterns = {'snowcone'}}})
    local function mention(name) return chat.buffer('test', name).mention end
    c:recv ':alice!a@h PRIVMSG #c :I like snowcone'
    T.eq(mention '#c', false, "the network's regexes replace the global patterns")
    c:recv ':alice!a@h PRIVMSG #c :hello me'
    T.eq(mention '#c', true, "the network's regex")
    c:recv ':alice!a@h PRIVMSG #own :hello me'
    T.eq(mention '#own', false, "the buffer's own replace the network's")
    c:recv ':alice!a@h PRIVMSG #own :deploy stuck'
    T.eq(mention '#own', true, "the buffer's own regex")
    c:recv ':bob!b@h PRIVMSG me :hi'
    T.eq(mention 'bob', false, 'a private buffer with regexes: not every message')
    c:recv ':bob!b@h PRIVMSG me :urgent: look'
    T.eq(mention 'bob', true, '(?i) ignores case')
end)

T.case('mention patterns are Lua patterns whatever is installed', function()
    local c, chat = boot({mention = {patterns = {'a%d'}}})
    c:recv ':alice!a@h PRIVMSG #c :a\\d'
    T.eq(chat.buffer('test', '#c').mention, false, 'not read as a regex')
    c:recv ':alice!a@h PRIVMSG #d :a1'
    T.eq(chat.buffer('test', '#d').mention, true, 'a Lua pattern')
end)

T.case('hide rules classify messages as they reach each buffer', function()
    local fake = FakeTransport.new()
    local hide = {
        {buffer = '#audit', nick = 'OperServ', pattern = '^KLINE:EXPIRE:'},
        {account = 'statusbot'},
        {nick = 'actor', pattern = '^waves'},
        {buffer = '#small', command = {'JOIN', 'QUIT'}, action = 'show'},
        {nick = 'me'},
    }
    if pcall(require, 'rex_pcre2') then
        table.insert(hide, 1, {nick = 'ci', regex = '(?i)^build \\d+ passed$'})
    end
    T.boot {transport = fake, config = {mention = {patterns = {'me'}}, networks = {
        {id = 'test', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'me'}, hide = hide}}}}
    local chat = T.require 'hub.features.chat'
    local c = fake.last()
    T.register(c, {caps = 'batch draft/chathistory message-tags', isupport = 'CHANTYPES=# CHATHISTORY=50'})
    for _, name in ipairs {'#audit', '#small', '#other'} do c:recv(':me!u@h JOIN ' .. name) end
    local events = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'chat.message', 'test', function(ev)
        table.insert(events, ev)
    end)
    local function hidden(name)
        local buffer = chat.buffer('test', name)
        local list = {}
        for line in T.require 'hub.lib.OrderedMap'.reveach(buffer.lines) do
            local msg = line.msg
            if chat.hidden(line) then table.insert(list, tostring(msg.command) .. ' ' .. (msg[2] or msg[1] or '')) end
        end
        return list
    end

    T.eq(hidden '#audit', {}, 'our own joins are never hidden')
    c:recv ':OperServ!s@services PRIVMSG #audit :KLINE:EXPIRE: me *@192.0.2.1'
    c:recv ':OperServ!s@services PRIVMSG #other :KLINE:EXPIRE: *@192.0.2.1'
    T.eq(hidden '#audit', {'PRIVMSG KLINE:EXPIRE: me *@192.0.2.1'}, 'in the buffer the rule names')
    T.eq(hidden '#other', {}, 'not in another')
    T.eq({chat.buffer('test', '#audit').mention, chat.buffer('test', '#audit').activity}, {false, 0},
        'never a mention or activity')
    T.eq({events[1].hidden, events[1].mention, events[2].hidden}, {true, false, false}, 'the events say so')

    c:recv '@account=StatusBot :sb!s@h NOTICE #other :status'
    c:recv ':sb!s@h NOTICE #other :no account tag'
    c:recv ':actor!a@h PRIVMSG #other :\x01ACTION waves\x01'
    c:recv ':actor!a@h PRIVMSG #other :\x01ACTION waves again'
    c:recv ':actor!a@h PRIVMSG #other :\x01ACTION smiles\x01'
    T.eq(hidden '#other', {'NOTICE status', 'PRIVMSG \x01ACTION waves\x01', 'PRIVMSG \x01ACTION waves again'},
        'the account in any case, and an action without its framing, closed or not')
    if hide[1].regex then
        c:recv ':ci!c@h PRIVMSG #other :BUILD 12 passed'
        c:recv ':ci!c@h PRIVMSG #other :build 13 failed'
        T.eq(#hidden '#other', 4, 'a regex')
    end

    -- a QUIT is the same message in each buffer, decided in each
    c:recv ':alice!a@h JOIN #small'
    c:recv ':alice!a@h JOIN #other'
    c:recv ':alice!a@h QUIT :bye'
    local function last(name)
        local buffer = chat.buffer('test', name)
        ---@diagnostic disable-next-line: param-type-mismatch
        return chat.hidden(chat.newest(buffer))
    end
    T.eq({last '#small', last '#other'}, {false, true}, "a show rule in #small, the built-in rule in #other")
    local quit = chat.newest(chat.buffer('test', '#other'))
    ---@cast quit hub.ChatLine
    T.eq(quit.hide.rule, 'built-in', 'decided by')
    T.eq(chat.newest(chat.buffer('test', '#small')).hide.rule, #hide - 1, 'by position')

    -- what we send matches no rule
    chat.say('test', '#other', 'from me')
    T.eq(last '#other', false, 'ours')

    -- our nick change: the model has taken the new nick when chat hears it
    c:recv ':me!u@h NICK newme'
    T.eq({last '#small', last '#other'}, {false, false}, 'our own NICK')
    c:recv ':newme!u@h NICK me'

    -- history is classified as it is merged, and what was there keeps how it was
    c:recv ':srv BATCH +h chathistory #audit'
    c:recv '@batch=h;msgid=x1;time=2026-01-01T00:00:00.000Z :OperServ!s@services PRIVMSG #audit :KLINE:EXPIRE: *@192.0.2.9'
    c:recv ':srv BATCH -h'
    T.eq(#hidden '#audit', 2, 'from history too')
    T.eq(chat.find(chat.buffer('test', '#audit'), 'x1').epoch, 1767225600, 'with the day it happened')

    -- a reload applies to later messages only
    T.ok(T.reload {config = {networks = {{id = 'test', socket = {type = 'tcp', host = 'h', port = 1},
        identity = {nick = 'me'}}}}}, 'reloaded without rules')
    c:recv ':OperServ!s@services PRIVMSG #audit :KLINE:EXPIRE: *@192.0.2.10'
    T.eq(#hidden '#audit', 2, 'kept, and the new one shown')
end)

T.case('a hide rule names a numeric by its digits', function()
    local c, chat = boot({hide = {{command = '474'}}})
    c:recv ':me!u@h JOIN #c'
    c:recv ':srv 474 me #c :Cannot join channel (+b) - you are banned'
    local buffer = chat.buffer('test', '#c')
    ---@diagnostic disable-next-line: param-type-mismatch
    T.eq(chat.hidden(chat.newest(buffer)), true, 'matched')
end)

T.case('discard rules keep messages out of buffers, history and replies', function()
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {{id = 'test', socket = {type = 'tcp', host = 'h', port = 1},
        identity = {nick = 'me'}, hide = {
            {nick = 'spambot', action = 'discard'},
            {buffer = '#c', pattern = '^!', action = 'discard'},
            {nick = 'me', action = 'discard'},
        }}}}}
    local chat = T.require 'hub.features.chat'
    local c = fake.last()
    T.register(c, {caps = 'batch draft/chathistory', isupport = 'CHANTYPES=# CHATHISTORY=50 MONITOR=10'})
    c:recv ':me!u@h JOIN #c'
    c:take()
    local events = 0
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'chat.message', 'test', function() events = events + 1 end)

    c:recv ':spambot!s@h PRIVMSG me :buy now'
    c:recv ':spambot!s@h PRIVMSG me :\x01VERSION\x01'
    T.eq(chat.buffer('test', 'spambot'), nil, 'no buffer opened')
    T.eq(c:take(), {}, 'no history, MONITOR or CTCP reply')
    c:recv ':alice!a@h PRIVMSG #c :!trigger'
    c:recv ':alice!a@h PRIVMSG #c :hello'
    c:recv ':spambot!s@h JOIN #c'
    T.eq(texts(chat.buffer('test', '#c')), {'JOIN #c', 'PRIVMSG #c hello'}, 'only what no rule discards')
    T.eq({events, chat.buffer('test', '#c').activity}, {1, 1}, 'nothing else counted')
    local console = {}
    for msg in T.require 'hub.lib.OrderedMap'.each(HUB.state.nets.test.console) do
        table.insert(console, msg[2])
    end
    T.ok(tablex_find(console, 'buy now') and tablex_find(console, '!trigger'), 'the console shows them')

    chat.say('test', '#c', '!mine')
    T.eq(#texts(chat.buffer('test', '#c')), 3, 'ours is never discarded')

    c:recv ':srv BATCH +h chathistory #c'
    c:recv '@batch=h;msgid=h1;time=2026-01-01T00:00:00.000Z :spambot!s@h PRIVMSG #c :old spam'
    c:recv '@batch=h;msgid=h2;time=2026-01-01T00:00:01.000Z :bob!b@h PRIVMSG #c :old news'
    c:recv ':srv BATCH -h'
    T.eq(texts(chat.buffer('test', '#c'))[1], 'PRIVMSG #c old news', 'discarded from history too')
    T.eq(#texts(chat.buffer('test', '#c')), 4, 'and only that')
end)

T.case('statusmsg, echo and membership changes', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #c'
    c:recv ':alice!a@h JOIN #c'
    c:recv ':alice!a@h PRIVMSG @#c :ops only'
    local msg = chat.newest(chat.buffer('test', '#c'))
    T.eq(msg.msg.statusmsg, '@', 'statusmsg prefix')

    chat.say('test', '#c', 'from me')
    T.eq(texts(chat.buffer('test', '#c'))[4], 'PRIVMSG #c from me', 'echoed')
    T.eq(chat.buffer('test', '#c').activity, 1, 'our own messages are not activity')

    chat.open('test', 'alice')
    c:recv ':alice!a@h PRIVMSG me :hi'
    c:recv ':alice!a@h NICK alicia'
    T.eq(chat.buffer('test', 'alice'), nil, 'renamed buffer gone from the old name')
    local renamed = chat.buffer('test', 'alicia')
    T.eq(renamed.name, 'alicia', 'buffer follows the nick')
    T.eq(texts(chat.buffer('test', '#c'))[5], 'NICK alicia', 'nick change in the channel')

    c:recv ':alicia!a@h SETNAME :Alicia A.'
    T.eq(texts(chat.buffer('test', '#c'))[6], 'SETNAME Alicia A.', 'realname change in the channel')
    T.eq(texts(renamed)[3], 'SETNAME Alicia A.', 'and in the private buffer')

    c:recv ':alicia!a@h QUIT :bye'
    T.eq(texts(chat.buffer('test', '#c'))[7], 'QUIT bye', 'quit in the channel the user was in')
    T.eq(texts(renamed)[4], 'QUIT bye', 'and in the private buffer')
end)

T.case('what chat makes of a message is on its line, not the message the console shares', function()
    local c, chat = boot({mention = {patterns = {'me'}}})
    c:recv ':me!u@h JOIN #c'
    -- without labels, the console's message is the buffer's
    chat.say('test', '#c', 'refused')
    c:recv ':srv 404 me #c :Cannot send to nick/channel'
    c:recv ':alice!a@h PRIVMSG @#c :me: ops only'
    c:recv ':alice!a@h PRIVMSG me :to the inbox'

    local OrderedMap = T.require 'hub.lib.OrderedMap'
    local console = HUB.state.nets.test.console
    local lines = {}
    for _, name in ipairs {'#c', chat.inbox} do
        for line in OrderedMap.reveach(chat.buffer('test', name).lines) do
            if line.msg.command == 'PRIVMSG' then table.insert(lines, line) end
        end
    end
    T.eq({lines[1].receipt, lines[2].mention, lines[3].peer},
        {'rejected', true, 'alice'}, 'on the lines')
    for _, line in ipairs(lines) do
        T.ok(OrderedMap.find(console, function(msg) return msg == line.msg end), 'the message is shared')
        for _, mark in ipairs {'receipt', 'rejection', 'mention', 'peer', 'context', 'hide'} do
            T.eq(line.msg[mark], nil, mark .. ' is not on the message')
        end
    end
end)

T.case('channel lines keep the modes their sender had then', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #c'
    c:recv ':srv 353 me = #c :@me +alice bob'
    c:recv ':srv 366 me #c :End of /NAMES list.'
    c:recv ':alice!a@h PRIVMSG #c :voiced'
    local before = chat.newest(chat.buffer('test', '#c'))
    c:recv ':srv MODE #c -v+o alice alice'
    c:recv ':alice!a@h PRIVMSG #c :opped'
    local after = chat.newest(chat.buffer('test', '#c'))
    T.eq({before.msg.member_modes, after.msg.member_modes}, {{v = true}, {o = true}}, 'as of each line')
    c:recv ':bob!b@h PRIVMSG #c :plain'
    T.eq(chat.newest(chat.buffer('test', '#c')).msg.member_modes, {}, 'a member without modes')
    c:recv ':eve!e@h PRIVMSG #c :from outside'
    T.eq(chat.newest(chat.buffer('test', '#c')).msg.member_modes, nil, 'not a member')
    c:recv ':alice!a@h PRIVMSG me :private'
    T.eq(chat.newest(chat.buffer('test', chat.inbox)).msg.member_modes, nil, 'not in a channel')
    chat.say('test', '#c', 'mine')
    T.eq(chat.newest(chat.buffer('test', '#c')).msg.member_modes, {o = true}, 'ours when sent')
end)

T.case('what a user sends a channel keeps their modes from before it took effect', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #c'
    c:recv ':srv 353 me = #c :me @alice +bob carol'
    c:recv ':srv 366 me #c :End of /NAMES list.'
    local function newest() return chat.newest(chat.buffer('test', '#c')) end
    c:recv ':alice!a@h TOPIC #c :hi'
    T.eq(newest().msg.member_modes, {o = true}, 'TOPIC')
    c:recv ':alice!a@h MODE #c -o alice'
    T.eq(newest().msg.member_modes, {o = true}, 'MODE, as before the change')
    c:recv ':bob!b@h KICK #c carol :bye'
    T.eq(newest().msg.member_modes, {v = true}, 'KICK')
    c:recv ':bob!b@h PART #c :gone'
    T.eq(newest().msg.member_modes, {v = true}, 'PART, as before leaving')
    c:recv ':alice!a@h NOTICE +#c :voiced only'
    T.eq(newest().msg.member_modes, {}, 'behind a STATUSMSG prefix')
    c:recv ':dave!d@h JOIN #c'
    T.eq(newest().msg.member_modes, nil, 'not JOIN')
end)

T.case('typing is tracked in buffers until it lapses or ends', function()
    local c, chat = boot()
    local advance = T.stop_clock()
    local function typing(target)
        local list = {}
        for _, entry in ipairs(chat.typing('test', chat.buffer('test', target))) do
            table.insert(list, entry.nick .. ' ' .. entry.state)
        end
        return list
    end

    c:recv ':me!u@h JOIN #c'
    c:recv ':alice!a@h JOIN #c'
    c:recv '@+typing=active :bob!b@h TAGMSG me'
    T.eq(chat.buffer('test', 'bob'), nil, 'typing to us opens no buffer')
    chat.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :hi'
    c:recv '@+typing=active :bob!b@h TAGMSG me'
    T.eq(typing 'bob', {'bob active'}, 'in the private buffer')

    c:recv '@+typing=active :alice!a@h TAGMSG #c'
    c:recv '@+typing=paused :Bob!b@h TAGMSG @#c'
    c:recv '@+typing=active :me!u@h TAGMSG #c'
    T.eq(typing '#c', {'alice active', 'Bob paused'}, 'sorted, statusmsg included, ours ignored')

    advance(6)
    T.eq(typing '#c', {'Bob paused'}, 'active lapses after 6 seconds')
    c:recv '@+typing=active :alice!a@h TAGMSG #c'
    c:recv '@+typing=done :bob!b@h TAGMSG #c'
    T.eq(typing '#c', {'alice active'}, 'done ends it')

    advance(1)
    c:recv '@+typing=paused :Bob!b@h TAGMSG #c'
    T.eq(typing '#c', {'Bob paused', 'alice active'}, 'the latest change first')
    advance(1)
    c:recv '@+typing=active :alice!a@h TAGMSG #c'
    c:recv '@+typing=paused :Bob!b@h TAGMSG #c'
    T.eq(typing '#c', {'Bob paused', 'alice active'}, 'refreshing is no change')
    c:recv '@+typing=done :bob!b@h TAGMSG #c'

    c:recv ':alice!a@h PRIVMSG #c :sent'
    T.eq(typing '#c', {}, 'a message ends it')

    c:recv '@+typing=active :alice!a@h TAGMSG #c'
    c:recv '@+typing=active :bob!b@h TAGMSG me'
    c:recv ':alice!a@h NICK alicia'
    T.eq(typing '#c', {'alicia active'}, 'follows a nick change')
    c:recv ':bob!b@h NICK robert'
    T.eq(typing 'robert', {'robert active'}, 'and the renamed private buffer')
    chat.open('test', 'dave')
    chat.open('test', 'dan')
    c:recv ':dave!d@h PRIVMSG me :one'
    c:recv ':dan!d@h PRIVMSG me :two'
    c:recv '@+typing=active :dave!d@h TAGMSG me'
    c:recv ':dave!d@h NICK dan'
    T.eq({typing 'dave', typing 'dan'}, {{}, {}}, 'not carried into a buffer kept apart')
    c:recv ':alicia!a@h PART #c'
    T.eq(typing '#c', {}, 'parting ends it')

    c:recv '@+typing=active :carol!c@h TAGMSG #c'
    c:recv ':op!o@h KICK #c me :out'
    T.eq(typing '#c', {}, 'leaving ourselves ends everyone\'s')
    c:recv ':robert!b@h QUIT :bye'
    T.eq(typing 'robert', {}, 'quitting ends it')

    c:recv '@+typing=active :robert!b@h TAGMSG me'
    c:finish 'reset'
    T.eq(typing 'robert', {}, 'disconnecting ends it')
end)

-- Boot as boot does, with message-tags and more ISUPPORT tokens
local function boot_tags(isupport, extra)
    local c = T.boot_registered {net = extra, caps = 'message-tags',
        isupport = 'CHANTYPES=# MONITOR=100 ' .. (isupport or 'STATUSMSG=@+')}
    c:recv ':me!u@h JOIN #c'
    c:recv ':me!u@h JOIN #d'
    c:take()
    return c, T.require 'hub.features.chat'
end

T.case('client-only tags follow message-tags and CLIENTTAGDENY', function()
    boot()
    local irc_model = T.require 'hub.net.irc'
    local function allowed(deny, caps)
        local irc = {caps_enabled = caps or {['message-tags'] = true}, isupport = {CLIENTTAGDENY = deny}}
        return irc_model.client_tag_allowed(irc, 'typing')
    end
    T.eq(allowed(nil, {}), false, 'not without message-tags')
    T.eq(allowed(nil), true, 'everything without a deny list')
    T.eq({allowed 'typing', allowed 'react,typing', allowed 'react'}, {false, false, true}, 'by name')
    T.eq({allowed '*', allowed '*,-typing', allowed '*,-react'}, {false, true, false}, 'all but exceptions')
end)

T.case('our typing goes out active, refreshed, paused and done', function()
    local c, chat = boot_tags()
    local advance = T.stop_clock()

    chat.compose('test', '#c', 'h')
    T.eq(c:take(), {'@+typing=active TAGMSG #c'}, 'active at once')
    chat.compose('test', '#c', 'hi')
    advance(3)
    chat.compose('test', '#c', 'hi')
    T.eq(c:take(), {}, 'not again within 4 seconds')
    advance(1)
    chat.compose('test', '#c', 'hi')
    T.eq(c:take(), {'@+typing=active TAGMSG #c'}, 'refreshed while the last change is recent')
    advance(6)
    chat.compose('test', '#c', 'hi')
    chat.compose('test', '#c', 'hi')
    T.eq(c:take(), {'@+typing=paused TAGMSG #c'}, 'paused once, 10 seconds after the last change')
    chat.compose('test', '#c', 'hi!')
    T.eq(c:take(), {'@+typing=active TAGMSG #c'}, 'active again on a change')

    chat.compose('test', '#D', 'x')
    T.eq(c:take(), {'@+typing=done TAGMSG #c', '@+typing=active TAGMSG #D'}, 'moving ends it')
    chat.compose('test', '#d', '')
    chat.compose('test', '#d', '')
    T.eq(c:take(), {'@+typing=done TAGMSG #D'}, 'emptying ends it, once')
    chat.compose('test', '#d', 'x')
    chat.compose(nil, nil, '')
    T.eq(c:take(), {'@+typing=active TAGMSG #d', '@+typing=done TAGMSG #d'}, 'so does stopping')

    chat.compose('test', '#d', 'hello')
    chat.say('test', '#d', 'hello')
    chat.compose(nil, nil, '')
    T.eq(c:take(), {'@+typing=active TAGMSG #d', 'PRIVMSG #d hello'}, 'our message ends it without done')

    chat.compose('test', '#c', 'x')
    c:finish 'reset'
    T.eq(chat.get('test').composing, nil, 'disconnecting forgets it')
end)

T.case('our typing goes only where it can, and only at once', function()
    local c, chat = boot_tags()
    local advance = T.stop_clock()
    c:recv ':irc.example WALLOPS :hello'
    for _, target in ipairs {'#elsewhere', 'nobody', 'irc.example'} do
        chat.compose('test', target, 'x')
        chat.compose(nil, nil, '')
    end
    T.eq(c:take(), {}, 'not to a channel we are not in, a missing buffer or a server')

    chat.open('test', 'bob')
    T.eq(c:take(), {'MONITOR + bob'}, 'a private buffer watches its nick')
    c:recv ':srv 731 me :bob'
    chat.compose('test', 'bob', 'x')
    T.eq(c:take(), {}, 'not to a nick known to be offline')
    c:recv ':srv 730 me :bob!b@h'
    chat.compose('test', 'bob', 'xy')
    T.eq(c:take(), {'@+typing=active TAGMSG bob'}, 'once it is online')

    c:recv ':srv 404 me #C :Cannot send to channel'
    chat.compose('test', 'bob', 'xyz')
    T.eq(c:take(), {}, 'an error about another buffer is no matter')
    chat.compose('test', '#c', 'x')
    c:take()
    c:recv ':srv 404 me #C :Cannot send to channel'
    advance(4)
    chat.compose('test', '#c', 'xy')
    chat.compose(nil, nil, '')
    T.eq(c:take(), {}, 'refused: no more there, nor done')
    chat.compose('test', '#c', 'x')
    T.eq(c:take(), {'@+typing=active TAGMSG #c'}, 'the next line tries again')
    c:recv 'FAIL TAGMSG INVALID_TARGET #c :no'
    advance(4)
    chat.compose('test', '#c', 'xy')
    T.eq(c:take(), {}, 'FAIL TAGMSG refuses too')
    chat.compose(nil, nil, '')

    HUB.state.nets.test.cfg.rate_limit = {burst = 1, interval = 60}
    T.require 'hub.net.send'.send('test', 'PRIVMSG', '#c', 'fill the burst')
    c:take()
    chat.compose('test', '#c', 'x')
    T.eq(c:take(), {}, 'not held back by the rate limit')
    T.eq(HUB.state.nets.test.sendq.lines, {}, 'nor queued')

    for _, deny in ipairs {'typing', '*'} do
        c, chat = boot_tags('CLIENTTAGDENY=' .. deny)
        chat.compose('test', '#c', 'x')
        T.eq(c:take(), {}, 'not when CLIENTTAGDENY=' .. deny)
    end
    c, chat = boot_tags 'CLIENTTAGDENY=*,-typing'
    chat.compose('test', '#c', 'x')
    T.eq(c:take(), {'@+typing=active TAGMSG #c'}, 'but when excepted')
end)

T.case('every buffer a queued line went to shows its delivery', function()
    local c, chat = boot {rate_limit = {burst = 1, interval = 60}}
    c:recv ':me!u@h JOIN #a'
    c:recv ':me!u@h JOIN #b'
    T.require 'hub.net.send'.send('test', 'PRIVMSG', '#a', 'fill the burst')
    chat.say('test', '#a,@#b', 'both')
    local a = chat.newest(chat.buffer('test', '#a'))
    local b = chat.newest(chat.buffer('test', '#b'))
    T.eq({a.msg[2], b.msg[2], b.msg.statusmsg}, {'both', 'both', '@'}, 'in both buffers')
    T.eq({a.msg[1], b.msg[1]}, {'#a', '@#b'}, 'each naming its own target')
    T.eq(a.msg.delivery, {state = 'queued'}, 'queued')
    T.ok(a.msg.delivery == b.msg.delivery, 'the statusmsg copy shares the delivery')
    c:finish 'reset'
    T.eq(b.msg.delivery.state, 'dropped', 'both dropped together')
end)

T.case('history goes before the message that opened the buffer', function()
    local c, chat = boot()
    c:recv '@time=2026-01-01T00:00:10.000Z :me!u@h PRIVMSG bob :newest'
    T.eq(c:take(), {'CHATHISTORY BEFORE bob timestamp=2026-01-01T00:00:10.000Z 50', 'MONITOR + bob'},
        'asked for what came before, and watching bob')
    c:recv ':srv BATCH +h1 chathistory bob'
    c:recv '@batch=h1;time=2026-01-01T00:00:01.000Z :bob!b@h PRIVMSG me :older'
    c:recv '@batch=h1;time=2026-01-01T00:00:05.000Z :me!u@h PRIVMSG bob :reply'
    c:recv ':srv BATCH -h1'
    T.eq(texts(chat.buffer('test', 'bob')), {'PRIVMSG me older', 'PRIVMSG bob reply', 'PRIVMSG bob newest'}, 'in order')

    -- overlapping history (after a reconnect) adds nothing twice
    c:recv ':srv BATCH +h2 chathistory bob'
    c:recv '@batch=h2;time=2026-01-01T00:00:05.000Z :me!u@h PRIVMSG bob :reply'
    c:recv '@batch=h2;time=2026-01-01T00:00:10.000Z :me!u@h PRIVMSG bob :newest'
    c:recv ':srv BATCH -h2'
    T.eq(#texts(chat.buffer('test', 'bob')), 3, 'no duplicates')
end)

T.case('messages are found by msgid, and one already held is not added again', function()
    local c, chat = boot()
    chat.open('test', 'bob')
    c:recv '@msgid=m1 :bob!b@h PRIVMSG me :live'
    c:recv ':srv BATCH +h1 chathistory bob'
    c:recv '@batch=h1;msgid=m0 :bob!b@h PRIVMSG me :history'
    c:recv ':srv BATCH -h1'
    local buffer = chat.buffer('test', 'bob')
    T.eq({chat.find(buffer, 'm0').msg[2], chat.find(buffer, 'm1').msg[2]}, {'history', 'live'}, 'both found')
    T.eq(chat.find(buffer, 'M1'), nil, 'msgids are not folded')

    c:recv '@msgid=m1 :bob!b@h PRIVMSG me :live'
    T.eq(texts(buffer), {'PRIVMSG me history', 'PRIVMSG me live'}, 'not repeated')
    T.eq(buffer.activity, 1, 'and not counted')
end)

-- Register with labels and echoes
local function boot_echo()
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {
        {id = 'test', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'me'}}}}}
    local c = fake.last()
    T.register(c, {caps = 'batch echo-message labeled-response message-tags', isupport = 'CHANTYPES=# STATUSMSG=@+'})
    c:recv ':me!u@h JOIN #a'
    c:recv ':me!u@h JOIN #b'
    c:take()
    return c, T.require 'hub.features.chat'
end

T.case('a private message with channel-context shows in the channel', function()
    local c, chat = boot_echo()
    local a = chat.buffer('test', '#a')
    c:recv '@+draft/channel-context=#a :alice!a@h PRIVMSG me :psst'
    local msg = chat.newest(a)
    T.eq({msg.msg[2], msg.context, msg.msg.statusmsg}, {'psst', '>', nil}, 'in #a, marked')
    T.eq(chat.buffer('test', 'alice'), nil, 'no private buffer')
    T.eq({a.mention, a.activity}, {true, 1}, 'a mention, as a private message is')

    c:recv '@+channel-context=#a :alice!a@h PRIVMSG me :undrafted'
    T.eq(chat.newest(a).context, '>', 'the name without draft/ too')
    c:recv '@+draft/channel-context=#elsewhere :alice!a@h PRIVMSG me :away'
    T.eq(texts(chat.buffer('test', chat.inbox)), {'PRIVMSG me away'}, 'a channel we are not in: privately')
    c:recv '@+draft/channel-context=#a :alice!a@h PRIVMSG #b :odd'
    local odd = chat.newest(chat.buffer('test', '#b'))
    T.eq({odd.msg[2], odd.context}, {'odd', nil}, 'to a channel: in that channel')

    -- ours, from /wmsg, whatever is shown
    T.command('wmsg #a bob hello', 'test', 'alice')
    T.eq(c:take(), {'@+channel-context=#a;label=sc1 PRIVMSG bob hello'}, 'tagged')
    local mine = chat.newest(a)
    T.eq({mine.msg[1], mine.msg[2], mine.context, mine.receipt}, {'bob', 'hello', '<', 'awaiting'}, 'in #a, marked')
    T.eq(chat.buffer('test', 'bob'), nil, 'no private buffer')
    c:recv '@label=sc1;msgid=m1;+channel-context=#a :me!u@h PRIVMSG bob :hello'
    T.eq({mine.receipt, mine.msg.tags.msgid}, {'received', 'm1'}, 'its echo confirms it')
    T.ok(chat.find(a, 'm1') == mine, 'found by its msgid')

    -- ours from another client, relayed
    c:recv '@msgid=m2;+draft/channel-context=#a :me!u@h PRIVMSG bob :relayed'
    T.eq({chat.newest(a).msg[2], chat.newest(a).context}, {'relayed', '<'}, 'in #a, marked')

    T.command('wmsg bob alice hi', 'test', '#a')
    T.command('wmsg #a #b hi', 'test', '#a')
    T.command('wmsg #c bob hi', 'test', '#a')
    T.eq(c:take(), {}, 'only in a channel we are in, only to a nick')
    local errors = T.log_lines 'error'
    T.ok(errors[#errors - 2]:find 'not a channel', 'not in a nick')
    T.ok(errors[#errors - 1]:find 'not a nick', 'not to a channel')
    T.ok(errors[#errors]:find 'not in #c', 'not in a channel we left')
end)

T.case("a channel's history marks the private messages shown in it", function()
    local c, chat = boot(nil, nil)
    c:recv ':srv CAP * NEW :batch message-tags server-time'
    c:recv ':srv CAP me ACK :batch message-tags server-time'
    c:recv ':me!u@h JOIN #a'
    c:take()
    c:recv ':srv BATCH +h chathistory #a'
    c:recv '@batch=h;msgid=1;+channel-context=#a :alice!a@h PRIVMSG me :psst'
    c:recv '@batch=h;msgid=2;+channel-context=#a :me!u@h PRIVMSG alice :hi'
    c:recv '@batch=h;msgid=3;+channel-context=#b :alice!a@h PRIVMSG me :other'
    c:recv '@batch=h;msgid=4 :alice!a@h PRIVMSG #a :plain'
    c:recv ':srv BATCH -h'
    local marks = {}
    for line in T.require 'hub.lib.OrderedMap'.reveach(chat.buffer('test', '#a').lines) do
        local msg = line.msg
        if msg.command == 'PRIVMSG' then table.insert(marks, msg[2] .. ' ' .. tostring(line.context)) end
    end
    T.eq(marks, {'psst >', 'hi <', 'other nil', 'plain nil'}, 'marked as live')
end)

T.case("Tab on /wmsg offers the channel's members after it", function()
    local c = boot()
    c:recv ':me!u@h JOIN #c'
    c:recv ':srv 353 me = #c :me @Bob alice'
    c:recv ':srv 366 me #c :End of /NAMES list.'
    T.eq(T.complete_args('wmsg ', '#'), nil, 'the channel: the default')
    T.eq(T.complete_args('wmsg #c ', ''), {'alice', 'Bob', 'me'}, 'then its members')
    T.eq(T.complete_args('wmsg #c ', 'b'), {'Bob'}, 'that match')
    T.eq(T.complete_args('wmsg #elsewhere ', ''), {}, 'none for a channel we are not in')
    T.eq(T.complete_args('wmsg #c bob ', ''), nil, 'the text: the default')
end)

T.case('/wmsg needs client tags, and the channel-context tag', function()
    local c = boot()
    c:recv ':me!u@h JOIN #c'
    c:take()
    T.command('wmsg #c bob hi', 'test', '#c')
    T.eq(c:take(), {}, 'nothing sent')
    local errors = T.log_lines 'error'
    T.ok(errors[#errors]:find('has not enabled message-tags', 1, true), 'and says why')

    -- as Solanum announces it
    c = boot_tags 'CLIENTTAGDENY=*,-draft/react,-draft/reply,-channel-context'
    T.command('wmsg #c bob hi', 'test', '#c')
    T.eq(c:take(), {'@+channel-context=#c PRIVMSG bob hi'}, 'sent where excepted')
    c = boot_tags 'CLIENTTAGDENY=*'
    T.command('wmsg #c bob hi', 'test', '#c')
    T.eq(c:take(), {}, 'not where denied')
    errors = T.log_lines 'error'
    T.ok(errors[#errors]:find('refuses the channel-context tag (CLIENTTAGDENY=*)', 1, true), 'and says why')
end)

T.case('an echo confirms our message and gives it its msgid', function()
    local c, chat = boot_echo()
    local a = chat.buffer('test', '#a')
    chat.say('test', '#a', 'hello')
    T.eq(c:take(), {'@label=sc1 PRIVMSG #a hello'}, 'labeled')
    local mine = chat.newest(a)
    T.eq(mine.receipt, 'awaiting', 'awaiting')

    c:recv '@label=sc1;msgid=m1;time=2026-01-01T00:00:00.000Z :me!u@h PRIVMSG #a :hello'
    T.eq(texts(a), {'JOIN #a', 'PRIVMSG #a hello'}, 'the echo is not shown again')
    T.eq({mine.receipt, mine.msg.tags.msgid, mine.msg.tags.time}, {'received', 'm1', '2026-01-01T00:00:00.000Z'}, 'received')
    T.ok(chat.find(a, 'm1') == mine, 'found by its msgid')
    T.eq(chat.get('test').pending, {}, 'settled')

    -- history with the same message adds nothing
    c:recv ':srv BATCH +h chathistory #a'
    c:recv '@batch=h;msgid=m1;time=2026-01-01T00:00:00.000Z :me!u@h PRIVMSG #a :hello'
    c:recv ':srv BATCH -h'
    T.eq(#texts(a), 2, 'no duplicate from history')
end)

T.case('the buffer shows the echo as the server edited it; the console what was sent', function()
    local c, chat = boot_echo()
    local sent = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'irc.sent', 'test', function(ev)
        table.insert(sent, ev.msg)
    end)
    chat.say('test', '#a', '\x0304red\x03 text')
    c:recv '@label=sc1;msgid=m1;account=me :me!u@h PRIVMSG #a :red text'
    local mine = chat.newest(chat.buffer('test', '#a'))
    T.eq({mine.msg[2], mine.msg.tags.account, mine.msg.source}, {'red text', 'me', '>>>'}, 'the echo, still drawn as ours')
    T.eq(sent[1][2], '\x0304red\x03 text', 'the sent line is unchanged')
    T.ok(sent[1] ~= mine.msg, 'a copy')
end)

T.case('ACK confirms, an error refuses, and a lost connection leaves it unknown', function()
    local c, chat = boot_echo()
    local a = chat.buffer('test', '#a')
    chat.say('test', '#a', 'one')
    c:recv '@label=sc1 :srv ACK'
    T.eq(chat.newest(a).receipt, 'received', 'ACK')

    T.require 'hub.net.send'.send('test', 'NOTICE', '#a', 'two')
    c:recv '@label=sc2 :srv 404 me #a :Cannot send to nick/channel'
    local refused = chat.newest(a)
    T.eq({refused.receipt, refused.rejection}, {'rejected', 'Cannot send to nick/channel'}, 'refused')

    chat.say('test', 'nobody', 'unseen')
    c:recv '@label=sc3;msgid=m3 :me!u@h PRIVMSG nobody :unseen'
    T.eq(chat.buffer('test', 'nobody'), nil, 'an echo opens no buffer')

    chat.say('test', '#a', 'three')
    c:finish 'reset'
    T.eq(chat.newest(a).receipt, 'unknown', 'never answered')
    T.eq(chat.get('test').pending, {}, 'forgotten with the connection')
end)

T.case('an away reply in a labeled reply only informs', function()
    local c, chat = boot_echo()
    chat.open('test', 'bob')
    chat.say('test', 'bob', 'hi')
    c:recv '@label=sc1 :srv BATCH +r labeled-response'
    c:recv '@batch=r :srv 301 me bob :gone fishing'
    c:recv '@batch=r;msgid=m1 :me!u@h PRIVMSG bob :hi'
    c:recv ':srv BATCH -r'
    local mine = chat.newest(chat.buffer('test', 'bob'))
    T.eq({mine.receipt, mine.msg.tags.msgid}, {'received', 'm1'}, 'received, with its msgid')
end)

T.case("an INVITE's labeled replies naming only the nick show in the channel", function()
    local c, chat = boot_echo()
    T.command('invite bob', nil, '#a')
    T.eq(c:take(), {'@label=sc1 INVITE bob #a'}, 'labeled')
    c:recv '@label=sc1 :srv BATCH +r labeled-response'
    c:recv '@batch=r :srv 341 me bob #a'
    c:recv '@batch=r :srv 301 me bob :gone fishing'
    c:recv ':srv BATCH -r'
    -- invite-notify tells us, as an op, of our own invite too
    c:recv ':me!u@h INVITE bob #a'

    T.command('invite ghost', nil, '#a')
    c:take()
    c:recv '@label=sc2 :srv 401 me ghost :No such nick/channel'
    T.command('invite carol', nil, '#a')
    c:take()
    c:recv '@label=sc3 :srv 716 me carol :is in +g mode and must manually allow you to message them.'

    c:recv ':srv 401 me dave :No such nick/channel'
    T.eq(texts(chat.buffer('test', '#a')), {
        'JOIN #a',
        '341 me bob #a',
        '301 me bob gone fishing',
        '401 me ghost No such nick/channel',
        '716 me carol is in +g mode and must manually allow you to message them.',
    }, 'placed by label, once each; an unlabeled one is not')
    T.eq(texts(chat.buffer('test', '#b')), {'JOIN #b'}, 'not in another channel')
end)

T.case("an INVITE's labeled reply is dropped once chat is off for the network", function()
    local c, chat = boot_echo()
    T.command('invite ghost', nil, '#a')
    c:take()
    T.ok(T.reload {config = {networks = {{id = 'test', socket = {type = 'tcp', host = 'h', port = 1},
        identity = {nick = 'me'}, features = {chat = false}}}}}, 'chat turned off')
    c:recv '@label=sc1 :srv 401 me ghost :No such nick/channel'
    T.eq(texts(chat.buffer('test', '#a')), {'JOIN #a'}, 'not placed in the buffer chat kept')
end)

T.case("another's invite shows in the channel, and one to us does not", function()
    local c, chat = boot_echo()
    c:recv ':alice!a@h INVITE carol #a'
    c:recv ':alice!a@h INVITE me #b'
    c:recv ':alice!a@h INVITE carol #nowhere'
    T.eq(texts(chat.buffer('test', '#a')), {'JOIN #a', 'INVITE carol #a'}, 'invite-notify')
    T.eq(texts(chat.buffer('test', '#b')), {'JOIN #b'}, 'ours is not placed')
    T.ok(not chat.buffer('test', '#nowhere'), 'no buffer opened')
end)

T.case('each target of a line gets its own echo', function()
    local c, chat = boot_echo()
    chat.say('test', '#a,@#b', 'both')
    c:recv '@label=sc1 :srv BATCH +r labeled-response'
    c:recv '@batch=r;msgid=ma :me!u@h PRIVMSG #a :both'
    c:recv '@batch=r;msgid=mb :me!u@h PRIVMSG @#b :both'
    local a, b = chat.newest(chat.buffer('test', '#a')), chat.newest(chat.buffer('test', '#b'))
    T.eq({a.receipt, b.receipt}, {'received', 'received'}, 'both received')
    c:recv ':srv BATCH -r'
    T.eq({a.msg.tags.msgid, b.msg.tags.msgid, b.msg.statusmsg}, {'ma', 'mb', '@'}, 'each its own msgid')
    T.eq(#texts(chat.buffer('test', '#b')), 2, 'no echo shown')
    T.eq(chat.get('test').pending, {}, 'settled by the end of the batch')
end)

T.case('an error naming one target refuses only that one; the rest stay unknown', function()
    local c, chat = boot_echo()
    chat.say('test', '#a,#b', 'both')
    c:recv '@label=sc1 :srv BATCH +r labeled-response'
    c:recv '@batch=r :srv 404 me #b :Cannot send to nick/channel'
    c:recv ':srv BATCH -r'
    local a, b = chat.newest(chat.buffer('test', '#a')), chat.newest(chat.buffer('test', '#b'))
    T.eq({a.receipt, b.receipt, b.rejection}, {'unknown', 'rejected', 'Cannot send to nick/channel'}, 'only #b refused')
    T.eq(chat.get('test').pending, {}, 'settled')
end)

T.case('an error naming no target refuses them all', function()
    local c, chat = boot_echo()
    chat.say('test', '#a,#b', 'both')
    c:recv '@label=sc1 :srv 417 me :Input line was too long'
    local a, b = chat.newest(chat.buffer('test', '#a')), chat.newest(chat.buffer('test', '#b'))
    T.eq({a.receipt, b.receipt}, {'rejected', 'rejected'}, 'both refused')
    T.eq(a.rejection, 'Input line was too long', 'with its text')
    T.eq(chat.get('test').pending, {}, 'settled')
end)

T.case('a nick change onto an existing buffer renames nothing', function()
    local c, chat = boot()
    chat.open('test', 'alice')
    chat.open('test', 'alice_')
    c:recv ':alice!a@h PRIVMSG me :from alice'
    c:recv ':alice_!a@h PRIVMSG me :from alice_'
    c:recv ':alice_!a@h NICK alice'
    T.eq(texts(chat.buffer('test', 'alice')), {'PRIVMSG me from alice'}, 'alice kept')
    T.eq(texts(chat.buffer('test', 'alice_')), {'PRIVMSG me from alice_', 'NICK alice'}, 'alice_ kept, with the change')
end)

T.case('wallops and broadcasts go to the sender\'s buffer', function()
    local c, chat = boot()
    c:recv ':oper!o@h WALLOPS :maintenance soon'
    c:recv ':oper!o@h OPERWALL :opers only'
    T.eq(#texts(chat.buffer('test', 'oper')), 2, 'both from oper')
    c:recv ':irc.example WALLOPS :from a server'
    c:recv ':NickServ!s@services.example NOTICE $$*.example :services restart'
    c:recv ':alice!a@h PRIVMSG $$*.example :hello all'
    T.eq(#texts(chat.buffer('test', 'irc.example')), 1, 'a server its own')
    T.eq(#texts(chat.buffer('test', 'NickServ')), 1, 'a global notice from NickServ')
    local alice = chat.buffer('test', 'alice')
    T.eq({#texts(alice), alice.mention, alice.activity}, {1, false, 1}, 'unseen, not a mention')
    local sent = c:take()
    T.ok(not table.concat(sent, '\n'):find 'irc.example', 'a server is not monitored: ' .. table.concat(sent, ' '))
end)

T.case('our own messages are never mentions or unseen', function()
    local c, chat = boot({}, {mention = {patterns = {'me'}}})
    c:recv ':me!u@h JOIN #c'
    c:recv ':me!u@h PRIVMSG #c :me too, from another client'
    c:recv ':me!u@h PRIVMSG bob :and to bob'
    local channel = chat.buffer('test', '#c')
    T.eq({channel.mention, channel.activity}, {false, 0}, 'the channel')
    local bob = chat.buffer('test', 'bob')
    T.eq({bob.mention, bob.activity}, {false, 0}, 'the private buffer')
    local sent = c:take()
    T.eq(sent[#sent], 'MONITOR + bob', 'still watched')
end)

T.case('a flood of new senders goes to the inbox, asking for nothing, and CTCP requests are not mentions', function()
    local c, chat = boot()
    for i = 1, 30 do c:recv(':spam' .. i .. '!s@h PRIVMSG me :hi') end
    T.eq(c:take(), {}, 'no history or MONITOR')
    local inbox = chat.buffer('test', chat.inbox)
    T.eq({#texts(inbox), inbox.activity, inbox.mention}, {30, 30, true}, 'all in the inbox, mentions')
    T.eq(chat.buffer('test', 'spam1'), nil, 'no buffer for a sender')
    chat.look(inbox)
    c:recv ':bob!b@h PRIVMSG me :\x01VERSION\x01'
    T.eq(inbox.mention, false, 'VERSION is not a mention')
    c:recv ':carol!c@h PRIVMSG me :\x01ACTION waves\x01'
    T.eq(inbox.mention, true, 'an action is')
end)

T.case("opening a sender's buffer takes their messages from the inbox, unseen as they were", function()
    local c, chat = boot()
    c:recv '@msgid=1 :bob!b@h PRIVMSG me :one'
    c:recv '@msgid=2 :alice!a@h PRIVMSG me :hi'
    c:recv '@msgid=3 :bob!b@h PRIVMSG me :two'
    local inbox = chat.buffer('test', chat.inbox)
    chat.look(inbox)
    c:recv '@msgid=4 :Bob!b@h NOTICE me :three'
    c:recv ':bob!b@h NICK robert'
    T.eq(c:take(), {}, 'nothing asked while they are in the inbox')
    chat.talk('test', 'Robert')
    T.eq(c:take(), {'CHATHISTORY LATEST Robert * 50', 'MONITOR + Robert'}, 'history and MONITOR once opened')
    local robert = chat.buffer('test', 'robert')
    T.eq(texts(robert), {'PRIVMSG me one', 'PRIVMSG me two', 'NOTICE me three'}, 'in order, across the nick change')
    T.eq(chat.find(robert, '1').msg[2], 'one', 'found by msgid')
    T.eq(texts(inbox), {'PRIVMSG me hi'}, 'the others stay')
    T.eq({robert.activity, robert.mention, robert.first_unseen.msg[2]}, {1, true, 'three'}, 'what was unseen still is')
    T.eq({inbox.activity, inbox.mention, inbox.first_unseen}, {0, false, nil}, 'and no longer in the inbox')

    c:recv ':alice!a@h PRIVMSG me :again'
    T.command 'msg alice hello'
    T.eq(texts(chat.buffer('test', 'alice')), {'PRIVMSG me hi', 'PRIVMSG me again', 'PRIVMSG alice hello'},
        '/msg takes them too')
    T.eq(texts(inbox), {}, 'leaving the inbox empty')
    c:recv ':alice!a@h PRIVMSG me :reply'
    T.eq(#texts(chat.buffer('test', 'alice')), 4, 'later ones go to the buffer')
end)

T.case('the inbox keeps its name, asked for in any case', function()
    local c, chat = boot()
    c:recv ':bob!b@h PRIVMSG me :hi'
    chat.talk('test', '*INBOX*')
    local inbox = chat.buffer('test', chat.inbox)
    T.eq(inbox.name, chat.inbox, 'not renamed')
    T.ok(chat.is_inbox '*Inbox*', 'known in any case')
    c:take()
    T.require 'hub.features.chat.history'.after_registration('test')
    T.require 'hub.features.chat.opening'.watch_all('test')
    T.eq(c:take(), {}, 'no history or MONITOR for it after registration')
end)

T.case('what stays unseen in the inbox is counted from what it still holds', function()
    local c, chat = boot()
    local store = T.require 'hub.features.chat.store'
    local size = store.buffer_size
    store.buffer_size = 3
    T.cleanup(function() store.buffer_size = size end)
    c:recv ':carol!c@h PRIVMSG me :pushed out'
    c:recv ':alice!a@h PRIVMSG me :one'
    c:recv ':dave!d@h PRIVMSG me :\x01VERSION\x01'
    c:recv ':alice!a@h PRIVMSG me :two'
    local inbox = chat.buffer('test', chat.inbox)
    T.eq({#texts(inbox), inbox.activity, inbox.mention}, {3, 4, true}, 'carol pushed out, still counted')
    chat.talk('test', 'alice')
    T.eq(texts(inbox), {'PRIVMSG me \x01VERSION\x01'}, 'dave stays')
    T.eq({inbox.activity, inbox.mention, inbox.first_unseen and inbox.first_unseen.msg.nick}, {1, false, 'dave'},
        'only what it holds counts: no mention left')
    local alice = chat.buffer('test', 'alice')
    T.eq({alice.activity, alice.mention}, {2, true}, "alice's went with them")
end)

T.case("the inbox goes by its senders' hide rules and buffer entries", function()
    local c, chat = boot {hide = {{buffer = 'spambot', action = 'discard'}, {buffer = 'quiet', action = 'hide'}},
        buffers = {{name = 'NickServ'}}}
    c:recv ':spambot!s@h PRIVMSG me :buy now'
    T.eq(chat.buffer('test', chat.inbox), nil, 'discarded by the rule naming its sender')
    c:recv ':quiet!q@h PRIVMSG me :shh'
    local inbox = chat.buffer('test', chat.inbox)
    T.eq(chat.hidden(chat.newest(inbox) --[[@as hub.ChatLine]]), true, 'hidden by the rule naming its sender')
    T.eq(inbox.activity, 0, 'and not counted')
    c:recv ':NickServ!s@services. NOTICE me :You are now identified'
    T.eq(texts(chat.buffer('test', 'NickServ')), {'NOTICE me You are now identified'}, 'an entry opens its buffer')
    T.eq(c:take(), {'CHATHISTORY LATEST NickServ * 50', 'MONITOR + NickServ'}, 'watched as any buffer')
end)

T.case('our own JOINs ask for history unpaced, as a bouncer joins all its channels at once', function()
    local c = boot()
    local channels = T.require 'hub.features.chat.opening'.history_burst + 5
    for i = 1, channels do c:recv(':me!u@h JOIN #c' .. i) end
    local requests = 0
    for _, line in ipairs(c:take()) do
        if line:match '^CHATHISTORY' then requests = requests + 1 end
    end
    T.eq(requests, channels, 'history for every channel')
    -- relayed by a bouncer from another client
    for i = 1, 30 do c:recv(':me!u@h PRIVMSG nick' .. i .. ' :hi') end
    requests = 0
    for _, line in ipairs(c:take()) do
        if line:match '^CHATHISTORY' then requests = requests + 1 end
    end
    T.eq(requests, T.require 'hub.features.chat.opening'.history_burst, 'our lines to new nicks are still paced')
end)

T.case('/msg opens the target\'s buffer', function()
    local c, chat = boot()
    T.command('msg carol hello')
    T.ok(chat.buffer('test', 'carol'), 'opened')
    T.eq(texts(chat.buffer('test', 'carol')), {'PRIVMSG carol hello'}, 'with the line')
    c:take()
end)

T.case('/talk with text opens the buffer and sends it there', function()
    local c, chat = boot()
    c:recv ':NickServ!s@services. NOTICE me :Welcome'
    T.command 'talk NickServ HELP'
    T.eq(c:take(), {'CHATHISTORY LATEST NickServ * 50', 'MONITOR + NickServ', 'PRIVMSG NickServ HELP'},
        'opened, watched, then the line')
    T.eq(texts(chat.buffer('test', 'NickServ')), {'NOTICE me Welcome', 'PRIVMSG NickServ HELP'},
        'taking what the inbox had, then the line')
    T.command 'talk #new  hello  there '
    T.eq(c:take(), {'CHATHISTORY LATEST #new * 50', 'JOIN #new', 'PRIVMSG #new :hello  there '},
        'a channel is joined first; the text as typed')
    T.command 'talk carol'
    T.eq(texts(chat.buffer('test', 'carol')), {}, 'without text, nothing sent')
    c:take()

    T.command 'talk *inbox* hi'
    T.command 'talk irc.example hi'
    T.eq(c:take(), {}, 'nothing to the inbox or a server')
    local errors = T.log_lines 'error'
    T.ok(errors[#errors - 1]:find('the inbox takes no messages', 1, true), errors[#errors - 1])
    T.ok(errors[#errors]:find('irc.example is a server', 1, true), errors[#errors])
end)

T.case('/msg to a nick at its server uses the nick\'s buffer', function()
    local c, chat = boot()
    T.command('msg NickServ@services. HELP')
    T.eq(c:take(), {'CHATHISTORY LATEST NickServ * 50', 'MONITOR + NickServ', 'PRIVMSG NickServ@services. HELP'},
        'the nick watched, the line sent as typed')
    T.eq(chat.buffer('test', 'NickServ@services.'), nil, 'no buffer for the server form')
    c:recv ':NickServ!NickServ@services. NOTICE me :help text'
    T.eq(texts(chat.buffer('test', 'NickServ')),
        {'PRIVMSG NickServ@services. HELP', 'NOTICE me help text'}, 'request and reply together')
end)

T.case('/ctcp opens the target\'s buffer', function()
    local c, chat = boot()
    T.command('ctcp carol VERSION')
    T.eq(texts(chat.buffer('test', 'carol')), {'PRIVMSG carol \x01VERSION\x01'}, 'with the request')
    c:take()
end)

T.case('a private buffer\'s MONITOR follows its nick, and spares a nick watched for another reason', function()
    local c = boot()
    T.command 'talk Carol'
    T.eq(c:take(), {'CHATHISTORY LATEST Carol * 50', 'MONITOR + Carol'}, 'watched')
    c:recv ':srv 730 me :Carol!c@h'
    c:recv ':Carol!c@h NICK Caroline'
    T.eq(c:take(), {'MONITOR - Carol', 'MONITOR + Caroline'}, 'renamed')

    local monitor = T.require 'hub.net.monitor'
    monitor.want('test', 'other', 'wanted')
    T.command 'talk wanted'
    T.eq(c:take(), {'MONITOR + wanted', 'CHATHISTORY LATEST wanted * 50'}, 'asked for once')
    c:recv ':srv 731 me :wanted'
    T.command 'close wanted'
    T.eq(c:take(), {}, 'the other reason keeps its MONITOR')
    monitor.release('test', 'other', 'wanted')
    T.eq(c:take(), {'MONITOR - wanted'}, 'until it goes too')
end)

T.case('a private buffer closed before its MONITOR reply unwatches on the reply', function()
    local c = boot()
    local irc_model = T.require 'hub.net.irc'
    local irc = HUB.state.nets.test.irc ---@type hub.Irc
    T.command 'talk bob'
    T.eq(c:take(), {'CHATHISTORY LATEST bob * 50', 'MONITOR + bob'}, 'watched')
    T.command 'close bob'
    T.eq(c:take(), {}, 'nothing to take back before the reply')
    c:recv ':srv 731 me :bob'
    T.eq(c:take(), {'MONITOR - bob'}, 'the reply unwatches it')
    T.eq(irc_model.get_monitor(irc, 'bob'), nil, 'and the model forgets it')

    -- reopened before the reply, it stays watched, asked for once
    T.command 'talk carol'
    T.command 'close carol'
    T.command 'talk carol'
    T.eq(c:take(), {'CHATHISTORY LATEST carol * 50', 'MONITOR + carol', 'CHATHISTORY LATEST carol * 50'},
        'asked once')
    c:recv ':srv 730 me :carol!c@h'
    T.eq(c:take(), {}, 'kept')
    T.ok(irc_model.get_monitor(irc, 'carol'), 'monitored')

    -- a nick chat didn't ask for is not chat's to unwatch
    c:recv ':srv 731 me :dave'
    T.eq(c:take(), {}, 'left alone')
end)

T.case('a nick refused for a full MONITOR list is asked for again when room is made', function()
    local c = boot()
    local irc_model = T.require 'hub.net.irc'
    local irc = HUB.state.nets.test.irc ---@type hub.Irc
    T.command 'talk alice'
    T.command 'talk bob'
    T.command 'talk carol'
    c:take()
    c:recv ':srv 730 me :alice!a@h'
    c:recv ':srv 734 me 1 bob :Monitor list is full.'
    c:recv ':srv 734 me 1 carol :Monitor list is full.'
    T.eq(irc_model.get_monitor(irc, 'bob'), nil, 'bob not listed')
    T.command 'close carol'
    T.eq(c:take(), {}, 'carol, refused, needs no MONITOR -')

    T.command 'close alice'
    T.eq(c:take(), {'MONITOR - alice', 'MONITOR + bob'}, 'bob asked for in alice\'s place')
    c:recv ':srv 731 me :bob'
    T.ok(irc_model.get_monitor(irc, 'bob'), 'bob listed')
end)

T.case('history absorbs our unconfirmed lines instead of repeating them', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #c'
    c:recv '@time=2026-01-01T00:00:01.000Z;msgid=a1 :alice!a@h PRIVMSG #c :before'
    chat.say('test', '#c', 'hi')
    chat.say('test', '#c', 'hi')
    c:take()
    local history = T.require 'hub.features.chat.history'
    history.after_registration('test')
    T.eq(c:take(), {'CHATHISTORY LATEST #c timestamp=2026-01-01T00:00:01.000Z 50'},
        'LATEST from the newest server time, not from our lines')

    c:recv ':srv BATCH +h1 chathistory #c'
    c:recv '@batch=h1;time=2026-01-01T00:00:02.000Z;msgid=m1 :me!u@h PRIVMSG #c :hi'
    c:recv '@batch=h1;time=2026-01-01T00:00:03.000Z;msgid=m2 :me!u@h PRIVMSG #c :hi'
    c:recv '@batch=h1;time=2026-01-01T00:00:04.000Z;msgid=m3 :me!u@h PRIVMSG #c :hi'
    c:recv ':srv BATCH -h1'
    local lines = {}
    for line in T.require 'hub.lib.OrderedMap'.reveach(chat.buffer('test', '#c').lines) do
        local msg = line.msg
        if msg.command == 'PRIVMSG' then table.insert(lines, (msg.tags.msgid or '-') .. ' ' .. msg[2]) end
    end
    T.eq(lines, {'m3 hi', 'a1 before', 'm1 hi', 'm2 hi'}, 'each of ours once, the third from history')
end)

T.case('chat history fills its buffer', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #c'
    c:take()
    c:recv ':srv BATCH +h1 chathistory #c'
    c:recv '@batch=h1;time=2026-01-01T00:00:00.000Z :alice!a@h PRIVMSG #c :old one'
    c:recv '@batch=h1;time=2026-01-01T00:00:01.000Z :alice!a@h PRIVMSG +#c :old two'
    c:recv ':srv BATCH -h1'
    local list = texts(chat.buffer('test', '#c'))
    T.eq({list[1], list[3]}, {'PRIVMSG #c old one', 'JOIN #c'}, 'history before the newer JOIN')
    T.eq(chat.buffer('test', '#c').activity, 0, 'history is not activity')
end)

T.case('history after a reconnect goes between old and new messages', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #c'
    c:recv '@time=2026-01-01T00:00:09.000Z :alice!a@h PRIVMSG #c :before'
    -- as if registered again: what arrives from now on is the new connection
    HUB.state.nets.test.registered_at = T.require 'hub.runtime.clock'.now()
    c:recv ':alice!a@h PRIVMSG #c :after'
    -- server times that would sort first are not compared
    c:recv ':srv BATCH +h1 chathistory #c'
    c:recv '@batch=h1;time=2000-01-01T00:00:00.000Z :alice!a@h PRIVMSG #c :missed'
    c:recv '@batch=h1;time=2026-01-01T00:00:09.000Z :alice!a@h PRIVMSG #c :before'
    c:recv ':srv BATCH -h1'
    T.eq(texts(chat.buffer('test', '#c')),
        {'JOIN #c', 'PRIVMSG #c before', 'PRIVMSG #c missed', 'PRIVMSG #c after'}, 'in place')
    for line in T.require 'hub.lib.OrderedMap'.reveach(chat.buffer('test', '#c').lines) do
        local msg = line.msg
        T.eq(line.timestamp == nil, msg[2] == 'missed', 'only history is drawn as old: ' .. tostring(msg[2]))
        T.eq(msg.replayed, msg[2] == 'missed' or nil, 'and marked as history: ' .. tostring(msg[2]))
    end
end)

T.case('history and MONITOR after registration', function()
    local fake = FakeTransport.new()
    T.boot {transport = fake, config = {networks = {
        {id = 'test', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'me'}}}}}
    local chat = T.require 'hub.features.chat'
    chat.open('test', '#c')
    chat.open('test', 'Bob')
    chat.open('test', '#t')
    T.require 'hub.features.chat.buffers'.insert('test', chat.buffer('test', '#t'),
        ---@diagnostic disable-next-line: missing-fields
        {msg = {command = 'PRIVMSG', tags = {time = '2026-01-01T00:00:09.000Z'}, '#t', 'last seen'}})
    local c = fake.last()
    local sent = T.register(c, {caps = 'draft/chathistory', isupport = 'MONITOR=100'})
    local tablex = T.require 'pl.tablex'
    T.ok(tablex.find(sent, 'CHATHISTORY LATEST #c * 1000'), 'channel history')
    T.ok(tablex.find(sent, 'CHATHISTORY LATEST Bob * 1000'), 'private history')
    T.ok(tablex.find(sent, 'CHATHISTORY LATEST #t timestamp=2026-01-01T00:00:09.000Z 1000'), 'since the newest message')
    T.ok(tablex.find(sent, 'MONITOR + Bob'), 'monitor')
end)

T.case('CTCP replies to anyone are paced, and to staff are not', function()
    local c, chat = boot()
    local clock = T.require 'hub.runtime.clock'
    local advance = T.stop_clock()
    local function notices()
        local list = {}
        for _, line in ipairs(c:take()) do
            if line:match '^NOTICE' then table.insert(list, line) end
        end
        return list
    end

    c:recv ':nobody!n@h PRIVMSG #chan :\x01VERSION\x01'
    T.eq(notices(), {}, 'a request to a channel is ignored')

    for i = 1, chat.ctcp_burst + 2 do
        c:recv(':spam' .. i .. '!s@h PRIVMSG me :\x01PING ' .. i .. '\x01')
    end
    T.eq(#notices(), chat.ctcp_burst, 'a flood gets a burst of replies')

    chat.open('test', 'staff')
    c:recv '@solanum.chat/oper :staff!s@h PRIVMSG me :\x01PING 123\x01'
    T.eq(notices(), {'NOTICE staff :\x01PING 123\x01'}, 'staff still answered')
    T.eq(texts(chat.buffer('test', 'staff')),
        {'PRIVMSG me \x01PING 123\x01', 'NOTICE staff \x01PING 123\x01'},
        'the request and its reply in the sender\'s buffer')

    advance(chat.ctcp_interval * chat.ctcp_burst)
    c:recv ':bob!b@h PRIVMSG me :\x01PING 1\x01'
    T.eq(notices(), {'NOTICE bob :\x01PING 1\x01'}, 'the budget refills')

    -- a reply that would have to wait is not sent, and costs nothing
    advance(chat.ctcp_interval * chat.ctcp_burst)
    HUB.state.nets.test.cfg.rate_limit = {burst = 1, interval = 10}
    T.command 'msg carol hello'
    T.command 'msg carol hello again'
    c:take()
    c:recv ':bob!b@h PRIVMSG me :\x01PING 2\x01'
    T.eq(notices(), {}, 'no reply while lines are held back')
    T.eq(chat.get('test').ctcp_bucket, clock.now() - chat.ctcp_interval * chat.ctcp_burst + chat.ctcp_interval,
        'the budget is untouched')
end)

T.case('CTCP answers CLIENTINFO, SOURCE and TIME, and ignores the unknown', function()
    local c = boot()
    local function ask(body)
        c:recv('@solanum.chat/oper :staff!s@h PRIVMSG me :\x01' .. body .. '\x01')
        local list = {}
        for _, line in ipairs(c:take()) do
            if line:match '^NOTICE' then table.insert(list, line) end
        end
        return list
    end
    T.eq(ask 'CLIENTINFO', {'NOTICE staff :\x01CLIENTINFO CLIENTINFO PING SOURCE TIME VERSION\x01'},
        'CLIENTINFO lists what is answered')
    T.eq(ask 'SOURCE', {'NOTICE staff :\x01SOURCE https://github.com/glguy/snowcone\x01'}, 'SOURCE')
    local time = ask 'TIME'
    T.eq(#time, 1, 'one TIME reply')
    T.ok(time[1]:match '^NOTICE staff :\x01TIME .+\x01$', 'TIME carries the date')
    T.eq(ask 'FINGER', {}, 'an unknown request gets no reply')
end)

T.case('talk and close', function()
    local c, chat = boot()
    T.command 'talk #new'
    local sent = c:take()
    T.eq(sent, {'CHATHISTORY LATEST #new * 50', 'JOIN #new'}, 'history before join')
    T.command 'talk Carol'
    T.eq(c:take(), {'CHATHISTORY LATEST Carol * 50', 'MONITOR + Carol'}, 'monitor a nick')

    c:recv ':srv 730 me :Carol!c@h'
    chat.close('test', 'carol')
    T.eq(c:take(), {'MONITOR - carol'}, 'unmonitored')
    T.eq(chat.buffer('test', 'Carol'), nil, 'closed')
end)

T.case('closing a channel parts it, and its buffer stays closed', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #chan'
    c:take()
    T.command 'close #Chan'
    T.eq(c:take(), {'PART #Chan'}, 'parted')
    T.eq(chat.buffer('test', '#chan'), nil, 'closed at once')
    c:recv ':bob!b@h PRIVMSG #chan :before the part'
    T.ok(chat.buffer('test', '#chan'), 'reopened by a message in between')
    c:recv ':me!u@h PART #chan'
    T.eq(chat.buffer('test', '#chan'), nil, 'closed again by our PART')

    -- a part that wasn't /close keeps the buffer
    c:recv ':me!u@h JOIN #kept'
    c:recv ':me!u@h PART #kept'
    T.eq(texts(chat.buffer('test', '#kept')), {'JOIN #kept', 'PART #kept'}, 'kept, with the part')

    -- a close whose PART never came back is forgotten when we join again
    c:recv ':me!u@h JOIN #again'
    chat.close('test', '#again')
    c:recv ':me!u@h JOIN #again'
    c:recv ':me!u@h PART #again'
    T.ok(chat.buffer('test', '#again'), 'rejoined, then parted: kept')

    -- a buffer for a channel we aren't in only closes
    chat.open('test', '#gone')
    c:take()
    chat.close('test', '#gone')
    T.eq(c:take(), {}, 'no PART')
end)

T.case('part leaves the shown channel, with or without a reason, and keeps its buffer', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #chan'
    c:take()
    T.command('part', nil, '#chan')
    T.eq(c:take(), {'PART #chan'}, 'no reason')
    c:recv ':me!u@h PART #chan'
    T.ok(chat.buffer('test', '#chan'), 'the buffer stays')

    T.command('part', nil, '#chan')
    T.eq(c:take(), {}, 'not in it: nothing sent')
    T.ok(T.log_lines 'error'[1]:find('not in #chan', 1, true), 'refused')

    c:recv ':me!u@h JOIN #chan'
    c:take()
    T.command('part see you later', nil, '#chan')
    T.eq(c:take(), {'PART #chan :see you later'}, 'with a reason')

    c:recv ':alice!a@h PRIVMSG me :hi'
    T.command('part', nil, 'alice')
    T.ok(T.log_lines 'error'[2]:find('not a channel: alice', 1, true), 'not a channel')

    -- offline, the channel is only taken off those the next connection joins
    c:recv ':me!u@h JOIN #chan'
    T.require 'hub.net.manager'.disconnect 'test'
    c:finish()
    c:take()
    T.ok(chat.joined('test', '#chan'), 'to be rejoined')
    T.command('part', nil, '#chan')
    T.eq(c:take(), {}, 'nothing sent')
    T.ok(not chat.joined('test', '#chan'), 'not to be rejoined')
    T.ok(chat.buffer('test', '#chan'), 'its buffer kept')
    T.eq(HUB.state.nets.test.intent.channels, {}, 'gone from the intent')
end)

T.case('away sets our away message, or clears it, and offline only for the next connection', function()
    local c = boot()
    local intent = HUB.state.nets.test.intent
    T.command('away gone fishing', nil, nil)
    T.eq(c:take(), {'AWAY :gone fishing'}, 'with a message')
    T.eq(intent.away, 'gone fishing', 'kept for the next connection')
    c:recv ':srv 306 me :You have been marked as being away'
    T.eq(HUB.state.nets.test.irc.away, 'gone fishing', 'away, with it')

    T.command('away', nil, nil)
    T.eq(c:take(), {'AWAY'}, 'with none, back')
    T.eq(intent.away, nil, 'nor on the next connection')
    c:recv ':srv 305 me :You are no longer marked as being away'
    T.eq(HUB.state.nets.test.irc.away, false, 'here')

    T.require 'hub.net.manager'.disconnect 'test'
    c:finish()
    c:take()
    T.command('away brb', nil, nil)
    T.eq(c:take(), {}, 'offline: nothing sent')
    T.eq(intent.away, 'brb', 'set on the next connection')
    T.command('away', nil, nil)
    T.eq(intent.away, nil, 'and cleared')
end)

T.case('topic sets and clears, and Tab offers the current one to edit', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    control.init_state(HUB.state)
    local cmdline = T.require 'hub.ui.cmdline'
    local editor = T.require 'hub.ui.editor'
    local keymap = T.require 'hub.ui.keymap'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 332 me #chan :old topic'
    c:recv ':srv 353 me = #chan :@me bob'
    c:take()
    talk.set_target('test', '#chan')

    cmdline.execute 'topic new topic'
    T.eq(c:take(), {'TOPIC #chan :new topic'}, 'set')
    cmdline.execute 'topic'
    T.eq(c:take(), {'TOPIC #chan :'}, 'cleared')

    local input = HUB.state.ui.input
    input.mode = 'command'
    local function tab(typed)
        editor.reset(input.editor)
        for _, ch in utf8.codes(typed) do editor.add(input.editor, ch) end
        T.require 'hub.lib.bindings'.press(keymap.input, nil, 'tab')
        return editor.content(input.editor)
    end
    T.eq(tab 'topic ', 'topic old topic', 'the current topic')
    T.eq(tab 'topic b', 'topic bob', 'after that, nicks')
    T.eq(tab 'topic@test ', 'topic@test old topic', 'naming the network')
    c:recv ':srv TOPIC #chan :'
    T.eq(tab 'topic ', 'topic #chan', 'no topic: channels and nicks')
end)

T.case('invite a nick to the shown channel or one named, and show the reply there', function()
    local c, chat = boot()
    c:recv ':me!u@h JOIN #chan'
    c:recv ':me!u@h JOIN #other'
    c:take()
    local function last_error()
        local lines = T.log_lines 'error'
        return lines[#lines] or ''
    end

    T.command('invite bob', nil, '#chan')
    T.eq(c:take(), {'INVITE bob #chan'}, 'the shown channel')
    T.command('invite bob #other', nil, '#chan')
    T.eq(c:take(), {'INVITE bob #other'}, 'the one named')

    T.command('invite bob', nil, 'alice')
    T.ok(last_error():find('not a channel: alice', 1, true), 'no channel shown')
    T.command('invite bob alice', nil, '#chan')
    T.ok(last_error():find('not a channel: alice', 1, true), 'a nick named for the channel')
    T.command('invite #x', nil, '#chan')
    T.ok(last_error():find('not a nick: #x', 1, true), 'a channel named for the nick')
    T.command('invite bob #a #b', nil, '#chan')
    T.ok(last_error():find('usage: /invite nick [channel]', 1, true), 'two channels: the usage')
    T.eq(c:take(), {}, 'nothing sent for them')

    c:recv ':srv 341 me bob #chan'
    c:recv ':srv 443 me carol #chan :is already on channel'
    T.eq(texts(chat.buffer('test', '#chan')), {
        'JOIN #chan',
        '341 me bob #chan',
        '443 me carol #chan is already on channel',
    }, 'the reply and the refusal in the channel')

    T.eq(T.complete_args('invite bob ', '#o', nil, '#chan'), {'#other'}, 'Tab: channels we are in')
    T.eq(T.complete_args('invite bob #other ', '', nil, '#chan'), {}, 'nothing past the channel')
end)

T.case('op, deop, voice and devoice nicks, or ourselves', function()
    local c = boot()
    c:recv ':me!u@h JOIN #chan'
    c:take()

    T.command('op a b c d', nil, '#chan')
    T.eq(c:take(), {'MODE #chan +ooo a b c', 'MODE #chan +o d'}, 'three to a line by default')
    c:recv ':srv 005 me MODES=4 :are supported'
    T.command('devoice a b c d e', nil, '#chan')
    T.eq(c:take(), {'MODE #chan -vvvv a b c d', 'MODE #chan -v e'}, 'as many as MODES')
    c:recv ':srv 005 me MODES :are supported'
    T.command('voice a b c d e', nil, '#chan')
    T.eq(c:take(), {'MODE #chan +vvvvv a b c d e'}, 'MODES without a limit')

    T.command('op', nil, '#chan')
    T.eq(c:take(), {'PRIVMSG ChanServ :OP #chan'}, 'op ourselves through ChanServ')
    T.command('voice', nil, '#chan')
    T.eq(c:take(), {'PRIVMSG ChanServ :VOICE #chan'}, 'voice ourselves through ChanServ')
    T.command('deop', nil, '#chan')
    T.eq(c:take(), {'MODE #chan -o me'}, 'deop ourselves directly')
    T.command('devoice', nil, '#chan')
    T.eq(c:take(), {'MODE #chan -v me'}, 'devoice ourselves directly')
end)

T.case('mode changes the shown channel, checked against CHANMODES, or shows it', function()
    local c = boot()
    local bus = T.require 'hub.runtime.bus'
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=bq,k,l,imnst MODES=2 :are supported'
    c:recv ':me!u@h JOIN #chan'
    c:take()
    local shown = {}
    bus.on(HUB.current.bus, 'chat.show_channel', 'test', function(ev) table.insert(shown, ev.target) end)

    T.command('mode +nt-s', nil, '#chan')
    T.eq(c:take(), {'MODE #chan +nt-s'}, 'flags')
    T.command('mode +kl key 50', nil, '#chan')
    T.eq(c:take(), {'MODE #chan +kl key 50'}, 'arguments in order')
    T.command('mode -l+o-k bob key', nil, '#chan')
    T.eq(c:take(), {'MODE #chan -l+o-k bob key'}, 'unset l takes none; k does')
    T.command('mode +ooo-v a b c d', nil, '#chan')
    T.eq(c:take(), {'MODE #chan +oo a b', 'MODE #chan +o-v c d'}, 'as many arguments a line as MODES')
    T.command('mode i', nil, '#chan')
    T.eq(c:take(), {'MODE #chan +i'}, 'no sign: sets, as the server reads it')

    for bad, why in pairs {
        ['mode +x'] = 'not a channel mode here: x',
        ['mode +k'] = '+k needs an argument',
        ['mode +n extra'] = 'more arguments than the modes take: extra',
        ['mode +'] = 'no modes: +',
    } do
        T.command(bad, nil, '#chan')
        T.eq(c:take(), {}, 'unsent: ' .. bad)
        local errors = T.log_lines 'error'
        T.eq(errors[#errors], '/mode: ' .. why, 'refused')
    end

    T.command('mode', nil, '#chan')
    T.eq(c:take(), {'MODE #chan'}, 'none: modes asked for again')
    T.command('mode +bq', nil, '#chan')
    T.eq(c:take(), {'MODE #chan +b', 'MODE #chan +q'}, 'only lists: fetched')
    T.eq(shown, {'#chan', '#chan'}, 'and shown')
end)

T.case('Tab after mode offers what fits the argument', function()
    local c = boot()
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=bq,k,l,imnst :are supported'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me bob'
    c:recv ':srv 324 me #chan +k sekrit'
    c:take()

    T.eq(T.complete_args('mode +o ', 'b', nil, '#chan'), {'bob'}, 'nicks for a prefix mode')
    T.eq(T.complete_args('mode +lo 5 ', 'b', nil, '#chan'), {'bob'}, 'past earlier arguments')
    T.eq(T.complete_args('mode -k ', '', nil, '#chan'), {'sekrit'}, 'the key to unset')
    T.eq(T.complete_args('mode +b ', '', nil, '#chan'), nil, 'nothing for a mask to set')
    T.eq(T.complete_args('mode -b ', '', nil, '#chan'), nil, 'a list not fetched')
    T.eq(c:take(), {'MODE #chan +b'}, 'is asked for')
    c:recv ':srv 367 me #chan *!*@bad.example op 1700000000'
    c:recv ':srv 368 me #chan :End of Channel Ban List'
    T.eq(T.complete_args('mode -b ', '', nil, '#chan'), {'*!*@bad.example'}, 'its masks')
end)

T.case('Tab after op and voice offers the members they would change', function()
    local c = boot()
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=bq,k,l,imnst :are supported'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me @alice +bob carol'
    c:take()
    local function sorted(t) table.sort(t) return t end
    T.eq(sorted(T.complete_args('op ', '', nil, '#chan')), {'bob', 'carol'}, 'op: the unopped')
    T.eq(sorted(T.complete_args('deop ', '', nil, '#chan')), {'alice', 'me'}, 'deop: the opped')
    T.eq(T.complete_args('deop me ', '', nil, '#chan'), {'alice'}, 'but for those named')
    T.eq(T.complete_args('deop ALICE ', '', nil, '#chan'), {'me'}, 'named in any case')
    T.eq(T.complete_args('devoice ', '', nil, '#chan'), {'bob'}, 'devoice: the voiced')
    T.eq(T.complete_args('voice ', 'b', nil, '#chan'), {}, 'voice: not them')
    T.eq(T.complete_args('op ', 'b'), nil, 'no channel shown: the default')
end)

T.case('Tab after ctcp offers the common requests', function()
    boot()
    T.eq(T.complete_args('ctcp ', 'b'), nil, 'the target is the default\'s')
    T.eq(T.complete_args('ctcp bob ', 'v'), {'VERSION'}, 'a request, in any case')
    T.eq(T.complete_args('ctcp bob PING ', ''), {}, 'nothing after it')
    T.eq(T.complete_args('ctcp #chan ', 'p'), {'PING'}, 'to a channel too')
end)

T.case('Tab after unban offers the ban list, fetching it first', function()
    local c = boot()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    control.init_state(HUB.state)
    local editor = T.require 'hub.ui.editor'
    local keymap = T.require 'hub.ui.keymap'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me bob'
    c:take()
    talk.set_target('test', '#chan')

    local input = HUB.state.ui.input
    input.mode = 'command'
    local function tab(typed)
        editor.reset(input.editor)
        for _, ch in utf8.codes(typed) do editor.add(input.editor, ch) end
        T.require 'hub.lib.bindings'.press(keymap.input, nil, 'tab')
        return editor.content(input.editor)
    end
    T.eq(tab 'unban *', 'unban *', 'nothing yet')
    T.eq(c:take(), {'MODE #chan +b'}, 'the list asked for')
    c:recv ':srv 367 me #chan *!*@bad.example op 1700000000'
    c:recv ':srv 368 me #chan :End of Channel Ban List'
    T.eq(tab 'unban *', 'unban *!*@bad.example', 'a mask')
    T.eq(tab 'unban b', 'unban bob', 'a nick')
    T.eq(c:take(), {}, 'fetched once')
end)

T.case('Tab after close offers buffers, and after sasl credentials', function()
    local c = boot {sasl = {credentials = {
        {mechanism = 'EXTERNAL'},
        {name = 'main', mechanism = 'PLAIN', username = 'u', password = 'p'},
    }}}
    c:recv ':me!u@h JOIN #chan'
    c:recv ':me!u@h JOIN #other'
    T.require 'hub.features.chat'.open('test', 'bob')
    local function sorted(t) table.sort(t) return t end
    T.eq(T.complete_args('close ', '#'), {'#chan', '#other'}, 'channels, sorted')
    T.eq(T.complete_args('close ', 'b'), {'bob'}, 'queries')
    T.eq(T.complete_args('close #chan ', ''), {}, 'one target')
    T.eq(sorted(T.complete_args('sasl ', '')), {'EXTERNAL', 'main'}, 'credentials by name')
    T.eq(T.complete_args('sasl ', 'm'), {'main'}, 'matching')
    T.eq(T.complete_args('sasl ', 'ext'), {'EXTERNAL'}, 'in any case')
    T.eq(T.complete_args('sasl main ', ''), {}, 'one credential')
end)

T.case('Tab on a nick or channel argument gives the default, and nothing past it', function()
    boot()
    T.eq(T.complete_args('whois ', 'b'), nil, 'the default for the nick')
    T.eq(T.complete_args('whois bob ', ''), {}, 'one nick')
    T.eq(T.complete_args('ban bob ', '', nil, '#chan'), {}, 'one mask or nick')
    T.eq(T.complete_args('unban bob ', '', nil, '#chan'), {}, 'one to unset')
    T.eq(T.complete_args('whowas bob ', ''), {}, 'nothing for a count')
    T.eq(T.complete_args('kick bob ', ''), nil, 'but a reason is the default\'s')
    T.eq(T.complete_args('serverhelp ', 'b'), {}, 'and a help topic has none')
end)

-- Tab and S-Tab on a line in talk mode, on the shown buffer #chan
local function talk_tab()
    local control = T.require 'hub.ui.control'
    local talk = T.require 'hub.ui.talk'
    control.init_state(HUB.state)
    local editor = T.require 'hub.ui.editor'
    local keymap = T.require 'hub.ui.keymap'
    talk.set_target('test', '#chan')
    local input = HUB.state.ui.input
    input.mode = 'talk'
    local function press(key)
        T.require 'hub.lib.bindings'.press(keymap.input, nil, key)
        return editor.content(input.editor)
    end
    return function(typed)
        if typed then
            editor.reset(input.editor)
            for _, ch in utf8.codes(typed) do editor.add(input.editor, ch) end
        end
        return press('tab')
    end, function(typed)
        editor.reset(input.editor)
        for _, ch in utf8.codes(typed) do editor.add(input.editor, ch) end
        return press('S-tab')
    end
end

T.case('Tab folds names as the network does', function()
    local c = boot()
    c:recv ':me!u@h JOIN #Chan'
    c:recv ':srv 353 me = #Chan :@me Bob{x alice CAROL'
    local tab = talk_tab()
    T.eq(tab 'BOB', 'Bob{x', 'a nick, in its own case')
    T.eq(tab 'bob[', 'Bob{x', 'rfc1459 folds [ with {')
    T.eq(tab '#c', '#Chan', 'a channel')
    T.eq(tab 'a', 'alice', 'one of them')
    T.eq(tab '', '#Chan', 'sorted by folded name, not bytes')
    T.eq(tab(), 'alice', 'next')
    T.eq(tab(), 'Bob{x', 'next')
    T.eq(tab(), 'CAROL', 'next')
    T.eq(tab(), 'me', 'next')

    c:recv ':srv 005 me CASEMAPPING=ascii :are supported'
    T.eq(tab 'bob[', 'bob[', 'ascii does not')
    T.eq(tab 'bob{', 'Bob{x', 'but folds letters')

    c:take()
    T.eq(T.complete_args('close ', '#C', nil, '#Chan'), {'#Chan'}, 'close offers buffers by fold')
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=bq,k,l,imnst :are supported'
    T.eq(T.complete_args('mode +o ', 'AL', nil, '#Chan'), {'alice'}, 'mode offers nicks by fold')
end)

T.case('Tab starts at the last speaker who matches, within the sorted cycle', function()
    local c = boot()
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me halloy1 halloy2 halloy3 hallie zed gone'
    local tab, backtab = talk_tab()

    T.eq(tab 'hal', 'hallie', 'nobody has spoken: from the top')
    T.eq(backtab 'hal', 'halloy3', 'or the bottom')

    c:recv ':halloy3!u@h PRIVMSG #chan :first'
    c:recv ':HALLOY2!u@h PRIVMSG #chan :second'
    c:recv ':zed!u@h PRIVMSG #chan :third'
    T.eq(tab 'hal', 'halloy2', 'the newest who matches, whatever their case')
    T.eq(tab(), 'halloy3', 'then on through the cycle')
    T.eq(tab(), 'hallie', 'wrapping round')
    T.eq(tab(), 'halloy1', 'to the rest')
    T.eq(backtab 'hal', 'halloy2', 'S-Tab starts there too')
    T.eq(tab '', 'zed', 'nothing typed: the last speaker of all')

    c:recv ':halloy1!u@h NOTICE #chan :a notice is speaking'
    T.eq(tab 'hal', 'halloy1', 'notices count')
    c:recv ':halloy3!u@h TOPIC #chan :a topic is not'
    c:recv ':halloy2!u@h PART #chan'
    T.eq(tab 'hal', 'halloy1', 'neither do other changes')

    c:recv ':halloy1!u@h QUIT :gone'
    T.eq(tab 'hal', 'halloy3', 'someone gone is passed over')

    c:recv ':me!u@h PRIVMSG #chan :my own line'
    T.eq(tab 'm', 'me', 'still offered, when alone')
    c:recv ':srv 353 me = #chan :mabel'
    T.eq(tab 'm', 'mabel', 'but we are not the last speaker')
end)

T.case("Tab on /mode's nicks starts at the last speaker, and /close's buffers sorted", function()
    local c = boot()
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me Hal hallie halloy'
    local tab = talk_tab()
    HUB.state.ui.input.mode = 'command'

    T.eq(tab 'mode +o hal', 'mode +o Hal', 'nobody has spoken: from the top, by fold')
    T.eq(tab(), 'mode +o hallie', 'then on')
    c:recv ':halloy!u@h PRIVMSG #chan :hi'
    T.eq(tab 'mode +o hal', 'mode +o halloy', 'the last speaker')

    T.require 'hub.features.chat'.open('test', 'Bob')
    T.require 'hub.features.chat'.open('test', 'alice')
    T.eq(tab 'close ', 'close #chan', 'buffers by fold, not from the last speaker')
    T.eq(tab(), 'close alice', 'then on')
    T.eq(tab(), 'close Bob', 'in any case')
end)

T.case('channel ban mask rules', function()
    boot()
    local masks = T.require 'hub.features.chat.masks'
    T.eq(masks('~0a000001', '10.0.0.1', '10.0.0.1'), '*@10.0.0.1', 'simple')
    T.eq(masks('user', '10.0.0.1', 'localhost.localdomain'), 'user@10.0.0.1', 'no cloak with rDNS')
    T.eq(masks('user', '10.0.0.1', '10.0.0.1'), 'user@10.0.0.1', 'no cloak no rDNS')
    T.eq(masks('~user', '10.0.0.1', 'localhost.localdomain'), '*@10.0.0.1', 'no identd')
    T.eq(masks('~user', '10.0.0.1', 'unaffiliated/spammer'), '*@unaffiliated/spammer', 'cloak without identd')
    T.eq(masks('user', '10.0.0.1', 'unaffiliated/spammer'), '*@unaffiliated/spammer', 'cloak with identd')
    T.eq(masks('~user', '2001:470:7857:c::6667', '2001:470:7857:c::6667'), '*@2001:470:7857:c::6667', 'ipv6')
    T.eq(masks('user', '192.0.2.1', 'gateway/tor-sasl/user'), '*@gateway/tor-sasl/user', 'gateway, like a cloak')
    T.eq(masks('uid12345', nil, 'id-12345.ilkley.irccloud.com'), '?id12345@*.irccloud.com', 'IRCCloud')
    T.eq(masks('~user', nil, 'host.example'), '*@host.example', 'address hidden')
end)

T.case('quiet, ban, kick, kickban and their removal in the shown channel', function()
    local c = boot()
    c:recv ':srv 005 me CHANMODES=eIbq,k,flj,CFLMPQScgimnprstuz :are supported'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me bob'
    c:take()

    T.command('ban $a:spammer', nil, '#chan')
    T.command('quiet *!*@bad.example', nil, '#chan')
    T.eq(c:take(), {'MODE #chan +b $a:spammer', 'MODE #chan +q *!*@bad.example'}, 'masks and extbans as given')
    T.command('mode +bb :x y', nil, '#chan')
    T.eq(c:take(), {}, 'a typed argument starting with : is refused')
    T.eq(T.tracebacks(), {}, 'as a user error')

    T.command('quiet Bob', nil, '#chan')
    T.eq(c:take(), {'WHO Bob %tuihn,696'}, 'looked up')
    c:recv ':srv 354 me 696 ~b 255.255.255.255 unaffiliated/bob bob'
    T.eq(c:take(), {'MODE #chan +q *!*@unaffiliated/bob'}, 'quieted by cloak')

    T.command('kick :bob go away', nil, '#chan')
    T.eq(c:take(), {}, 'a nick before the reason starting with ":" sends nothing')
    local errors = T.log_lines 'error'
    T.eq(errors[#errors], '/kick: :bob can\'t start with ":" before the last parameter', 'and says why')

    T.command('kick bob go away', nil, '#chan')
    T.command('kick bob', nil, '#chan')
    T.eq(c:take(), {'KICK #chan bob :go away', 'KICK #chan bob'}, 'kick, with no lookup')

    T.command('kickban bob go away', nil, '#chan')
    c:recv ':srv 354 me 696 b 192.0.2.5 host.example bob'
    T.eq(c:take(), {'WHO bob %tuihn,696', 'MODE #chan +b *!b@192.0.2.5', 'KICK #chan bob :go away'}, 'kickban')

    T.command('kickban Gone', nil, '#chan')
    c:recv ':srv 315 me Gone :End of WHO'
    c:recv ':srv 314 me Gone g gone.example * :Gone'
    c:recv ':srv 369 me Gone :End of WHOWAS'
    T.eq(c:take(), {'WHO Gone %tuihn,696', 'WHOWAS Gone 1', 'MODE #chan +b *!*@gone.example', 'KICK #chan Gone'},
        'someone who left, by WHOWAS')

    T.command('unban *!*@old.example', nil, '#chan')
    T.eq(c:take(), {'MODE #chan -b *!*@old.example'}, 'a mask as given')
    T.command('unquiet bob', nil, '#chan')
    c:recv ':srv 354 me 696 ~b 255.255.255.255 unaffiliated/bob bob'
    T.eq(c:take(), {'WHO bob %tuihn,696', 'MODE #chan -q *!*@unaffiliated/bob'}, 'a nick by its mask')

    T.command('ban nobody', nil, '#chan')
    c:recv ':srv 315 me nobody :End of WHO'
    c:recv ':srv 406 me nobody :There was no such nickname'
    T.eq(c:take(), {'WHO nobody %tuihn,696', 'WHOWAS nobody 1'}, 'WHO, then WHOWAS')
    T.eq(T.log_lines 'chat', {'Failed to find nobody'}, 'not found')
    T.eq(next(HUB.tasks), nil, 'finished')

    -- whether we may is the server's to say
    c:recv ':srv MODE #chan -o me'
    T.command('unban *!*@old.example', nil, '#chan')
    T.eq(c:take(), {'MODE #chan -b *!*@old.example'}, 'sent unopped')
    T.command('quiet bob', nil, 'bob')
    errors = T.log_lines 'error'
    T.ok(errors[#errors]:find 'not a channel: bob', 'refused outside a channel')
    T.eq(c:take(), {}, 'nothing sent')

    -- where q is the owner prefix, a quiet would make an owner
    c:recv ':srv 005 me PREFIX=(qov)~@+ CHANMODES=beI,k,l,imnst :are supported'
    for _, line in ipairs {'quiet *!*@bad.example', 'unquiet bob'} do
        T.command(line, nil, '#chan')
    end
    T.eq(c:take(), {}, 'no +q list: nothing sent')
    errors = T.log_lines 'error'
    T.eq(errors[#errors - 1], '/quiet: test has no +q list (CHANMODES)', 'and says why')
    T.eq(errors[#errors], '/unquiet: test has no +q list (CHANMODES)', 'for the removal too')
end)

T.case('mentions notify once until seen, and dismiss', function()
    -- a bell backend that records what it was asked
    local calls = {}
    local recorder = {
        notify = function(n) table.insert(calls, {'notify', n.id, n.title, n.text}) end,
        dismiss = function(id) table.insert(calls, {'dismiss', id}) end,
    }
    local c, chat = boot(nil, {notifications = {backend = 'bell'}},
        {['hub.features.notify.bell'] = function() return recorder end})
    local notify = T.require 'hub.features.notify'
    local tty = T.require 'hub.runtime.tty'
    tty.set_focus(false)

    chat.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :one'
    c:recv ':bob!b@h PRIVMSG me :two'
    T.eq(calls, {{'notify', 'test.BOB', 'test bob', '<bob> one'}}, 'one until it is seen')

    tty.set_focus(true)
    c:recv ':bob!b@h PRIVMSG me :three'
    T.eq(#calls, 1, 'no notifications while focused')

    notify.dismiss('test', 'BOB')
    T.eq(calls[2], {'dismiss', 'test.BOB'}, 'dismissed by folded name')
    notify.dismiss('test', 'bob')
    T.eq(#calls, 2, 'only once')
    T.eq(chat.buffer('test', 'bob').mention, true, 'the buffer still shows the mention')

    tty.set_focus(false)
    c:recv ':bob!b@h PRIVMSG me :\x02bold\x02 \x0304,05red\x03 \x04ff0000hex\x0f'
    T.eq(calls[3], {'notify', 'test.BOB', 'test bob', '<bob> bold red hex'}, 'formatting stripped')

    chat.open('test', 'carol')
    c:recv ':carol!c@h PRIVMSG me :\x01ACTION \x02waves\x02\x01'
    T.eq(calls[4], {'notify', 'test.CAROL', 'test carol', '<carol> waves'}, 'an action without its framing')

    -- a renamed buffer's notification is dismissed under its new name
    c:recv ':carol!c@h NICK caroline'
    notify.dismiss('test', 'caroline')
    T.eq(calls[5], {'dismiss', 'test.CAROL'}, 'followed the rename')
end)

T.case('terminal-notifier notifications group by network and buffer, with a plain subtitle', function()
    boot()
    local notifier = T.require 'hub.features.notify.terminal-notifier'
    local runs = {}
    local methods = HUB.current.task_methods
    local execute = methods.execute
    methods.execute = function(_, command, args) table.insert(runs, {command, args}) return 0, '', '' end
    local ok, err = pcall(function()
        notifier.notify {id = 'test.{AFK}BOB', title = 'test [afk]bob', text = '<bob> hi'}
        notifier.dismiss 'test.{AFK}BOB'
    end)
    methods.execute = execute
    assert(ok, err)
    local args = runs[1][2]
    local subtitle, message, group
    for i, a in ipairs(args) do
        if a == '-group' then group = args[i + 1] end
        if a == '-subtitle' then subtitle = args[i + 1] end
        if a == '-message' then message = args[i + 1] end
    end
    T.eq({group, runs[2][2]}, {'irc.snowcone.test.{AFK}BOB', {'-remove', 'irc.snowcone.test.{AFK}BOB'}},
        'removed by its group')
    T.eq(subtitle, 'test [afk]bob', 'starts with the network')
    T.eq(message, '\\<bob> hi', 'a backslash, which terminal-notifier takes off')
end)

-- Capture what a notifier writes to the terminal, until the case ends
local function capture_stdout()
    local written = {}
    local stdout = io.stdout
    -- luacheck: push ignore 122
    io.stdout = {
        write = function(_, ...) for _, v in ipairs {...} do table.insert(written, v) end end,
        flush = function() end,
    }
    -- luacheck: pop
    T.cleanup(function() io.stdout = stdout end) -- luacheck: ignore 122
    return written
end

T.case('a buffer notifies once until it is seen, with any backend', function()
    for _, name in ipairs {'bell', 'iterm2'} do
        local c, chat = boot(nil, {notifications = {backend = name}})
        T.require 'hub.runtime.tty'.set_focus(false)
        chat.open('test', 'bob')
        local written = capture_stdout()
        c:recv ':bob!b@h PRIVMSG me :hi'
        c:recv ':bob!b@h PRIVMSG me :again'
        T.eq(#written, 1, name)
    end
end)

T.case('a notification of the backend before is dismissed as the one now', function()
    local dismissed = {}
    local c, chat = boot(nil, {notifications = {backend = 'bell'}}, {['hub.features.notify.terminal-notifier'] = function()
        return {notify = function() end, dismiss = function(id) table.insert(dismissed, id) end}
    end})
    T.require 'hub.runtime.tty'.set_focus(false)
    chat.open('test', 'bob')
    c:recv ':bob!b@h PRIVMSG me :hi'
    HUB.state.config.notifications.backend = 'terminal-notifier'
    T.require 'hub.features.notify'.dismiss('test', 'bob')
    T.eq(dismissed, {'test.BOB'}, 'by what it was about')
end)

T.case('a bell waits while a child process has the terminal', function()
    boot()
    local written = capture_stdout()
    local tty = T.require 'hub.runtime.tty'
    local bell = T.require 'hub.features.notify.bell'
    local child <const> = 1000 -- a task id no task has
    T.eq(tty.acquire(child), true, 'a child has the terminal')
    T.cleanup(function() tty.release(child) end)
    bell.notify({id = 'test.BOB', title = 'test bob', text = '<bob> hi'})
    T.eq(written, {}, 'nothing written over the child')
    tty.release(child)
    T.eq(written, {'\x07'}, 'rung once the terminal is back')
    T.eq(HUB.tty_held, nil, 'none held')
end)

-- Text with what a notification must not carry, and as it is shown
local hostile <const> = '<bob> hi\x07\x1b]0;owned\x07\0\xff\u{9c}'
local harmless <const> = '<bob> hi␇␛]0;owned␇␀\u{fffd}\u{fffd}'

T.case('iTerm2 notifications have a title, subtitle and scrubbed message', function()
    boot()
    local written = capture_stdout()
    local iterm2 = T.require 'hub.features.notify.iterm2'
    iterm2.notify {id = 'test.#C', title = 'test #c\x07', text = hostile}
    T.eq(#written, 1, 'one escape')
    local title, subtitle, message = written[1]:match
        '^\x1b%]1337;Notification=title=([%w+/=]+);subtitle=([%w+/=]+);message=([%w+/=]+)\x07$'
    T.ok(title, 'an OSC 1337 sequence: ' .. written[1])
    T.eq({mybase64.from_base64(title), mybase64.from_base64(subtitle), mybase64.from_base64(message)},
        {'Snowcone', 'test #c␇', harmless}, 'scrubbed')
end)

T.case('terminal-notifier notifications are scrubbed as iTerm2 ones are', function()
    boot()
    local notifier = T.require 'hub.features.notify.terminal-notifier'
    local runs = {}
    local methods = HUB.current.task_methods
    local execute = methods.execute
    methods.execute = function(_, _, args) table.insert(runs, args) return 0, '', '' end
    T.cleanup(function() methods.execute = execute end)
    notifier.notify {id = 'plugin:p.a\0b', title = 'test #c\x07', text = hostile}
    notifier.dismiss 'plugin:p.a\0b'
    local options = {}
    for i = 1, #runs[1], 2 do options[runs[1][i]] = runs[1][i + 1] end
    T.eq(options['-subtitle'], 'test #c␇', 'subtitle')
    T.eq(options['-message'], '\\' .. harmless, 'message')
    T.eq(options['-group'], 'irc.snowcone.plugin:p.a␀b', 'a group without NUL')
    T.eq(runs[2], {'-remove', options['-group']}, 'removed by the same')
    T.eq(options['-activate'], nil, 'a click activates nothing unless configured')
end)

T.case('a terminal-notifier notification activates the configured application', function()
    boot(nil, {notifications = {backend = 'terminal-notifier', activate = 'com.googlecode.iterm2'}})
    local notifier = T.require 'hub.features.notify.terminal-notifier'
    local args
    local methods = HUB.current.task_methods
    local execute = methods.execute
    methods.execute = function(_, _, a) args = a return 0, '', '' end
    T.cleanup(function() methods.execute = execute end)
    notifier.notify {id = 'test.BOB', title = 'test bob', text = 'hi'}
    T.eq({args[#args - 1], args[#args]}, {'-activate', 'com.googlecode.iterm2'}, 'by its bundle identifier')
end)

T.case('notify-send notifications are escaped, and closed by number', function()
    boot()
    local sender = T.require 'hub.features.notify.notify-send'
    local runs, during = {}, nil
    local methods = HUB.current.task_methods
    local execute = methods.execute
    methods.execute = function(_, command, args)
        table.insert(runs, {command, args})
        if during then during() end
        return 0, command == 'notify-send' and '42\n' or '', ''
    end
    T.cleanup(function() methods.execute = execute end)

    sender.notify {id = 'test.#C', title = '-t <#c>\x07', text = hostile .. [[ & \074b\076]]}
    T.eq(runs[1], {'notify-send', {'--print-id', '--app-name=Snowcone', '--', '-t <#c>␇',
        '&lt;bob&gt;' .. harmless:sub(#'<bob>' + 1) .. [[ &amp; \\074b\\076]]}},
        'the body without markup or C escapes, the title as it is')

    sender.dismiss 'test.#C'
    T.eq({#runs, runs[2][1], runs[2][2][#runs[2][2]]}, {2, 'dbus-send', 'uint32:42'}, 'closed')
    sender.dismiss 'test.#C'
    sender.dismiss 'test.OTHER'
    T.eq(#runs, 2, 'only once, and only what was sent')

    -- seen before notify-send has said its number
    during = function()
        during = nil
        sender.dismiss 'test.BOB'
        T.eq(#runs, 3, 'nothing to close yet')
    end
    sender.notify {id = 'test.BOB', title = 'test bob', text = 'hi'}
    T.eq({#runs, runs[4][1]}, {4, 'dbus-send'}, 'closed once it is known')
    T.eq(HUB.state.features.notify.sent, {}, 'none standing')
end)

-- A scratch directory, the task module, the prompts asked, and the
-- last crypto line, for the key and certificate commands
local function crypto_setup()
    boot()
    local dir = os.tmpname()
    os.remove(dir)
    assert(require 'pl.dir'.makepath(dir))
    local prompts = {}
    T.require 'hub.runtime.bus'.on(HUB.current.bus, 'task.prompt', 'test', function(ev)
        table.insert(prompts, ev)
    end)
    local function said()
        local lines = T.log_lines 'crypto'
        return lines[#lines]
    end
    return dir, T.require 'hub.runtime.task', prompts, said
end

-- What the last crypto line opens
local function last_keys()
    local data
    for e in T.require 'hub.lib.OrderedMap'.each(HUB.state.log) do
        if e.category == 'crypto' and e.detail then data = data or e.detail.data end
    end
    return data
end

T.case('key_new makes each type, with a password or none, and key_show reads it back', function()
    local dir, task, prompts, said = crypto_setup()
    local read = require 'pl.file'.read

    -- each is the last prompt's, answered
    local function make(kind, name, password)
        T.command('key_new ' .. kind .. ' ' .. dir .. '/' .. name)
        task.answer(prompts[#prompts].task, password)
        return said()
    end

    local line = make('ec:P-256', 'ec.pem', '')
    local b64 = line:match('^' .. dir .. '/ec%.pem EC key: /msg NickServ SET PUBKEY (%S+)$')
    T.ok(b64, line)
    T.eq(#mybase64.from_base64(b64), 33, 'the point compressed')
    local text = read(dir .. '/ec.pem')
    T.ok(text:find('BEGIN PRIVATE KEY', 1, true) and text:find('BEGIN PUBLIC KEY', 1, true),
        'unencrypted without a password, and the public key after it')
    T.eq(require 'lfs'.attributes(dir .. '/ec.pem', 'permissions'), 'rw-------', 'only we can read it')

    -- the log line opens what key_show found
    local entry
    for e in T.require 'hub.lib.OrderedMap'.each(HUB.state.log) do
        if e.category == 'crypto' then entry = e end
    end
    T.eq({entry.detail.kind, entry.detail.data.type, entry.detail.data.group, entry.detail.data.public},
        {'keys', 'EC', 'prime256v1', b64}, 'a line that holds it')

    line = make('x25519', 'x.pem', 'sekrit')
    T.ok(line:match('x%.pem X25519 key: /msg NickServ SET X25519%-PUBKEY %S+$'), line)
    T.ok(read(dir .. '/x.pem'):find('BEGIN ENCRYPTED PRIVATE KEY', 1, true), 'encrypted with one')
    local asked = #prompts
    T.command('key_show ' .. dir .. '/x.pem')
    T.eq({said(), #prompts}, {line, asked}, 'read back from its public key, with no password')

    -- a file with only an encrypted private key asks for its password
    local k = myopenssl.gen_pkey 'X25519'
    assert(require 'pl.file'.write(dir .. '/bare.pem', k:to_private_pem('aes256', 'pw')))
    T.command('key_show ' .. dir .. '/bare.pem')
    task.answer(prompts[#prompts].task, 'pw')
    T.eq(said(), dir .. '/bare.pem X25519 key: /msg NickServ SET X25519-PUBKEY ' .. mybase64.to_base64(k:export().pub),
        'the private key read')
    T.command('key_show ' .. dir .. '/bare.pem')
    task.answer(prompts[#prompts].task, 'nope')
    local function last_error() local l = T.log_lines 'error' return l[#l] end
    T.eq(last_error(), 'key_show: wrong password', 'a wrong password')
    T.eq(T.require 'hub.runtime.log'.errors().total, 0, 'a failure, not an error')

    -- a key services don't take as itself is the key alone, its PEM in the pane
    T.eq(make('ed25519', 'ed.pem', ''), dir .. '/ed.pem ED25519 key', 'no command')
    T.eq(make('rsa:1024', 'rsa.pem', ''), dir .. '/rsa.pem RSA key', 'RSA')
    T.ok(last_keys().public_pem:find('BEGIN PUBLIC KEY', 1, true),
        'its public key shown')

    -- a type that can't be made is said before the password is asked
    asked = #prompts
    for _, kind in ipairs {'rsa', 'rsa:big', 'ec', 'ed25519:5', 'dsa', ':x'} do
        T.command('key_new ' .. kind .. ' ' .. dir .. '/bad.pem')
    end
    T.eq(T.log_lines 'error', {
        'key_show: wrong password',
        '/key_new: rsa needs its size in bits, as rsa:4096',
        '/key_new: rsa needs its size in bits, as rsa:4096',
        '/key_new: ec needs its curve, as ec:P-256',
        '/key_new: ed25519 takes no size',
        '/key_new: unknown key type dsa; one of rsa:BITS, ec:CURVE, ed25519, ed448, ml-dsa:SET, x25519, x448',
        '/key_new: unknown key type :x; one of rsa:BITS, ec:CURVE, ed25519, ed448, ml-dsa:SET, x25519, x448',
    }, 'refused')
    T.eq(#prompts, asked, 'without asking')

    -- an existing file is left alone; an answer refused writes nothing
    local before = read(dir .. '/ec.pem')
    T.command('key_new ec:P-256 ' .. dir .. '/ec.pem')
    task.answer(prompts[#prompts].task, '')
    T.ok(last_error():find('^key_new: .*File exists'), 'an existing file is refused: ' .. last_error())
    T.eq(read(dir .. '/ec.pem'), before, 'and left alone')
    T.command('key_new x25519 ' .. dir .. '/never.pem')
    task.answer(prompts[#prompts].task, nil)
    T.eq(last_error(), 'key_new: aborted', 'an answer refused aborts')
    T.ok(not require 'pl.path'.exists(dir .. '/never.pem'), 'and writes nothing')

    require 'pl.dir'.rmtree(dir)
end)

T.case('cert_new signs a certificate for a key, and key_show gives its fingerprints', function()
    local dir, task, prompts, said = crypto_setup()
    local function key(kind, name, password)
        T.command('key_new ' .. kind .. ' ' .. dir .. '/' .. name)
        task.answer(prompts[#prompts].task, password)
    end
    local function show(name, method)
        T.command('key_show ' .. dir .. '/' .. name .. ' ' .. method)
        return said():match ': (%S+)$'
    end

    key('ed25519', 'ed.pem', '')
    T.command('cert_new ' .. dir .. '/ed.pem ' .. dir .. '/ed.crt')
    T.eq(said(), string.format('%s/ed.crt certificate for %s/ed.pem; /key_show %s/ed.crt METHOD shows its fingerprint',
        dir, dir, dir), 'made')
    local pem = require 'pl.file'.read(dir .. '/ed.crt')
    T.ok(pem:find('BEGIN CERTIFICATE', 1, true) and not pem:find('PRIVATE', 1, true), 'the certificate alone')

    -- a certificate's fingerprint is of all of it, in upper case
    local x509 = myopenssl.read_x509(pem)
    local function hex(bytes)
        return (bytes:gsub('.', function(c) return string.format('%02X', c:byte()) end))
    end
    for _, digest in ipairs {'sha1', 'sha256', 'sha512'} do
        T.eq(show('ed.crt', digest), hex(x509:fingerprint(myopenssl.get_digest(digest))), digest)
    end
    T.eq(said(), dir .. '/ed.crt certificate sha512: ' .. hex(x509:fingerprint(myopenssl.get_digest 'sha512')),
        'the line')
    T.eq(last_keys().commands,
        {'/msg NickServ CERT ADD ' .. hex(x509:fingerprint(myopenssl.get_digest 'sha512'))}, 'its command')

    -- an SPKI one is of the key, so the key file gives it too
    local spki = show('ed.crt', 'spki_sha256')
    T.ok(spki:match '^SPKI:SHA2%-256:%x+$' and #spki == 14 + 64 and spki == spki:gsub('%x+$', string.lower), spki)
    T.eq(show('ed.pem', 'spki_sha256'), spki, 'the same from the key')
    T.ok(show('ed.pem', 'spki_sha512'):match '^SPKI:SHA2%-512:' , 'sha512')

    -- an encrypted RSA key, and an EC one, sign with SHA-256
    key('rsa:1024', 'rsa.pem', 'pw')
    T.command('cert_new ' .. dir .. '/rsa.pem ' .. dir .. '/rsa.crt')
    task.answer(prompts[#prompts].task, 'pw')
    T.eq(show('rsa.crt', 'spki_sha256'), show('rsa.pem', 'spki_sha256'), 'an RSA key, through its password')
    key('ec:P-256', 'ec.pem', '')
    T.command('cert_new ' .. dir .. '/ec.pem ' .. dir .. '/ec.crt')
    T.eq(show('ec.crt', 'spki_sha512'), show('ec.pem', 'spki_sha512'), 'an EC key')

    -- the key identifier is SHA-1 of the key itself (RFC 5280 4.2.1.2):
    -- an Ed25519 key's raw bytes, and the RSAPublicKey that ends an RSA
    -- key's DER, 140 bytes at 1024 bits
    local function key_id(crt)
        local text = myopenssl.read_x509(require 'pl.file'.read(dir .. '/' .. crt)):to_text()
        return text:match 'Subject Key Identifier: *\n *([%x:]+)'
    end
    local function colons(bytes)
        return (hex(bytes):gsub('..', '%0:'):sub(1, -2))
    end
    local function public(name)
        return myopenssl.read_pem(require 'pl.file'.read(dir .. '/' .. name), false)
    end
    local sha1 = myopenssl.get_digest 'sha1'
    T.eq(key_id('ed.crt'), colons(sha1:digest(public('ed.pem'):export().pub)), 'an Ed25519 key')
    T.eq(key_id('rsa.crt'), colons(sha1:digest(public('rsa.pem'):to_public_der():sub(-140))), 'an RSA key')

    T.eq(T.log_lines 'error', {}, 'nothing refused yet')
    key('x25519', 'x.pem', '')
    T.command('cert_new ' .. dir .. '/x.pem ' .. dir .. '/x.crt')
    T.command('key_show ' .. dir .. '/ed.pem sha1')
    T.command('key_show ' .. dir .. '/ed.crt md5')
    -- what a task refuses is a failure named for the task
    T.eq(T.log_lines 'error', {
        'cert_new: an X25519 key cannot sign a certificate',
        'key_show: sha1 fingerprints a certificate; ' .. dir .. '/ed.pem has none',
        '/key_show: unknown method md5; one of sha1, sha256, sha512, spki_sha256, spki_sha512',
    }, 'refused')
    T.ok(not require 'pl.path'.exists(dir .. '/x.crt'), 'no certificate written')

    require 'pl.dir'.rmtree(dir)
end)

-- ML-DSA needs OpenSSL 3.5
if pcall(myopenssl.gen_pkey, 'ML-DSA-44') then
    T.case('key_new makes an ML-DSA key, by its parameter set, which signs a certificate', function()
        local dir, task, prompts, said = crypto_setup()
        local file = require 'pl.file'

        T.command('key_new ml-dsa:65 ' .. dir .. '/ml.pem')
        task.answer(prompts[#prompts].task, '')
        T.eq(said(), dir .. '/ml.pem ML-DSA-65 key', 'made')
        T.command('cert_new ' .. dir .. '/ml.pem ' .. dir .. '/ml.crt')
        T.command('key_show ' .. dir .. '/ml.crt spki_sha256')
        local from_cert = said():match ': (%S+)$'
        T.command('key_show ' .. dir .. '/ml.pem spki_sha256')
        T.eq(said():match ': (%S+)$', from_cert, 'the certificate is for the key')

        -- its key identifier is SHA-1 of the raw key, past two-byte DER lengths
        local text = myopenssl.read_x509(file.read(dir .. '/ml.crt')):to_text()
        local raw = myopenssl.read_pem(file.read(dir .. '/ml.pem'), false):export().pub
        local id = myopenssl.get_digest 'sha1':digest(raw):gsub('.', function(c)
            return string.format('%02X:', c:byte())
        end):sub(1, -2)
        T.eq(text:match 'Subject Key Identifier: *\n *([%x:]+)', id, 'the key identifier')
        T.ok(text:find('ML-DSA-65', 1, true), 'signed with ML-DSA')

        for _, set in ipairs {'', ':66'} do
            T.command('key_new ml-dsa' .. set .. ' ' .. dir .. '/bad.pem')
        end
        T.eq(T.log_lines 'error', {
            '/key_new: ml-dsa needs its parameter set, as ml-dsa:65: 44, 65 or 87',
            '/key_new: ml-dsa needs its parameter set, as ml-dsa:65: 44, 65 or 87',
        }, 'a set it has not')
        require 'pl.dir'.rmtree(dir)
    end)
end

T.case('a + channel keeps its name where + is a STATUSMSG prefix too', function()
    local c = T.boot_registered {isupport = 'CHANTYPES=#+ STATUSMSG=@+'}
    local chat = T.require 'hub.features.chat'
    c:recv ':me!u@h JOIN +chan'
    c:recv ':alice!a@h PRIVMSG +chan :hello'
    c:recv ':alice!a@h PRIVMSG @+chan :ops'
    T.eq(chat.buffer('test', 'chan'), nil, 'no buffer for chan')
    local line = chat.newest(chat.buffer('test', '+chan'))
    T.eq({line.msg[2], line.msg.statusmsg}, {'ops', '@'}, 'both in +chan')
end)

T.case('/wmsg on a network not connected says so', function()
    local c = boot()
    c:finish 'reset'
    T.command('wmsg #a bob hello', 'test', '#a')
    local lines = T.log_lines()
    T.eq(lines[#lines], '/wmsg: test is not connected', 'a failure, not an error')
    T.eq(T.tracebacks(), {}, 'and no traceback')
end)

T.case('Tab on members and masks goes through them in order', function()
    local c = boot()
    c:recv ':srv 005 me PREFIX=(ov)@+ CHANMODES=bq,k,l,imnst :are supported'
    c:recv ':me!u@h JOIN #chan'
    c:recv ':srv 353 me = #chan :@me dave alice carol bob'
    c:recv ':srv 367 me #chan z!*@* op 1700000000'
    c:recv ':srv 367 me #chan a!*@* op 1700000000'
    c:recv ':srv 368 me #chan :End of Channel Ban List'
    T.eq(select(2, T.complete_args('voice ', '', nil, '#chan')), true, 'names, for the cycle to sort')
    T.complete_args('unban ', '', nil, '#chan') -- asks for the list
    c:recv ':srv 367 me #chan z!*@* op 1700000000'
    c:recv ':srv 367 me #chan a!*@* op 1700000000'
    c:recv ':srv 368 me #chan :End of Channel Ban List'
    T.eq(T.complete_args('unban ', '', nil, '#chan'),
        {'a!*@*', 'alice', 'bob', 'carol', 'dave', 'me', 'z!*@*'}, 'masks and nicks, sorted')
end)

T.case('commands on a network not connected all say so, before anything else', function()
    local c = boot {oper = {credentials = {{name = 'o', mechanism = 'password', username = 'o', password = {prompt = 'oper password'}}}},
        sasl = {credentials = {{name = 's', mechanism = 'PLAIN', username = 'u', password = {prompt = 'sasl password'}}}}}
    c:finish 'reset'
    for _, line in ipairs {'umode +i', 'oper', 'oper nosuch', 'sasl', 'topic hello', 'op bob', 'mode +m', 'chaninfo',
        'chaninfo bob', 'invite bob', 'list', 'wmsg #a bob hello'} do
        T.command(line, 'test', '#a')
        local lines = T.log_lines 'error'
        T.eq(lines[#lines], '/' .. line:match '^[^ ]+' .. ': test is not connected', line)
    end
    T.eq(T.tracebacks(), {}, 'failures, not errors')
end)

T.run()
