-- Running a notification backend's program. It runs in a task, since only
-- the runtime may start processes.

local task <const> = require 'hub.runtime.task'

local M = {}

--- Run a program, logging a failure.
---@param command string
---@param args string[]
---@param done (fun(stdout: string))|nil given its output, if it succeeds
function M.run(command, args, done)
    task.spawn(command, {owner = 'notify'}, function(t)
        local code, stdout, stderr = t:execute(command, args, '')
        if code == nil then
            t:log('notify', '%s: execute error: %s', command, stdout)
        elseif code ~= 0 then
            t:log('notify', '%s: unexpected exit: %d %s %s', command, code, stdout or '', stderr or '')
        elseif done then
            done(stdout)
        end
    end)
end

return M
