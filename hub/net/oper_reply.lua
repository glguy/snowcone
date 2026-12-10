-- The answer to an OPER or CHALLENGE line, from a network task: the first
-- reply among the given commands, past NOTICEs that don't concern it, or
-- the server NOTICE saying the attempt failed (net/ircd.lua).

local ircd <const> = require 'hub.net.ircd'

--- Send a request and wait for its answer. commands should include
--- NOTICE, for the failures that come as one.
---@param t hub.Task
---@param category string what to log a failure under
---@param commands (string|integer)[] the replies to wait for
---@param ... any the command and its arguments, as t:request takes them
---@return hub.Message|nil # the answer, or nil for none in time
---@return boolean|nil # true after logging a failure a NOTICE gave
return function(t, category, commands, ...)
    for reply in t:request(commands, 30000, ...) do
        local failure <const> = ircd.oper_failure(t.net, reply)
        if failure then
            t:log(category, '%s', failure)
            return nil, true
        elseif reply.command ~= 'NOTICE' then
            return reply
        end
    end
end
