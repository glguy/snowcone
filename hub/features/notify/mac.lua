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

function M.notify(previous, n)
    if previous then return previous end
    -- one group for each thing notified about
    local tag = 'irc.snowcone.' .. n.id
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
        '-group', tag,
    }
    return tag
end

function M.dismiss(tag)
    run {'-remove', tag}
end

return M
