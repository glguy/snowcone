-- Notification by terminal bell.

local tty <const> = require 'hub.runtime.tty'

local M = {}

function M.notify(previous)
    if not previous then
        tty.write_escape '\x07'
    end
    return true
end

function M.dismiss() end

return M
