-- HTTP listeners that are held as resources and answer through a route.
--
-- A request reaches the route that is current when it arrives, because
-- the listener's handler is a trampoline. Closing the resource
-- (resources.close, or close_owner for its owner) stops the listener.

local dispatch  <const> = require 'hub.runtime.dispatch'
local resources <const> = require 'hub.runtime.resources'

local M = {}

--- Listen on host and service, calling route(..., request) for each
--- request (snowcone.start_httpd says what a request holds).
---@param owner string
---@param host string
---@param service string|integer
---@param route string
---@param ... string|number|boolean|nil passed to the route before the request
---@return integer # resource id
function M.start(owner, host, service, route, ...)
    local listener = snowcone.start_httpd(host, service, dispatch.trampoline(route, ...))
    return resources.add('httpd', owner, listener, 'close')
end

return M
