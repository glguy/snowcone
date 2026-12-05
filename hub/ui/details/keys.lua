-- What /key_show found in a file (hub.Keys, commands/crypto.lua) in the
-- detail pane: the key, its public key as PEM for an ircd's
-- configuration, and what to send to services. The PEM and the services
-- commands are flush left, each line on its own row, so they copy
-- cleanly.

local fields <const> = require 'hub.ui.fields'
local scrub  <const> = require 'hub.lib.scrub'

local heading <const> = fields.heading
local label   <const> = fields.label

local M = {kind = 'keys'}

M.events = {
    ['crypto.keys'] = function(ev) return nil, ev.keys end,
}

function M.title(detail)
    return 'key ' .. scrub(detail.data.file)
end

function M.render(ctx, win)
    ---@type hub.Keys
    local keys = ctx.vs.data

    heading(win, scrub(keys.file))
    label(win, 'type')
    win:waddstr(keys.type)
    if keys.group then win:waddstr(' ', keys.group) end
    win:waddstr '\n'
    label(win, 'from')
    win:waddstr(keys.certificate and 'certificate' or 'key', '\n')
    if keys.public then
        label(win, 'public')
        win:waddstr(keys.public, '\n')
    end
    if keys.fingerprint then
        label(win, keys.method)
        win:waddstr(keys.fingerprint, '\n')
    end

    if keys.commands[1] then
        heading(win, 'Send to services')
        for _, command in ipairs(keys.commands) do
            win:waddstr(command, '\n')
        end
    end

    heading(win, 'Public key')
    win:waddstr(keys.public_pem)
end

return M
