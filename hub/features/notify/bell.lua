-- Notification by terminal bell.

local tty <const> = require 'hub.runtime.tty'

local M = {}

function M.notify(_)
    tty.write_escape '\x07'
end

function M.dismiss() end

return M
