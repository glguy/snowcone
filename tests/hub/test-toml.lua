-- Writing TOML back out: mytoml.parse_toml's layout mode and
-- mytoml.format_toml.
--
-- Run with:  snowcone tests/hub/test-toml.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')

local function layout(text)
    return assert(mytoml.parse_toml(text, {layout = true}))
end

local function format(value)
    return assert(mytoml.format_toml(value))
end

-- A file using what configuration files use: comments, dotted keys,
-- headers made only by their subtables, arrays of tables, inline tables,
-- and the string and integer styles
local sample <const> = [==[
# top of the file

[ui]
profile = 'chat'   # trailing
# about theme
theme = "modern"

[plugins.custom.liveness]
username = 'u'

[[networks]]
id = 'libera'
socket.host = 'irc.libera.chat'
socket.port = 0x1A0B
identity = {nick = 'me', bot = false}
quit_message = """
bye"""

[[networks.watches]]
pattern = 'a'
color = 'red'
]==]

T.case('a file read with its layout writes back as it was', function()
    local out = format(layout(sample))
    -- the trailing comment moves above its line; nothing else changes
    local expected = sample:gsub("profile = 'chat'   # trailing\n", "# trailing\nprofile = 'chat'\n")
    T.eq(out, expected, 'the same text')
    T.eq(mytoml.parse_toml(out), mytoml.parse_toml(sample), 'the same values')
end)

T.case('a float with an exponent writes back the same, save after save', function()
    for _, text in ipairs {'f = 1e-07\n', 'f = 2.5e+00\n', 'f = -1.25e+10\n', 'f = 3.000e-05\n'} do
        local out = format(layout(text))
        T.eq(out, text, 'once: ' .. text)
        T.eq(format(layout(out)), text, 'twice: ' .. text)
    end
end)

T.case('a changed value keeps its comments and style', function()
    local t = layout(sample)
    t.ui.profile = 'all'
    t.networks[1].socket.port = 6697
    local out = format(t)
    T.ok(out:find("# trailing\nprofile = 'all'\n", 1, true), out)
    -- a number's format is for the number it was written for
    T.ok(out:find('socket.port = 6697\n', 1, true), out)
end)

T.case("a changed string that its quotes can't hold takes basic quotes", function()
    local function written(text, value)
        local t = layout(text)
        t.s = value
        local out = format(t)
        T.eq(mytoml.parse_toml(out).s, value, 'reads back: ' .. out)
        return out
    end
    T.eq(written("s = 'abc'\n", 'xyz'), "s = 'xyz'\n", 'literal kept when it can be')
    T.eq(written("s = 'abc'\n", "it's"), 's = "it\'s"\n', 'its own quote')
    T.ok(written("s = 'abc'\n", 'a\tb\1'):find('^s = "'), 'a control character')
    T.ok(written("s = 'abc'\n", 'two\nlines'):find('^s = "'), 'a line break')
    T.ok(written("s = '''\nabc'''\n", "x ''' y"):find('"""', 1, true), "multiline: its own quotes")
    T.ok(written("s = '''\nabc'''\n", 'a\r\nb'):find('"""\na\\r\nb"""', 1, true), 'multiline: CR LF')
    written("s = '''\nabc'''\n", '\nstarts with a break')
    written('s = """abc"""\n', '\nstarts with a break')
end)

T.case('a changed number takes the default format', function()
    local t = layout 'f = 0.5\ng = 1.5\nn = 1_000_000\nh = 0xff\nk = 0xff\n'
    t.f = 0.123456789012345
    t.g = 123456789.123
    t.n = 5
    t.h = -1
    local out = format(t)
    T.eq(mytoml.parse_toml(out), {f = 0.123456789012345, g = 123456789.123, n = 5, h = -1, k = 255}, out)
    T.ok(out:find('k = 0x[fF][fF]\n'), 'an unchanged one keeps its own: ' .. out)
end)

T.case('a new float is written without an exponent while it has few digits', function()
    T.eq(format {f = 100.0}, 'f = 100.0\n')
    T.eq(format {f = 3600.0}, 'f = 3600.0\n')
    T.eq(format {f = 1500.25}, 'f = 1500.25\n')
    T.eq(format {f = 1e15}, 'f = 1000000000000000.0\n')
    T.eq(format {f = 0.5}, 'f = 0.5\n')
    T.eq(format {f = 1e-07}, 'f = 1e-07\n', 'a small one keeps its exponent')
    T.eq(format {f = 1e16}, 'f = 1e+16\n', 'so does a large one')
    T.eq(format {f = 1/0}, 'f = inf\n')
end)

T.case('a table made only by its subtables gets a header for an inline subtable', function()
    local t = layout '[a.b]\nx = 1\n[c]\ny = {z = 1}\n'
    t.a.y = t.c.y
    t.c.y = nil
    local out = format(t)
    T.eq(mytoml.parse_toml(out).a, {b = {x = 1}, y = {z = 1}}, out)
end)

T.case('a value of another type takes the default style', function()
    local t = layout(sample)
    t.ui.profile = 3
    T.ok(format(t):find('# trailing\nprofile = 3\n', 1, true), 'the comment stays')
end)

T.case('removed keys go, and new ones follow the file\'s', function()
    local t = layout(sample)
    t.ui.theme = nil
    t.ui.separators = 'plain'
    t.ui.a = true
    local out = format(t)
    T.ok(not out:find('theme', 1, true), out)
    T.ok(not out:find('about theme', 1, true), 'its comment goes with it')
    T.ok(out:find("profile = 'chat'\na = true\nseparators = \"plain\"\n", 1, true), out)
end)

