-- Runs an example of the handbook's page on ncurses on a terminal, for
-- tests-terminal: HANDBOOK_EXAMPLE is its number on the page. After any but
-- the first, which is a whole program, any key ends it.

local here = arg[0]:match '^(.*)/[^/]*$' or '.'
local handbook = dofile(here .. '/../handbook.lua')

local examples = handbook.read 'libraries/ncurses.adoc'.lua
local number = math.tointeger(tonumber(os.getenv 'HANDBOOK_EXAMPLE'))
local example = assert(examples[number], 'no such example')

if number > 1 then
    snowcone.setmodule(function(event)
        if event == 'on_key' then snowcone.shutdown() end
    end)
    snowcone.start_ui()
end
handbook.load({example}, _G)()
