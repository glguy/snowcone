-- The accept list (hub.AcceptList, features/queries/accept.lua) in the
-- detail pane: the nicks as the server last sent them, with how long ago,
-- each with [x] to take it off, and clicked for its nick pane. [↻] asks
-- for the list again; taking a nick off does too, and shows the list as
-- it is then; both are disabled while not connected. The filter (C-s, /filter) shows only the nicks that
-- match.

local control   <const> = require 'hub.ui.control'
local draw      <const> = require 'hub.ui.draw'
local manager   <const> = require 'hub.net.manager'
local matching  <const> = require 'hub.lib.matching'
local plural    <const> = require 'hub.lib.plural'
local queries   <const> = require 'hub.features.queries'
local talk      <const> = require 'hub.ui.talk'

local M = {kind = 'accept', filter = true}

M.events = {
    ['query.accept'] = function(ev) return ev.net, ev.accept end,
}

function M.title(detail)
    return string.format('accept list (%s)', plural(#detail.data.nicks, 'nick'))
end

function M.render(ctx, win)
    ---@type hub.AcceptList
    local list = ctx.vs.data
    local pattern = control.filter(ctx.id)

    local offline = not manager.connected(ctx.net) and 'disabled' or nil
    win:waddstr(string.format('%s, as of %s ago ', plural(#list.nicks, 'nick'),
        draw.duration(os.time() - list.at)))
    ctx.add_chip(win, '↻', function() queries.accept(ctx.net, {}) end, offline)
    win:waddstr '\n'

    local shown = 0
    for _, nick in ipairs(list.nicks) do
        if not pattern or matching.safematch(nick, pattern) then
            shown = shown + 1
            ctx.add_chip(win, '×', function() queries.accept(ctx.net, {'-' .. nick}) end, offline or 'danger')
            win:waddstr ' '
            talk.draw_name(ctx, win, ctx.net, nick)
            win:waddstr '\n'
        end
    end
    if pattern then
        if shown > 0 then win:waddstr '\n' end
        draw.yellow(win)
        win:waddstr(string.format('%d of %s match\n', shown, plural(#list.nicks, 'nick')))
        draw.normal(win)
    end
end

return M
