-- Desktop notifications through libnotify's notify-send, by whichever
-- notification server the desktop runs.
-- https://specifications.freedesktop.org/notification-spec/latest/

local program <const> = require 'hub.features.notify.program'
local scrub   <const> = require 'hub.lib.scrub'

local M = {}

local entities <const> = {['&'] = '&amp;', ['<'] = '&lt;', ['>'] = '&gt;'}

-- The body as it is to be read. Servers take it as markup, and before
-- them notify-send takes C escapes in it, so \074 would be a < again.
local function body(text)
    return (scrub(text):gsub('[&<>]', entities):gsub('\\', '\\\\'))
end

-- What stands, by what it is about: {number}, the server's number for it,
-- absent until notify-send has printed it
local function standing()
    return HUB.state.features.notify.sent
end

local function close(number)
    program.run('dbus-send', {
        '--session', '--type=method_call', '--dest=org.freedesktop.Notifications',
        '/org/freedesktop/Notifications', 'org.freedesktop.Notifications.CloseNotification',
        'uint32:' .. number,
    })
end

function M.notify(n)
    local sent = {}
    standing()[n.id] = sent
    program.run('notify-send', {
        '--print-id', '--app-name=Snowcone', '--', scrub(n.title), body(n.text),
    }, function(stdout)
        sent.number = stdout:match '^[0-9]+'
        -- withdrawn before its number was known
        if sent.withdrawn and sent.number then close(sent.number) end
    end)
end

function M.dismiss(id)
    local sent = standing()[id]
    if sent == nil then return end
    standing()[id] = nil
    sent.withdrawn = true
    if sent.number then close(sent.number) end
end

return M
