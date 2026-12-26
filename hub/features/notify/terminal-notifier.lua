-- macOS notifications through terminal-notifier. The program runs in a
-- task, since only the runtime may start processes.

local scrub <const> = require 'hub.lib.scrub'
local task  <const> = require 'hub.runtime.task'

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

-- One group for each thing notified about. It isn't shown, so it is not
-- scrubbed, which could give two things one group; but an argument can't
-- hold the NUL a plugin's key may.
local function group(id)
    return 'irc.snowcone.' .. id:gsub('\0', '␀')
end

function M.notify(n)
    local args = {
        '-title', 'Snowcone',
        -- terminal-notifier reads arguments as property lists: a title
        -- that starts with a network's id or a plugin's name can't be read
        -- as [a], {b} or (c)
        '-subtitle', scrub(n.title),
        '-sound', 'default',
        -- terminal-notifier takes one backslash off the front of the
        -- message, for one that starts as a property list or an option
        '-message', '\\' .. scrub(n.text),
        '-group', group(n.id),
    }
    -- The terminal is configured, not guessed: what the environment says
    -- of it can be missing, or wrong inside tmux
    local cfg = HUB.state.config and HUB.state.config.notifications
    if cfg and cfg.activate then
        table.insert(args, '-activate')
        table.insert(args, cfg.activate)
    end
    run(args)
end

function M.dismiss(id)
    run {'-remove', group(id)}
end

return M
