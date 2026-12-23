-- The labeled reply to a /quote (hub.QuoteReply, commands/core.lua) in
-- the detail pane: the line sent, then one row per reply message. Click a
-- sender to inspect that message, as in a buffer or the console; [BACK]
-- returns here, scrolled as it was. The filter (C-s, /filter) shows
-- only the messages that match.
--
-- `table`, of the table|raw control, shows the reply as tables instead
-- (ui/details/listing.lua), a table per kind of reply with a column per
-- field, and `raw` goes back; the detail keeps which, in vs.table, and
-- the order chosen for each table.

local addircstr <const> = require 'hub.ui.irc_formatting'
local command_color <const> = require 'hub.ui.command_color'
local control   <const> = require 'hub.ui.control'
local draw      <const> = require 'hub.ui.draw'
local ircd          <const> = require 'hub.net.ircd'
local listing   <const> = require 'hub.ui.details.listing'
local matching  <const> = require 'hub.lib.matching'
local plural    <const> = require 'hub.lib.plural'
local scrub     <const> = require 'hub.lib.scrub'

local M = {kind = 'reply', filter = true, wide = true}

M.events = {
    ['quote.sent'] = function(ev) return ev.net, ev.reply end,
}

function M.title(detail)
    return 'reply ' .. scrub(detail.data.line)
end

local state_text <const> = {
    waiting = 'waiting for the reply',
    timeout = 'no reply',
    dropped = 'the connection ended first',
}

local function draw_message(ctx, win, msg)
    -- the source without its user and host, a button that inspects the
    -- message
    draw.yellow(win)
    local source = msg.source and draw.source_name(msg.source) or ''
    ctx.add_button(win, draw.cell(scrub(source), 16, true), function()
        control.follow_detail('message', ctx.net, msg)
    end, true)
    draw.normal(win)
    win:waddstr ' '

    local color = command_color(ctx.net, msg.command)
    if color then color(win) end
    draw.bold(win)
    local name = ircd.numeric_name(ctx.net, msg.command)
    win:waddstr(scrub(tostring(msg.command)) .. (name and ' ' .. name or ''))
    draw.normal(win)

    -- a numeric's first argument is our nick
    local first = type(msg.command) == 'number' and 2 or 1
    for i = first, #msg do
        win:waddstr ' '
        addircstr(win, msg[i])
    end
end

-- What the filter matches: the source, the command and its numeric
-- name, and the arguments
local function haystack(net, msg)
    local name = ircd.numeric_name(net, msg.command)
    local parts = {msg.source or '', tostring(msg.command), name or ''}
    for _, arg in ipairs(msg) do table.insert(parts, arg) end
    return table.concat(parts, ' ')
end

-- One row each: the line sent, the state while there is no reply, the
-- messages the filter shows, and with a filter how many it shows
function M.rows(ctx)
    ---@type hub.QuoteReply
    local reply = ctx.vs.data
    local state = state_text[reply.state]
    local pattern = control.filter(ctx.id)

    -- the line sent, after the views of its reply as one control, a
    -- segment each, the shown one lit; disabled until the reply comes
    local function draw_line(win)
        local vs = ctx.vs
        local none = reply.messages[1] == nil
        ctx.add_segments(win, {
            {label = 'table', on = vs.table == true, disabled = none, action = function() vs.table = true end},
            {label = 'raw', on = not vs.table, disabled = none, action = function() vs.table = nil end},
        })
        win:waddstr ' '
        draw.blue(win)
        win:waddstr '>>> '
        draw.normal(win)
        win:waddstr(scrub(reply.line))
    end
    local function draw_state(win)
        draw.yellow(win)
        win:waddstr(state)
        draw.normal(win)
    end

    if ctx.vs.table and reply.messages[1] then
        local before = {{1, draw_line}}
        if state then table.insert(before, {1, draw_state}) end
        return listing.runs(ctx, {holder = reply, messages = reply.messages, before = before})
    end

    local shown = reply.messages
    if pattern then
        -- the matches are kept with the detail, for this pattern and these
        -- messages, and only new messages are tested on later frames
        local cache = ctx.vs.matches
        if not (cache and cache.pattern == pattern and cache.messages == reply.messages) then
            cache = {pattern = pattern, messages = reply.messages, tested = 0, shown = {}}
            ctx.vs.matches = cache
        end
        for i = cache.tested + 1, #reply.messages do
            local msg = reply.messages[i]
            if matching.safematch(haystack(ctx.net, msg), pattern) then
                table.insert(cache.shown, msg)
            end
        end
        cache.tested = #reply.messages
        shown = cache.shown
    end

    local head = state and 2 or 1
    return head + #shown + (pattern and 1 or 0), function(win, i)
        if i == 1 then
            draw_line(win)
        elseif i <= head then
            draw_state(win)
        elseif i <= head + #shown then
            draw_message(ctx, win, shown[i - head])
        else
            draw.yellow(win)
            win:waddstr(string.format('%d of %s match', #shown, plural(#reply.messages, 'message')))
            draw.normal(win)
        end
    end
end

return M
