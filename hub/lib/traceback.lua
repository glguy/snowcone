-- Error handler for xpcall: a traceback for errors from code (those with
-- a source position), just the message for errors raised for the user
-- with level 0, such as configuration and usage errors, and bad input
-- from a server. An error that already has its traceback, raised again,
-- keeps it alone; a value other than a string, such as a failure
-- (lib/fail), is returned as it is.
--
-- Given a coroutine, the traceback is of that coroutine, for an error
-- that coroutine.resume returned.

local positioned <const> = require 'hub.lib.positioned'

---@param err any
---@param co thread|nil
---@return any
return function(err, co)
    if type(err) == 'string' and (not positioned(err) or err:find('\nstack traceback:\n', 1, true)) then
        return err
    end
    if co then
        return debug.traceback(co, err)
    end
    return debug.traceback(err, 2)
end