T.case('new tables and arrays of tables', function()
    local t = layout(sample)
    local watches = t.networks[1].watches
    watches[1].active = false
    table.insert(watches, {pattern = 'b'})
    t.networks[1].buffers = {{name = '#x'}}
    local out = format(t)
    T.ok(out:find("color = 'red'\nactive = false\n\n[[networks.watches]]\npattern = \"b\"\n", 1, true), out)
    T.ok(out:find('[[networks.buffers]]\nname = "#x"\n', 1, true), out)
end)

T.case('a new table writes its keys in the order it is given', function()
    T.boot()
    local toml_layout = T.require 'hub.lib.toml_layout'
    local t = layout(sample)
    table.insert(t.networks[1].watches, toml_layout.table({beep = true, pattern = 'b'}, {'pattern', 'beep'}))
    T.ok(format(t):find('pattern = "b"\nbeep = true\n', 1, true), 'pattern first')
end)

T.case('a table made only by its subtables gets a header for its own key', function()
    local t = layout(sample)
    t.plugins.custom.flag = true
    T.ok(format(t):find('[plugins.custom]\nflag = true\n\n[plugins.custom.liveness]\n', 1, true), format(t))
end)

T.case('plain tables: {} and lists are arrays, the rest tables', function()
    T.eq(format {a = {}, b = {1, 2}, c = {x = 1}}, 'a = []\nb = [1, 2]\n\n[c]\nx = 1\n', 'by their keys')
end)

T.case('an empty table at the top level is an empty document, not an array', function()
    T.eq(format {}, '', 'nothing written')
    T.eq(next(assert(mytoml.parse_toml(format {}))), nil, 'reads back empty')
end)

T.case('an empty table given keys is what its keys say, whatever it was read as', function()
    local t = layout 'e = []\nf = {}\n'
    t.e.k = 1
    t.f[1] = 2
    T.eq(format(t), 'f = [2]\n\n[e]\nk = 1\n', '[] a table, {} an array')
    T.eq(format(layout 'e = []\nf = {}\n'), 'e = []\nf = {}\n', 'empty, each as it was')
end)

T.case('a table in place of a value keeps its comments, and a value kept ones in place of a table', function()
    local t = layout '[r]\n# above\npw = "x"\nk = 1\n'
    t.r.pw = {command = 'p'}
    T.eq(format(t), '[r]\nk = 1\n\n# above\n[r.pw]\ncommand = "p"\n', 'a table')

    -- a table's comments are its own: toml_layout keeps them for its key
    T.boot()
    t = layout '# above\n[pw]\ncommand = "p"\n'
    T.require 'hub.lib.toml_layout'.keep_comments(t, 'pw')
    t.pw = 'x'
    T.eq(format(t), '# above\npw = "x"\n', 'a value')
end)

T.case('a [header] with only headers under it, and no comment, is left out', function()
    local t = layout '[a]\n[a.b]\nx = 1\n\n# kept\n[c]\n[c.d]\ny = 1\n'
    T.eq(format(t), '[a.b]\nx = 1\n\n# kept\n[c]\n[c.d]\ny = 1\n', 'the bare one goes')
    t = layout 'x = 1\n'
    t.p = {c = {f = {a = 1}}}
    T.eq(format(t), 'x = 1\n\n[p.c.f]\na = 1\n', 'new tables on the way to a key')
    t = layout '[[n]]\nid = 1\n'
    t.n[2] = {s = {a = 1}}
    T.ok(format(t):find('[[n]]\n[n.s]\na = 1\n', 1, true), "an array's table keeps its [[header]]: " .. format(t))
end)

T.case('a [[list]] with no tables left is written as []', function()
    -- alone under its table, and beside a key
    for _, case in ipairs {
        {'[[a.b]]\nx = 1\n', '[a]\nb = []\n'},
        {'[a]\ny = 1\n\n[[a.b]]\nx = 1\n', '[a]\ny = 1\nb = []\n'},
    } do
        local t = layout(case[1])
        table.remove(t.a.b)
        T.eq(format(t), case[2], case[1])
    end
end)

T.case('what TOML can\'t hold is refused, naming where it is', function()
    local function refused(value, needle)
        local out, err = mytoml.format_toml(value)
        T.eq(out, nil, needle)
        T.ok(err and err:find(needle, 1, true), tostring(err))
    end
    refused({a = {b = print}}, "a.b: function values can't be written")
    refused({a = {1, x = 2}}, "a: an array has keys that aren't 1 to its length")
    refused({a = {[1] = 1, [3] = 3}}, 'a: an array has')
    refused({[1.5] = 1, b = 2}, "a table has a key that isn't a string")
    refused({1, 2}, 'the top level must be a table')
    refused({a = {b = 'x\xffy'}}, "a.b: a string isn't UTF-8, as TOML requires")
    refused({a = {'\xc0\x80'}}, "a.1: a string isn't UTF-8") -- overlong NUL
    refused({a = {['\xed\xa0\x80'] = 1}}, "a: a key isn't UTF-8, as TOML requires") -- a surrogate
    refused({['a.b'] = print}, '"a.b": function values') -- not a.b
    refused({a = {['x y'] = {[''] = print}}}, 'a."x y"."": function values')
    refused({['q"\\\n'] = print}, [["q\"\\\u000A": function values]])
    local deep = {}
    local t = deep
    for _ = 1, 200 do t.x = {}; t = t.x end
    refused(deep, 'nested too deeply')
end)

T.run()
