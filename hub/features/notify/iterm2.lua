-- Notification by iTerm2's OSC 1337 Notification escape, which has a title
-- and subtitle where OSC 9 has only a message.
-- https://iterm2.com/documentation-escape-codes.html

local scrub <const> = require 'hub.lib.scrub'
local tty   <const> = require 'hub.runtime.tty'

local M = {}

function M.notify(n)
    tty.write_escape('\x1b]1337;Notification=title=' .. mybase64.to_base64 'Snowcone'
        .. ';subtitle=' .. mybase64.to_base64(scrub(n.title))
        .. ';message=' .. mybase64.to_base64(scrub(n.text)) .. '\x07')
end

-- iTerm2 has no escape to withdraw a notification
function M.dismiss() end

return M
