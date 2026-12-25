-- myhunspell, when snowcone is built with hunspell: the files open takes,
-- and that a dictionary is safe to use wrongly.
-- Run with:  snowcone tests/test-hunspell.lua

if not myhunspell then
    print 'snowcone was built without hunspell; skipping'
    os.exit(77)
end

local function raises(pattern, f, ...)
    local ok, err = pcall(f, ...)
    assert(not ok, 'expected an error: ' .. pattern)
    assert(tostring(err):find(pattern, 1, true), err)
end

local here = arg[0]:match '^(.*)/[^/]*$' or '.'
local base = here .. '/../docs/gen/spell/en'
local aff, dic = base .. '.aff', base .. '.dic'

raises(here .. '/none.aff: No such file', myhunspell.open, here .. '/none.aff', dic)
raises(here .. '/none.dic: No such file', myhunspell.open, aff, here .. '/none.dic')
raises(here .. ': not a regular file', myhunspell.open, here, dic)
raises(here .. ': not a regular file', myhunspell.open, aff, here)
raises(aff .. ': not a hunspell dictionary', myhunspell.open, aff, aff)
raises('contains a NUL byte', myhunspell.open, aff .. '\0x', dic)

local dictionary = myhunspell.open(aff, dic)
raises('contains a NUL byte', dictionary.spell, dictionary, 'word\0x')
assert(not dictionary:spell 'snowcone')
dictionary:add 'snowcone'
assert(dictionary:spell 'snowcone')

-- closing twice is fine; a closed dictionary raises instead of crashing
dictionary:close()
dictionary:close()
raises('dictionary is closed', dictionary.spell, dictionary, 'word')

print 'ok'
