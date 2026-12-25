-- Text in UTF-8 under a UTF-8 locale (lib.lua sets one, as the UI does).
-- On macOS its character classes and case take in bytes past ASCII: %s
-- matches the last byte of à, %u and lower() the first of é, and %w both
-- bytes of ê, so patterns over text name the ASCII they mean.
--
-- Run with:  snowcone tests/hub/test-locale.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua')
local V = dofile(here .. '/viewlib.lua')(T, here)
local key, type_text, fake_ncurses = V.key, V.type_text, V.fake_ncurses

T.case('C-r finds a line with other than ASCII before the match', function()
    V.boot()
    local control = T.require 'hub.ui.control'
    local editor = T.require 'hub.ui.editor'
    key('/')
    type_text 'eval "Été café time"'
    key('enter')
    key('/')
    key('C-r')
    type_text 'time'
    key('enter')
    T.eq(editor.content(control.editor()), 'eval "Été café time"', 'found')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('a pattern with é and no capitals ignores case', function()
    T.boot()
    local matching = T.require 'hub.lib.matching'
    T.eq({matching.safematch('Café', 'café'), matching.safematch('café', 'Café')}, {true, false}, 'as without é')
end)

T.case('text wraps and splits only at spaces', function()
    V.boot()
    local win = V.ncurses.newpad(5, 40)
    T.require 'hub.ui.fields'.wrap(win, 'voilà la', 0, 40)
    T.eq(fake_ncurses.row(win, 0):match '^(.-) *$', 'voilà la', 'wrapped')
    T.eq(T.require 'hub.lib.complete'.words_before 'voilà la', 2, 'words of a command line')
end)

T.case('a channel key sent by /raw is kept for the channel named', function()
    V.boot()
    T.command 'raw JOIN #voilà sekrit'
    T.eq(T.require 'hub.net.intent'.of(HUB.state.nets.test).keys, {['#voilà'] = 'sekrit'}, 'the whole name')
end)

T.case('saved data with a key past ASCII reads back', function()
    T.boot()
    local luadata = T.require 'hub.lib.luadata'
    local value = {['ê'] = 1, ['é'] = 2, plain = 3}
    T.eq(luadata.read(luadata.write(value), 'test'), value, 'read back')
end)

T.run()
