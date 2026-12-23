-- Write the expected parse of a server-notice fixture, as hub's own
-- Solanum parser reads it.
--
--   snowcone tests/hub/tools/expect-snotes.lua FIXTURE.log FIXTURE.expected.lua
--
-- The result is a list with one entry per line: the parsed notice, or
-- false for a line that is not a notice the parser knows. It says what the
-- parser does, right or wrong, so read the diff it makes: each entry that
-- changes must be one meant to, and right by the notice's text.

local pretty = require 'pl.pretty'

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local root = here .. '/../../..'
package.path = root .. '/?.lua;' .. root .. '/?/init.lua;' .. package.path

local irc_model = require 'hub.net.irc'
local ircd      = require 'hub.net.ircd'
local snote     = require 'hub.net.snote'

local fixture, out_name = arg[1], arg[2]
assert(fixture and out_name, 'usage: expect-snotes.lua FIXTURE.log OUT.expected.lua')

-- The network the fixtures are from, as the parser looks it up; our nick
-- in them is me
local irc = irc_model.new()
irc.nick = 'me'
HUB = {state = {nets = {test = {cfg = {ircd = ircd.SOLANUM}, irc = irc}}}}

local expected = {}
for line in io.lines(fixture) do
    if line ~= '' and line:sub(1, 1) ~= '#' then
        local msg = assert(snowcone.parse_irc(line), line)
        local notice = snote.parse('test', msg --[[@as hub.Message]])
        if notice then
            notice.time = msg.tags.time and msg.tags.time:match 'T(%d%d:%d%d:%d%d)'
        end
        table.insert(expected, notice or false)
    end
end

local out = assert(io.open(out_name, 'w'))
out:write('-- Written by tests/hub/tools/expect-snotes.lua: the parse of each line of the\n')
out:write('-- fixture, false for a line that is not a notice the parser knows\n')
out:write('return ', pretty.write(expected), '\n')
out:close()
print('entries', #expected)
