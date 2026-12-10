-- Ending a network's session from one of its tasks because its server
-- broke protocol. The manager is reached through the task, as it
-- requires the modules whose tasks call this.

local task <const> = require 'hub.runtime.task'

--- End t's network's session, saying why, and with it t, which the
--- session's end cancels: it stops here without a report.
---@param t hub.Task
---@param reason string
return function(t, reason)
    t:api 'hub.net.manager'.finish(t.net, 'stream', reason)
    task.stop()
end
