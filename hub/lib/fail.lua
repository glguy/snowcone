-- Failures: what a command raises when it can't do what the user asked,
-- such as act on a name that doesn't exist. Unlike an error, a failure
-- is no fault in the code: the command runner shows it as one line, with
-- no traceback, and doesn't count it as an error.
--
-- A failure is a table marked by its field, not by a metatable, so it is
-- known across reloads.

local positioned <const> = require 'hub.lib.positioned'
local traceback <const> = require 'hub.lib.traceback'

local M = {}

local mt <const> = {__tostring = function(f) return f.failure end}

--- A failure, to raise or report.
---@param message string what couldn't be done, for the user
---@return table
function M.new(message)
    if type(message) ~= 'string' then
        error('a failure needs a message string', 2)
    end
    return setmetatable({failure = message}, mt)
end

--- Raise a failure.
---@param message string what couldn't be done, for the user
function M.raise(message)
    if type(message) ~= 'string' then
        error('a failure needs a message string', 2)
    end
    error(M.new(message), 0)
end

--- The message of a failure, or nil for any other error.
---@param err any
---@return string|nil
function M.message(err)
    if type(err) == 'table' then
        local message = rawget(err, 'failure')
        if type(message) == 'string' then return message end
    end
    return nil
end

-- Raise err again: a failure as itself, a message raised for the user
-- with level 0 (a string without a source position or a traceback) as a
-- failure, and anything else, a fault in the code, as the error it is.
local function reraise(err)
    if type(err) == 'string' and not positioned(err)
        and not err:find('\nstack traceback:\n', 1, true)
    then
        M.raise(err)
    end
    error(err, 0)
end

--- Call a check on what the user gave, f(...), and return what it
--- returns. For a check shared with configuration loading, where its
--- level-0 messages are errors: here they are failures, and a fault in
--- the code stays an error, with its traceback. Only for checking the
--- user's own input: a level-0 message about anything else would be
--- passed on as the user's to fix.
---@param f function
---@return any ...
function M.call(f, ...)
    local results = table.pack(xpcall(f, traceback, ...))
    if not results[1] then reraise(results[2]) end
    return table.unpack(results, 2, results.n)
end

return M
