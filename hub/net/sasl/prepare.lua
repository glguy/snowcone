-- A name or password from the configuration, ready to send: prepared with
-- SASLprep (RFC 4013) when stringprep is built in.

local check <const> = require 'hub.lib.check'

--- Refuses a value holding NUL, which separates the fields of several
--- mechanisms' messages, so one inside a field would change what the
--- message means.
---@param name string what to call the value in the failure
---@param value string|nil
---@return string|nil # nil for a value not given
return function(name, value)
    if value == nil then return nil end
    check(not value:find('\0', 1, true), name .. ' must not contain NUL')
    return mystringprep and mystringprep.stringprep(value, 'SASLprep') or value
end
