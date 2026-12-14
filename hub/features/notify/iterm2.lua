-- Notification by iTerm2's OSC 9 escape.
-- https://iterm2.com/documentation-escape-codes.html

local scrub <const> = require 'hub.lib.scrub'
local tty   <const> = require 'hub.runtime.tty'

local M = {}

function M.notify(previous, n)
    -- one until it is dismissed
    if previous then return previous end
    tty.write_escape('\x1b]9;' .. scrub(n.title .. ' ' .. n.text) .. '\x07')
    return true
end

function M.dismiss() end

return M
