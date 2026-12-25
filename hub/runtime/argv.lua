-- hub's arguments, as the process got them: --config=PATH, key.path=value
-- overrides and --help. (The line typed in the UI is ui/cmdline.lua's.)
--
-- init.lua loads this file with loadfile, before the terminal is taken, so
-- it requires nothing. config.lua reads the configuration's part from it.

local M = {}

M.usage = [[
Usage: snowcone [--config=PATH] [key.path=value ...]
       snowcone FILE.lua [ARG ...]

Runs the multi-network IRC client, or with FILE.lua that Lua program.

  --config=PATH     read PATH instead of ~/.config/snowcone/hub.toml
  key.path=value    override a setting for this run, e.g. ui.profile=chat
  -h, --help        show this help and exit

Settings are described in the handbook, in docs/ in the snowcone source;
snowcone(1) covers the keys and commands to start with.
]]

---@class hub.CommandLine
---@field config string|nil the file named by --config
---@field help boolean
---@field overrides string[] key.path=value, in order

--- Read hub's arguments, from 1. A usage error is raised at level 0 and
--- names the argument at fault.
---@param args string[]
---@return hub.CommandLine
function M.parse(args)
    local result = {help = false, overrides = {}}
    local i = 1
    while args[i] ~= nil do
        local a = args[i]
        if a == '-h' or a == '--help' then
            result.help = true
        elseif a == '--config' then
            i = i + 1
            result.config = args[i]
            if result.config == nil then
                error('--config needs a file: --config=PATH', 0)
            end
        elseif a:find '^%-%-config=' then
            result.config = a:sub(#'--config=' + 1)
        elseif a:find '^%-' then
            error('unknown option: ' .. a, 0)
        elseif a:find '^[^=]+=' then
            table.insert(result.overrides, a)
        else
            error('unexpected argument: ' .. a .. ' (settings are given as key.path=value)', 0)
        end
        if result.config == '' then
            error('--config needs a file: --config=PATH', 0)
        end
        i = i + 1
    end
    return result
end

return M
