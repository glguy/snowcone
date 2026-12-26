-- hub's library modules on their own.
--
-- Run with:  snowcone tests/hub/test-lib.lua

-- A test reads what it expects to be there, and a nil fails it
---@diagnostic disable: need-check-nil

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')

local function ordered_map(max)
    T.boot {}
    local OrderedMap = T.require 'hub.lib.OrderedMap'
    return OrderedMap, OrderedMap.new(max)
end

local function collect(iter)
    local t = {}
    for v in iter do table.insert(t, v) end
    return t
end

T.case('Lua patterns are checked through to their end', function()
    T.boot {}
    local check = T.require 'hub.lib.luapattern'.check
    for _, good in ipairs {
        '', '^KLINE:EXPIRE:', 'a$', 'a$b', '[]]', '[^]]', '[%]]', '%f[%w]me%f[^%w]',
        '%bxy', '(a)%1', '()', '(a(b)%2)', '[a-z]+%d*', '*a', '^g[:,]', '%%', 'a-', '[%a_][%w_]*',
    } do
        T.eq(check(good), nil, good)
        T.ok(pcall(string.find, 'some text', good), 'Lua agrees: ' .. good)
    end
    for pattern, err in pairs {
        ['a['] = "missing ']'", ['x('] = 'unfinished capture', ['foo%'] = "ends with '%'",
        ['a%b'] = 'missing arguments to %b', ['a%bx'] = 'missing arguments to %b',
        ['a%f'] = "missing '['", ['a%fx'] = "missing '['", ['b[%'] = "missing ']'",
        ['a)'] = 'invalid pattern capture', ['a%1'] = 'invalid capture index %1',
        ['(a%1)'] = 'invalid capture index %1', ['a%0'] = 'invalid capture index %0',
        ['[a'] = "missing ']'", ['a%f[x'] = "missing ']'",
        [string.rep('()', 33)] = 'too many captures',
    } do
        local got = check(pattern)
        T.ok(got and got:find(err, 1, true), pattern .. ': ' .. tostring(got))
    end

    -- whatever passes, Lua matches without raising
    local alphabet = {'a', 'b', '(', ')', '[', ']', '%', '^', '$', '*', '+', '-', '?', '.', 'f', '1', '2'}
    local seed = 12345
    local function random(n)
        seed = (seed * 1103515245 + 12345) % 2147483648
        return seed % n + 1
    end
    local subjects = {'', 'a', 'ab', 'ba', 'aab(b)', 'a[b]a', '%a%', 'aaaa bbbb', '()[]%^$*+-?.f12'}
    for _ = 1, 20000 do
        local parts = {}
        for _ = 1, random(8) do table.insert(parts, alphabet[random(#alphabet)]) end
        local pattern = table.concat(parts)
        if check(pattern) == nil then
            for _, subject in ipairs(subjects) do
                local ok, err = pcall(string.find, subject, pattern)
                T.ok(ok, ('accepted %q raises on %q: %s'):format(pattern, subject, tostring(err)))
            end
        end
    end
end)

T.case('fail.call passes on a message for the user as a failure, and a fault as an error', function()
    T.boot {}
    local fail = T.require 'hub.lib.fail'
    local function caught(f, ...) return select(2, pcall(fail.call, f, ...)) end
    T.eq({fail.call(function(a, b) return a, nil, b end, 1, 2)}, {1, nil, 2}, 'what f returns')
    T.eq(fail.message(caught(error, 'bad value', 0)), 'bad value', 'level 0: a failure')
    T.eq(fail.message(caught(error, 'empty key in a:1:..b', 0)), 'empty key in a:1:..b',
        'level 0, though it echoes text that looks like a position')
    T.eq(fail.message(caught(error, '[string "x"]:1: oops', 0)), nil, "a loaded string's position: an error")
    T.eq(fail.message(caught(error, '(eval):2: oops', 0)), nil, "/eval's: an error")
    T.eq(fail.message(caught(fail.raise, 'no such thing')), 'no such thing', 'a failure: itself')
    local fault = caught(function() error 'a fault' end) -- with its position
    T.eq(fail.message(fault), nil, 'a fault: no failure')
    T.ok(type(fault) == 'string' and fault:find('\nstack traceback:\n', 1, true), 'with its traceback')
    T.eq(fail.message(caught(error, {})), nil, 'nor a value that is no string')
end)

T.case('scrub shows controls and bytes that are not UTF-8', function()
    T.boot {}
    local scrub = T.require 'hub.lib.scrub'
    T.eq(scrub 'plain é 漢', 'plain é 漢', 'valid text as it is')
    T.eq(scrub 'a\nb\x1b\u{85}', 'a␤b␛\u{fffd}', 'controls')
    T.eq(scrub 'caf\xe9', 'caf\u{fffd}', 'Latin-1 at the end')
    T.eq(scrub '\xe9t\xe9 é\n', '\u{fffd}t\u{fffd} é␤', 'and mixed with UTF-8')
    T.eq(scrub '日\xe6\x97', '日\u{fffd}\u{fffd}', 'a character cut short: one a byte')
    T.eq(scrub '\xed\xa0\x80', ('\u{fffd}'):rep(3), 'a surrogate')
    T.eq({scrub '|\u{200b} a\u{200b}\u{200b}b'}, {'| ab'}, 'zero-width spaces left out')
    T.eq({scrub 'I \u{2764}\u{fe0f} it\u{2122}\u{fe0f}'}, {'I \u{2764} it\u{2122}'}, 'symbols not made emoji')
end)

T.case('byte_cut keeps whole characters', function()
    T.boot {}
    local byte_cut = T.require 'hub.lib.byte_cut'
    T.eq(byte_cut('abc', 3), 'abc', 'all of it')
    T.eq(byte_cut('abcd', 3), 'abc', 'cut')
    T.eq({byte_cut('漢字', 3), byte_cut('漢字', 4), byte_cut('漢字', 5)}, {'漢', '漢', '漢'}, 'not inside a character')
    T.eq({byte_cut('漢字', 2), byte_cut('漢字', 0)}, {'', ''}, 'no room for one')
    T.eq(byte_cut('a😀', 4), 'a', 'of four bytes')
    T.eq(byte_cut(('\x80'):rep(9), 6), ('\x80'):rep(6), 'bytes that are not UTF-8, anywhere')
end)

T.case('each casemapping folds its own bytes and no others', function()
    T.boot {}
    local casemap = T.require 'hub.lib.casemap'
    local bytes = {}
    for b = 0, 255 do bytes[b + 1] = string.char(b) end
    local all = table.concat(bytes)
    local letters = all:sub(1, 97) .. 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'
    local rest = all:sub(128)
    T.eq(casemap.fold('ascii', all), letters .. '{|}~' .. rest, 'ascii')
    T.eq(casemap.fold('rfc1459-strict', all), letters .. '[\\]~' .. rest, 'rfc1459-strict')
    T.eq(casemap.fold('rfc1459', all), letters .. '[\\]^' .. rest, 'rfc1459')
    T.eq(casemap.fold(nil, all), casemap.fold('rfc1459', all), 'rfc1459 without a name')
end)

T.case('OrderedMap numbers entries and drops the oldest', function()
    local OrderedMap, om = ordered_map(3)
    T.eq({OrderedMap.first(om), OrderedMap.last(om), OrderedMap.size(om)}, {1, 0, 0}, 'empty')
    for _, v in ipairs {'a', 'b', 'c', 'd', 'e'} do OrderedMap.insert(om, v, v) end
    T.eq({OrderedMap.first(om), OrderedMap.last(om), OrderedMap.size(om)}, {3, 5, 3}, 'holds 3 to 5')
    T.eq({OrderedMap.get(om, 2), OrderedMap.get(om, 3), OrderedMap.get(om, 6)}, {nil, 'c', nil}, 'by number')
    T.eq(collect(OrderedMap.each(om)), {'e', 'd', 'c'}, 'newest first')
    T.eq(collect(OrderedMap.each(om, 1)), {'d', 'c'}, 'skipping the newest')
    T.eq(collect(OrderedMap.reveach(om)), {'c', 'd', 'e'}, 'oldest first')
    T.eq({OrderedMap.lookup(om, 'b'), OrderedMap.lookup(om, 'c')}, {nil, 'c'}, 'dropped keys forgotten')
    for _, v in ipairs {'f', 'g'} do OrderedMap.insert(om, v, v) end
    T.eq({(OrderedMap.get(om, 5)), (OrderedMap.get(om, 7))}, {'e', 'g'}, 'across the wrap')
end)

T.case('OrderedMap pops the newest, even after wrapping', function()
    local OrderedMap, om = ordered_map(3)
    for _, v in ipairs {'a', 'b', 'c', 'd'} do OrderedMap.insert(om, v, v) end
    T.eq({OrderedMap.pop(om)}, {'d', 'd'}, 'val and key')
    T.eq(OrderedMap.lookup(om, 'd'), nil, 'key forgotten')
    T.eq({OrderedMap.first(om), OrderedMap.last(om), OrderedMap.size(om)}, {2, 3, 2}, 'b and c left')
    T.eq(collect(OrderedMap.reveach(om)), {'b', 'c'}, 'no hole where d was')
    OrderedMap.insert(om, 'x', 'x')
    T.eq({(OrderedMap.get(om, 4)), (OrderedMap.get(om, 2))}, {'x', 'b'}, 'its number reused; b kept')
    OrderedMap.pop(om)
    OrderedMap.pop(om)
    OrderedMap.pop(om)
    T.eq({OrderedMap.size(om), OrderedMap.pop(om)}, {0}, 'empty, and popping more does nothing')
    T.eq(collect(OrderedMap.each(om)), {}, 'nothing to iterate')
    OrderedMap.insert(om, 'y', 'y')
    T.eq({OrderedMap.first(om), OrderedMap.last(om)}, {2, 2}, 'numbering goes on')
    OrderedMap.reset(om)
    T.eq({OrderedMap.first(om), OrderedMap.last(om), OrderedMap.size(om)}, {1, 0, 0}, 'reset')
end)

T.case('command specs fit the whole line, word by word', function()
    T.boot {}
    local mkcommand = T.require 'hub.lib.mkcommand'
    -- the values; their count, params.n, as count only when an optional
    -- word left out makes a nil among them
    local function parse(spec, args)
        local params = {}
        if not mkcommand(spec)(args, params) then return false end
        local n = params.n
        params.n = nil
        for i = 1, n do
            if params[i] == nil then
                params.count = n
                break
            end
        end
        return params
    end
    T.eq(parse('$g $r', 'alice'), false, 'a word with no text is a usage error')
    T.eq(parse('$g $r', '#chan'), false, 'and never splits the word')
    T.eq(parse('$g $r', 'alice hi there '), {'alice', 'hi there '}, 'the rest as typed')
    T.eq(parse('$g $R', 'alice'), {'alice', ''}, 'an empty rest')
    T.eq(parse('$g', 'a b'), false, 'a word left over')
    T.eq(parse('$g', ' a  '), {'a'}, 'spaces around')
    T.eq(parse('$g $r', '#voilà hi'), {'#voilà', 'hi'}, 'UTF-8 whole')
    T.eq(parse('$g $g', 'a  b'), {'a', 'b'}, 'more than one space between')
    T.eq(parse('$i', '42'), {42}, 'an integer')
    T.eq(parse('$i', '-3'), {-3}, 'signed')
    T.eq(parse('$i', '0x10'), false, 'not hex')
    T.eq(parse('$i', '99999999999999999999'), false, 'not too big')
    T.eq(parse('$f', '1.5e3'), {1500.0}, 'a number')
    T.eq(parse('$v', 'a_1'), {'a_1'}, 'an identifier')
    T.eq(parse('$v', '1a'), false, 'not starting with a digit')
    T.eq(parse('$q $g', '"two words" x'), {'two words', 'x'}, 'a quoted string')
    T.eq(parse('$q', [['mixed"]]), false, 'the same quote closes it')
    T.eq(parse('add $g', 'add x'), {'x'}, 'a literal word')
    T.eq(parse('add $g', 'del x'), false, 'that must match')
    T.eq(parse('$g $t', 'alice \x02hi\x02 there'), {'alice', '\x02hi\x02 there'}, 'text as the rest')
    T.eq(parse('$g $t', 'alice'), false, 'not empty')
    T.eq(parse('$g $T', 'alice'), {'alice', ''}, 'or possibly empty')
    T.ok(not pcall(mkcommand, '$t $g'), 'text last only')
    T.eq(parse('', ''), {}, 'no arguments')
    T.eq(parse('', 'x'), false, 'none given')
    T.ok(not pcall(mkcommand, '$r $g'), 'rest before the end refused')
    T.ok(not pcall(mkcommand, '$z'), 'an unknown type refused')

    -- optional words, last
    T.eq(parse('$g $i?', 'a 7'), {'a', 7}, 'an optional word given')
    T.eq(parse('$g $i?', 'a'), {'a', count = 2}, 'left out: nil, counted')
    T.eq(parse('$g $i?', 'a x'), false, 'given, it must fit')
    T.eq(parse('$g? $i?', ''), {count = 2}, 'all left out')
    T.eq(parse('$g? $i?', 'x'), {'x', count = 2}, 'a word goes to the first')
    T.eq(parse('$g? $i?', 'x 1 2'), false, 'a word left over')
    T.eq(parse('$g? $R', ''), {[2] = '', count = 2}, 'an empty rest after one left out')
    T.eq(parse('$g? $R', 'a b c'), {'a', 'b c'}, 'or the rest after it')
    T.eq(parse('$q?', [['a b']]), {'a b'}, 'a quoted string may be optional')
    T.ok(not pcall(mkcommand, '$g? $g'), 'a required word after an optional one refused')
    T.ok(not pcall(mkcommand, '$g? add'), 'a literal too')
    T.ok(not pcall(mkcommand, '$g? $r'), 'and a rest that may not be empty')
    T.ok(not pcall(mkcommand, '$r?'), 'only words are optional')
    ---@type boolean, any
    local ok, err = pcall(mkcommand, '$z?')
    T.ok(not ok and err:find('unknown spec type', 1, true), 'an unknown one is unknown: ' .. tostring(err))

    -- params continue a list already there
    local params = {'before', n = 1}
    T.ok(mkcommand('$g? $g?')('x', params), 'fits')
    T.eq(params, {'before', 'x', n = 3}, 'after it, counted')
end)

T.case('command specs tell what each part of a line being typed is', function()
    T.boot {}
    local mkcommand = T.require 'hub.lib.mkcommand'
    local function analyze(spec, args)
        local a = select(2, mkcommand(spec))(args)
        local words = {}
        for i, w in ipairs(a.words) do
            words[i] = {args:sub(w.lo, w.hi), w.ok}
        end
        return {words = words, ok = a.ok,
                leftover = a.leftover and args:sub(a.leftover.lo, a.leftover.hi)}
    end

    T.eq(analyze('$g $r', ''), {words = {}, ok = false}, 'nothing typed: every item missing')
    T.eq(analyze('$g $r', 'alice '), {words = {{'alice', true}}, ok = false},
        'a word, the text still missing')
    T.eq(analyze('$g $r', '  alice  hi there '), {words = {{'alice', true}, {'hi there ', true}}, ok = true},
        'the rest as typed, spaces and all')
    T.eq(analyze('$g $R', 'alice'), {words = {{'alice', true}}, ok = true},
        'an empty rest has no word')
    T.eq(analyze('$i $g', 'x y'), {words = {{'x', false}, {'y', true}}, ok = false},
        'a word that does not fit, and the next one after it')
    T.eq(analyze('$g', 'a b  c '), {words = {{'a', true}}, ok = false, leftover = 'b  c'},
        'what is left over, as one stretch without its trailing space')
    T.eq(analyze('add $g', 'del x'), {words = {{'del', false}, {'x', true}}, ok = false},
        'a literal that does not match')
    T.eq(analyze('$q $g', '"two words" x'), {words = {{'"two words"', true}, {'x', true}}, ok = true},
        'a quoted string, quotes included')
    T.eq(analyze('$q $g', '"still typing'), {words = {{'"still typing', false}}, ok = false},
        'an open quote runs to the end')
    T.eq(analyze('$q $g', '"a"b c'), {words = {{'"a"b', false}, {'c', true}}, ok = false},
        'a quote closed inside a word')
    T.eq(analyze('$q', 'bare'), {words = {{'bare', false}}, ok = false}, 'no quotes')

    local a = select(2, mkcommand('$g $i'))('a 7')
    T.eq(a.params, {'a', 7, n = 2}, 'the values, when it fits')
    T.eq(a.items, {{kind = 'g'}, {kind = 'i'}}, 'and the items, for what is missing')
    T.eq(select(2, mkcommand('$g $T'))('').items[2], {kind = 'T', rest = true, optional = true, text = true},
        'message text, marked so')
    T.eq(select(2, mkcommand('$r'))('').items[1], {kind = 'r', rest = true}, 'and the rest not')

    T.eq(analyze('$g $i?', 'a'), {words = {{'a', true}}, ok = true}, 'an optional word left out: no word')
    T.eq(analyze('$g $i?', 'a x'), {words = {{'a', true}, {'x', false}}, ok = false}, 'one given that does not fit')
    T.eq(select(2, mkcommand('$g?'))('').items[1], {kind = 'g', optional = true}, 'an optional word, marked so')
end)

T.case('a usage is the placeholders of its words', function()
    T.boot {}
    local usage = T.require 'hub.lib.usage'
    local function labels(text)
        local ps, err = usage.parse(text)
        if not ps then return err end
        local t = {}
        for i, p in ipairs(ps) do
            t[i] = (p.optional and '?' or '') .. p.label .. (p.repeats and '*' or '')
        end
        return t
    end
    T.eq(labels(nil), {}, 'no usage, no placeholders')
    T.eq(usage.parse '[@tags] command'[1].sign, '@', 'an optional word starting with a sign')
    T.eq(usage.parse "['pattern'] [x]"[1].sign, nil, 'not a quote')
    T.eq(usage.parse '@nick'[1].sign, nil, 'nor a required word')
    T.eq(labels 'target text', {'target', 'text'}, 'a word each')
    T.eq(labels 'nick [reason]', {'nick', '?reason'}, 'optional in brackets')
    T.eq(labels '[nick...]', {'?nick*'}, 'repeating')
    T.eq(labels '[modes [arg...]]', {'?modes', '?arg*'}, 'brackets around brackets')
    T.eq(labels '[a b] c', {'?a', '?b', 'c'}, 'brackets around words')
    T.eq(labels 'name address[/prefix]', {'name', 'address[/prefix]'}, 'brackets inside a word')
    T.eq(labels '[nick!]user@host [realname]', {'[nick!]user@host', '?realname'}, 'opening a word')
    T.eq(labels "[n] 'pattern'|filter [no]beep", {'?n', "'pattern'|filter", '[no]beep'}, 'and alone')
    T.eq(labels 'dashboard|chat|all', {'dashboard|chat|all'}, 'choices are one word')
    T.eq(labels '[[no]beep]', {'?[no]beep'}, 'optional, with brackets of its own')
    T.eq(usage.parse '[[no]beep] word'[1].sign, nil, 'a bracket is no sign')
    T.eq(usage.parse '[-full|-v4|nick]'[1].sign, nil, 'nor one that not every choice starts with')
    T.eq(usage.parse '[-a|-b] x'[1].sign, '-', 'but one that every choice does')
    T.ok(labels 'a [b' :find('unmatched [', 1, true), 'an open bracket')
    T.ok(labels 'a b]' :find('unmatched ]', 1, true), 'a stray close')
    T.ok(labels 'x[a b]y' :find('span a space', 1, true), 'a word with a space in its brackets')
end)

T.case('placeholders line up with a spec and follow what is typed', function()
    T.boot {}
    local mkcommand = T.require 'hub.lib.mkcommand'
    local usage = T.require 'hub.lib.usage'
    local function check(spec, text, dynamic)
        local _, analyze = mkcommand(spec)
        return usage.check(analyze('').items, assert(usage.parse(text)), dynamic)
    end
    T.eq(check('$g $r', 'target text'), nil, 'one each')
    T.eq(check('', nil), nil, 'none')
    T.eq(check('$r', '[@tags] command [arguments]'), nil, 'a rest takes several; a sign before required')
    T.eq(check('$R', '[modes [arg...]]'), nil, 'all optional')
    T.ok(check('$g', 'a b'):find 'more words', 'too many')
    T.ok(check('$g $g', 'a'):find 'fewer words', 'too few')
    T.ok(check('$R', nil):find 'nothing for the rest', 'a rest with none')
    T.ok(check('$g $R', 'nick reason'):find 'shown as required', 'an empty rest must look optional')
    T.ok(check('$g', '[nick]'):find 'shown as optional', 'and a word required')
    T.ok(check('add $g', 'del word'):find 'the word add', 'a literal as itself')
    T.ok(check('$R', '[nick...] [x]'):find 'repeating argument before', 'repeats last only')
    T.ok(check('$R', '[add] word'):find 'optional argument before a required', 'out of order')
    T.eq(check('$R', '[add] word', true), nil, 'unless the command places them itself')
    T.eq(check('$g $i?', 'nick [count]'), nil, 'an optional word shown optional')
    T.ok(check('$g $i?', 'nick count'):find 'an optional argument shown as required', 'not as required')
    T.eq(check('$g? $R', '[name] [text]'), nil, 'before a rest that may be empty')
    T.eq(usage.of_spec '$g $i? $R', 'word [number] [text]', 'a usage from a spec brackets it')

    local function pending(spec, text, args)
        local _, analyze = mkcommand(spec)
        local a = analyze(args)
        local slots = assert(usage.align(a.items, assert(usage.parse(text))))
        local t = {}
        for i, p in ipairs(usage.pending(slots, a, args)) do t[i] = p.label end
        return t
    end
    T.eq(pending('$g $r', 'target text', ''), {'target', 'text'}, 'nothing typed')
    T.eq(pending('$g $r', 'target text', 'bo'), {'text'}, 'a word being typed fills its place')
    T.eq(pending('$g? $i?', '[name] [port]', ''), {'name', 'port'}, 'optional words to come')
    T.eq(pending('$g? $i?', '[name] [port]', 'ca '), {'port'}, 'one typed')
    T.eq(pending('$g $r', 'target text', 'bob hi there'), {}, 'the text takes many words')
    T.eq(pending('$i $g', 'n word', 'x'), {'word'}, 'a word that does not fit still fills its place')
    T.eq(pending('$g', 'nick', 'a b'), {}, 'nothing past what is left over')
    T.eq(pending('$g $R', 'nick [reason]', 'bob'), {'reason'}, 'an empty rest')
    T.eq(pending('$R', '[nick...]', 'a b'), {'nick'}, 'a repeating one stays')
    T.eq(pending('$r', 'command [arguments]', 'PRIVMSG'), {'arguments'}, 'words in the rest')
    T.eq(pending('$r', 'command [arguments]', 'PRIVMSG #c :hi'), {}, 'the last takes the remainder')
    local quote = '[@tags] command [arguments]'
    T.eq(pending('$r', quote, ''), {'@tags', 'command', 'arguments'}, 'all, before any word')
    T.eq(pending('$r', quote, 'PRIVMSG '), {'arguments'}, 'a word without the sign passes it by')
    T.eq(pending('$r', quote, '@a=b '), {'command', 'arguments'}, 'one with the sign takes it')
    T.eq(pending('$r', quote, '@a=b PRIVMSG'), {'arguments'}, 'and the next word the next')
end)

T.case('every command usage lines up with its spec', function()
    T.boot {}
    local usage = T.require 'hub.lib.usage'
    local bad = {}
    for name, cmd in pairs(HUB.current.commands) do
        local placeholders, err = usage.parse(cmd.usage)
        local items = cmd.analyze('').items
        ---@diagnostic disable-next-line: param-type-mismatch
        err = err or usage.check(items, placeholders, cmd.shape ~= nil)
        if cmd.shape and not (items[#items] and items[#items].rest) then
            err = 'a shape for a spec without a rest of the line'
        end
        if err then bad[name] = err end
    end
    T.eq(bad, {}, 'usages')
    T.eq(T.log_lines 'commands', {}, 'none takes its placeholders from its spec')
end)

T.case('a failed oneOf alternative leaves later errors their own path', function()
    T.boot {}
    local schema = T.require 'hub.lib.schema'
    local s = {type = 'table', fields = {
        a = {oneOf = {{type = 'table', fields = {x = {type = 'string'}}}, {type = 'table'}}},
        z = {type = 'string'},
    }}
    local ok, err = pcall(schema.check, s, {a = {y = 1}, z = 3}, {'root'})
    ---@diagnostic disable-next-line: undefined-field
    T.ok(not ok and err:find('in root.z ', 1, true), err)
end)

T.case('prefilter strings take backslash escapes', function()
    T.boot {}
    local matchdsl = T.require 'hub.lib.matchdsl'.compile
    T.ok(matchdsl [[gecos 'it\'s']] {gecos = "it's"}, 'an escaped quote')
    T.ok(matchdsl [[gecos 'a\\']] {gecos = 'a\\'}, 'a value ending in a backslash')
    T.ok(not matchdsl [[gecos 'it\'s']] {gecos = "it\\'s"}, 'not the backslash itself')
    local text = [[it's a \ in \' here]]
    T.ok(matchdsl('gecos ' .. T.require 'hub.lib.matchdsl'.literal(text)) {gecos = text}, 'as literal writes one')
end)

T.case('prefilter queries: and binds tighter than or; not and parentheses', function()
    T.boot()
    local q = T.require 'hub.lib.matchdsl'.compile
    local function hits(query, entries)
        local p, names = q(query), {}
        for _, e in ipairs(entries) do
            if p(e) then table.insert(names, e.nick) end
        end
        return names
    end
    local entries = {
        {nick = 'a', user = 'u'}, {nick = 'b', user = 'u'}, {nick = 'b', user = 'v'}, {nick = 'c'},
    }
    T.eq(hits([[nick 'a' or nick 'b' and user 'u']], entries), {'a', 'b'}, 'a, or b with u')
    T.eq(hits([[(nick 'a' or nick 'b') and user 'u']], entries), {'a', 'b'}, 'grouped')
    T.eq(hits([[(nick 'a' or nick 'c') and not user 'u']], entries), {'c'}, 'not')
    T.eq(hits([[not not nick 'c']], entries), {'c'}, 'not of not')
    T.eq(hits([[nick 'a' or nick 'b' or nick 'c']], entries), {'a', 'b', 'b', 'c'}, 'a chain of or')
    T.eq(hits([[user '']], entries), {'c'}, 'a missing field is empty')
    T.eq(hits([[  ( nick   'a'or nick'b' )and user 'u'  ]], entries), {'a', 'b'}, 'spaces only separate')
end)

T.case('prefilter regexes are extended PCRE2, and I ignores case', function()
    T.boot()
    local q = T.require 'hub.lib.matchdsl'.compile
    if not pcall(require, 'rex_pcre2') then
        T.raises('got bad regex (regular expressions need rex_pcre2) expected a pattern', q, 'gecos |x|')
        return
    end
    T.ok(q [[gecos |^bot \d+$|]] {gecos = 'bot42'}, 'extended: a space in the pattern is ignored')
    T.ok(not q [[gecos |^bot \d+$|]] {gecos = 'bot 42'}, 'so it matches no space')
    T.ok(not q [[gecos |^bot\ \d+$|]] {gecos = 'BOT 42'}, 'case counts')
    T.ok(q [[gecos |^bot\ \d+$|I]] {gecos = 'BOT 42'}, 'unless I')
    T.ok(q [[ip |^192\.0\.2\.| and not host |example|]] {ip = '192.0.2.7', host = 'h.test'}, 'in a query')
end)

T.case('prefilter ip takes an address range', function()
    T.boot()
    local q = T.require 'hub.lib.matchdsl'.compile
    T.ok(q 'ip 192.0.2.0/24' {ip = '192.0.2.7'}, 'in it')
    T.ok(not q 'ip 192.0.2.0/24' {ip = '192.0.3.7'}, 'not in it')
    T.ok(q 'ip 192.0.2.128/25' {ip = '192.0.2.200'}, 'a prefix that ends inside a byte')
    T.ok(not q 'ip 192.0.2.128/25' {ip = '192.0.2.100'}, 'and outside it')
    T.ok(q "ip 2001:db8::/32 and nick 'x'" {ip = '2001:db8::1', nick = 'x'}, 'a range before a word')
    T.ok(q 'ip 2001:db8::/32' {ip = '2001:db8::1'}, 'IPv6')
    T.ok(not q 'ip 2001:db8::/32' {ip = '192.0.2.7'}, 'not across families')
    T.ok(not q 'ip 192.0.2.0/24' {ip = 'not an address'}, 'no address')
    T.ok(not q 'ip 192.0.2.0/24' {}, 'none')
    T.ok(q "ip 192.0.2.0/24 and not account '*'" {ip = '192.0.2.1', account = 'a'}, 'in a query')
    T.raises('got prefix too long: 192.0.2.0/33 expected a pattern', q, 'ip 192.0.2.0/33')
    T.raises('got `192.0.2.0/24` expected a pattern', q, 'nick 192.0.2.0/24')
end)

T.case('a prefilter query that does not parse says what it expected', function()
    T.boot()
    local q = T.require 'hub.lib.matchdsl'.compile
    T.raises('got `end-of-input` expected a pattern', q, 'nick')
    T.raises('got `end-of-input` expected a pattern', q, '   ')
    T.raises('got bogus expected a pattern', q, [[bogus 'x']])
    T.raises('got `end-of-input` expected `)`', q, [[(nick 'a']])
    T.raises('got nick expected `end-of-input`', q, [[nick 'a' nick 'b']])
    T.raises('got bad regex (', q, 'nick |(|')
    T.raises('got `)` expected `end-of-input`', q, [[nick 'a' )]])
    T.raises('got `)` expected a pattern', q, '()')
    T.raises('got `#` expected a pattern', q, [[# nick 'a']])
    T.raises('got `string` expected `end-of-input`', q, [[nick 'a' 'b']])
end)

T.case('ratelimit allows a burst, then one line per interval', function()
    T.boot {}
    local ratelimit = T.require 'hub.lib.ratelimit'
    local burst, interval = 3, 2
    local t, now = 0, 100
    local waits = {}
    for _ = 1, 4 do
        table.insert(waits, ratelimit.wait(t, now, burst, interval))
        t = ratelimit.take(t, now, interval)
    end
    T.eq(waits, {0, 0, 0, 2}, 'three at once, the fourth waits an interval')
    T.eq(ratelimit.wait(t, now + 2, burst, interval), 2, 'the fifth an interval later')
    T.eq(ratelimit.wait(t, now + 4, burst, interval), 0, 'and may go then')
    T.eq(ratelimit.take(t, now + 100, interval), now + 102, 'idle time refills the burst, no further')
end)

T.case('a key map runs the binding of a key, unless its when declines', function()
    T.boot {}
    local bindings = T.require 'hub.lib.bindings'
    local got = {}
    local open = true
    local map = {
        {key = 'a', help = 'one key', run = function(ctx, key) table.insert(got, {ctx, key}) end},
        {key = {'f1', 'f2'}, label = 'F1..F2', help = 'two keys', run = function(_, key) table.insert(got, key) end},
        {key = 'b', help = 'when open', when = function() return open end, run = function() table.insert(got, 'b') end},
        {label = 'x-z', help = 'what keypress takes'},
    }
    local ctx = {}
    T.eq(bindings.press(map, ctx, 'a'), true, 'a bound key')
    T.eq(got[1][1], ctx, 'gets the context')
    T.eq(got[1][2], 'a', 'and the key')
    T.eq(bindings.press(map, nil, 'f2'), true, 'one of several keys')
    T.eq(got[2], 'f2', 'by name')
    T.eq(bindings.press(map, nil, 'x'), false, 'a described key is not bound')
    T.eq(bindings.press(map, nil, 'b'), true, 'when allows')
    open = false
    T.eq(bindings.press(map, nil, 'b'), false, 'when declines: the key passes on')
    T.eq(#got, 3, 'and nothing ran')
    T.eq(bindings.press(nil, nil, 'a'), false, 'no map')

    -- keys first, then keypress
    local record = {keys = map, keypress = function(_, key) return key == 'x' end}
    T.eq(bindings.offer(record, nil, 'a'), true, 'a key')
    T.eq(bindings.offer(record, nil, 'x'), true, 'keypress')
    T.eq(bindings.offer(record, nil, 'y'), false, 'neither')
    T.eq(bindings.offer({}, nil, 'a'), false, 'a record without keys')
end)

T.case('a key map that is not well formed says where', function()
    T.boot {}
    local bindings = T.require 'hub.lib.bindings'
    local run = function() end
    for _, case in ipairs {
        {'not a list', 'keys must be a list of bindings, not string'},
        {{'a'}, 'key binding 1 is not a table'},
        {{{key = 'a', run = run}}, 'key binding 1 has no help'},
        {{{key = 'a', help = '', run = run}}, 'key binding 1 has no help'},
        {{{key = 'a', help = 'h'}}, 'key binding 1 has no run: it describes keypress with a label and no key'},
        {{{help = 'h', run = run}}, 'key binding 1 has no key'},
        {{{key = {}, help = 'h', run = run}}, 'key binding 1 has no key'},
        {{{key = 'a', help = 'h', run = 'no'}}, 'key binding 1: run is not a function'},
        {{{key = {1}, help = 'h', run = run}}, 'key binding 1: a key is not a string'},
        {{{key = 'a', label = 1, help = 'h', run = run}}, 'key binding 1: label is not a string'},
        {{{key = 'a', help = 'h', run = run, when = true}}, 'key binding 1: when is not a function'},
        {{{key = 'a', help = 'h', run = run}, {key = {'b', 'a'}, help = 'h', run = run}}, 'key binding 2: a is bound twice'},
    } do
        local ok, err = pcall(bindings.index, case[1])
        T.eq(ok, false, case[2])
        T.eq(err, case[2])
    end
end)

T.case('sorted walks any keys in order, numbers and strings mixed', function()
    T.boot {}
    local sorted = T.require 'hub.lib.sorted'
    local t = {b = 'b', a = 'a', [2] = 'two', [1.5] = 'one and a half', [-1] = 'minus one',
        [true] = 'yes', [false] = 'no', [10] = 'ten'}
    local seen = {}
    for k, v in sorted.pairs(t) do seen[#seen + 1] = {k, v} end
    T.eq(seen, {
        {-1, 'minus one'}, {1.5, 'one and a half'}, {2, 'two'}, {10, 'ten'},
        {'a', 'a'}, {'b', 'b'}, {false, 'no'}, {true, 'yes'},
    }, 'numbers, strings, then false and true')
    T.eq(sorted.keys {c = 1, a = 2, b = 3}, {'a', 'b', 'c'}, 'keys')
    T.eq(sorted.keys {}, {}, 'none')

    -- other keys come last, each type together, and never raise
    local f, u = function() end, {}
    local keys = sorted.keys {[u] = 1, [f] = 2, x = 3, [1] = 4}
    T.eq({keys[1], keys[2], keys[3], keys[4]}, {1, 'x', f, u}, 'function, then table')
end)

T.case('luadata reads back what it writes, floats and integers apart', function()
    T.boot {}
    local luadata = T.require 'hub.lib.luadata'
    -- T.eq takes 1 and 1.0 as equal, so number kinds are compared too
    local function same(a, b)
        if type(a) ~= 'table' or type(b) ~= 'table' then
            return a == b and math.type(a) == math.type(b)
                and not (a == 0 and math.type(a) == 'float' and 1/a ~= 1/b)
        end
        for k, v in pairs(a) do if not same(v, b[k]) then return false end end
        for k in pairs(b) do if a[k] == nil then return false end end
        return true
    end
    local value = {
        1.0, 0.1 + 0.2, -0.0, 1e300, 5e-324, 2^53,
        math.maxinteger, math.mininteger, 0, -7,
        '', '\nlead', 'a]]b', 'x\0y\r\n\tz', 'é',
        true, false,
        {}, {{}}, {1, 2, {nested = 'yes'}},
        ['two words'] = 1, ['end'] = 2, global = 3, _ok = 4,
        [1.5] = 'float key', [100] = 'past the sequence', [-1] = 'negative',
        [true] = 'yes', [false] = 'no',
        n = {[1] = 'a', [3] = 'gap'},
    }
    local text = luadata.write(value)
    local back, err = luadata.read(text, 'test')
    T.eq(err, nil, 'reads')
    ---@cast back -nil
    T.ok(same(back, value), 'same value: ' .. text)
    T.eq(luadata.write(back), text, 'same text again')
    T.eq(luadata.write {b = 1, a = {2.5}, [2] = true, [1] = 'x'},
        '{\n    "x",\n    true,\n    a = {\n        2.5,\n    },\n    b = 1,\n}\n', 'layout')
    T.eq(luadata.write {}, '{}\n', 'empty')
end)

T.case('luadata takes only plain data, and reads only values', function()
    T.boot {}
    local luadata = T.require 'hub.lib.luadata'
    T.eq(luadata.problem {a = {1, 'x', true}}, nil, 'plain')
    T.eq(luadata.problem {x = 0/0}, 'a number that is not finite at value.x', 'nan')
    T.eq(luadata.problem {x = {y = math.huge}}, 'a number that is not finite at value.x.y', 'inf')
    T.eq(luadata.problem {f = print}, 'a function at value.f', 'function')
    T.eq(luadata.problem {[{}] = 1}, 'a table at value (key)', 'table key')
    local loop = {}
    loop.me = loop
    T.eq(luadata.problem(loop), 'a table inside itself at value.me', 'cycle')
    local shared = {1}
    T.eq(luadata.problem {shared, shared}, nil, 'a table twice is not a cycle')

    local function fails(text, what)
        local value, err = luadata.read(text, 'f.dat')
        T.eq(value, nil, what)
        T.ok(err and err:find('^f%.dat:'), what .. ': ' .. tostring(err))
    end
    fails('{x = 1', 'cut short')
    fails('{x = os.exit()}', 'no globals')
    fails('{x = 1} os = 2', 'trailing code')
    fails('{f = function() end}', 'a function')
    T.eq(luadata.read('{x = 1}\n', 'f.dat'), {x = 1}, 'a value')
end)

T.case('a diff gives every line, marked, the fewest changed', function()
    T.boot {}
    local diff = T.require 'hub.lib.diff'
    local function marks(a, b, max)
        local out = {}
        for _, e in ipairs(diff.lines(a, b, max)) do out[#out + 1] = e[1] .. e[2] end
        return out
    end
    T.eq(marks({}, {}), {}, 'nothing')
    T.eq(marks({'a', 'b'}, {'a', 'b'}), {' a', ' b'}, 'alike')
    T.eq(marks({}, {'a'}), {'+a'}, 'all added')
    T.eq(marks({'a'}, {}), {'-a'}, 'all removed')
    T.eq(marks({'a', 'b', 'c'}, {'a', 'x', 'c'}), {' a', '-b', '+x', ' c'}, 'what went before what came')
    T.eq(marks({'x', 'a', 'y'}, {'p', 'a', 'q'}), {'-x', '+p', ' a', '-y', '+q'}, 'each run on its own')
    T.eq(marks({'a', 'b', 'c', 'd'}, {'a', 'x', 'y', 'd'}, 1), {' a', '-b', '-c', '+x', '+y', ' d'},
        'past the limit: the middle whole')

    -- against the length of the longest common subsequence, by its table
    local function lcs(a, b)
        local t = {}
        for i = 0, #a do t[i] = {[0] = 0} end
        for j = 1, #b do t[0][j] = 0 end
        for i = 1, #a do
            for j = 1, #b do
                t[i][j] = a[i] == b[j] and t[i - 1][j - 1] + 1 or math.max(t[i - 1][j], t[i][j - 1])
            end
        end
        return t[#a][#b]
    end
    math.randomseed(7)
    for round = 1, 500 do
        local a, b = {}, {}
        for _ = 1, math.random(0, 12) do a[#a + 1] = string.char(96 + math.random(3)) end
        for _ = 1, math.random(0, 12) do b[#b + 1] = string.char(96 + math.random(3)) end
        local got = diff.lines(a, b)
        local from, to, changes = {}, {}, 0
        for k, e in ipairs(got) do
            if e[1] ~= '+' then from[#from + 1] = e[2] end
            if e[1] ~= '-' then to[#to + 1] = e[2] end
            if e[1] ~= ' ' then changes = changes + 1 end
            if e[1] == '-' and k > 1 then
                T.ok(got[k - 1][1] ~= '+', 'round ' .. round .. ': removed before added')
            end
        end
        T.eq(from, a, 'round ' .. round .. ': the old lines')
        T.eq(to, b, 'round ' .. round .. ': the new lines')
        T.eq(changes, #a + #b - 2 * lcs(a, b), 'round ' .. round .. ': the fewest changes')
    end
end)

T.case("an escape's letter doesn't make a pattern case-sensitive", function()
    T.boot()
    local matching = T.require 'hub.lib.matching'
    local escape = matching.kind == 'pcre2' and '\\' or '%'
    T.eq(matching.safematch('BOB SMITH', 'bob' .. escape .. 's' .. escape .. 'S'), true, 'nor is one')
    T.eq(matching.safematch('BOB SMITH', 'Bob' .. escape .. 's' .. escape .. 'S'), false, 'a capital beside one is')
    T.eq(matching.safematch('BOB', escape .. '.?bob'), true, 'nor an escaped point')
    if matching.kind ~= 'pcre2' then
        T.eq({matching.safematch('BOB', '^%U+$'), matching.safematch('bob', '^%U+$')}, {false, true}, 'but %U is about case')
    end
end)

T.case('a Lua pattern may repeat at most two items', function()
    T.boot()
    local check = T.require 'hub.lib.luapattern'.check
    local function repeats(pattern) return select(2, check(pattern)) end
    T.eq({repeats 'abc', repeats 'a*b?c+', repeats '[]*+]-x', repeats '%f[%w*]a*', repeats '%b**'}, {0, 2, 1, 1, 0},
        'counting *, + and - after an item')
    T.eq(repeats '(a)*b', 0, 'not after a capture, where Lua takes them as text')
end)

T.run()
