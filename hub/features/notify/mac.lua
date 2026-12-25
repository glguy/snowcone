-- macOS notifications through terminal-notifier. The program runs in a
-- task, since only the runtime may start processes.

local task <const> = require 'hub.runtime.task'

local M = {}

local function run(args)
    task.spawn('terminal-notifier', {owner = 'notify'}, function(t)
        local code, stdout, stderr = t:execute('terminal-notifier', args, '')
        if code == nil then
            t:log('notify', 'execute error: %s', stdout)
        elseif code ~= 0 then
            t:log('notify', 'unexpected exit: %d %s %s', code, stdout or '', stderr or '')
        end
    end)
end

-- One group for each thing notified about
local function group(id)
    return 'irc.snowcone.' .. id
end

function M.notify(n)
    run {
        '-title', 'Snowcone',
        -- terminal-notifier reads arguments as property lists: a title
        -- that starts with a network's id or a plugin's name can't be read
        -- as [a], {b} or (c)
        '-subtitle', n.title,
        '-sound', 'default',
        -- terminal-notifier takes one backslash off the front of the
        -- message, for one that starts as a property list or an option
        '-message', '\\' .. n.text,
        '-group', group(n.id),
    }
end

function M.dismiss(id)
    run {'-remove', group(id)}
end

return M
