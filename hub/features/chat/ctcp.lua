-- Replies to CTCP requests. The chat feature answers only requests sent
-- to us, and paces its replies to anyone but network staff.

local sorted <const> = require 'hub.lib.sorted'

local M = {}

function M.CLIENTINFO()
    return table.concat(sorted.keys(M), ' ')
end

function M.PING(args)
    return args
end

function M.SOURCE()
    return 'https://github.com/glguy/snowcone'
end

function M.TIME()
    return os.date '!%c'
end

-- A fixed string: a reply shouldn't start a process (such as git) to
-- find a version
function M.VERSION()
    return 'snowcone'
end

return M
