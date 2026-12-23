-- A ban, unban or kill from the bans view's store in the detail pane:
-- what it is, who set it and where, how it ended, and the users it hit.
-- It is live: hits and the ban's end show as the notices come. The ban,
-- then how many it hit, stays on the top row while the rest scrolls.
--
-- A ban in force has a chip that stages its removal (unkline, undline,
-- unxline or unresv) and, once staged, CANCEL and the chip that sends
-- it; disabled without the oper feature or a connection. Its test chip
-- asks the server what it holds of it (TESTKLINE and the rest, as
-- oper.test_ban chooses), the reply followed so ← comes back.
-- →cliexit shows the users it disconnected, prefiltered by the ban.
--
-- It opens on oper.ban_found, a K-Line the server found for a user that
-- cliconn or cliexit showed; one the store doesn't hold shows what the
-- server said of it, as of when it said so.
--
-- Detail data: {entry}, the store's entry itself, or the one
-- oper.find_kline made of the server's reply; the detail keeps
-- awaiting, the id of the task its test started, until that task's
-- listing opens.

local control   <const> = require 'hub.ui.control'
local draw      <const> = require 'hub.ui.draw'
local fields    <const> = require 'hub.ui.fields'
local manager   <const> = require 'hub.net.manager'
local oper      <const> = require 'hub.features.oper'
local scrub     <const> = require 'hub.lib.scrub'

local heading <const> = fields.heading
local label   <const> = fields.label
local key     <const> = fields.key

local M = {kind = 'ban'}

M.events = {
    ['oper.ban_found'] = function(ev) return ev.net, {entry = ev.entry} end,
}

-- What each kind of entry is called
local names <const> = {
    kline = 'K-Line',
    dline = 'D-Line',
    xline = 'X-Line',
    resv = 'RESV',
    kill = 'kill',
}

-- The commands that remove each kind of ban, as the chips show them
local unbans <const> = {kline = 'UNKLINE', dline = 'UNDLINE', xline = 'UNXLINE', resv = 'UNRESV'}

local function name_of(entry)
    if entry.kind == 'removed' then return unbans[entry.undoes]:lower() end
    return names[entry.kind] or entry.kind
end

function M.title(detail)
    local entry = detail.data.entry
    return name_of(entry) .. ' ' .. scrub(entry.mask)
end

--- Whether a detail opening by event follows this one: the listing its
--- test asked for, by its task, so ← comes back here.
---@param detail hub.Detail this one
---@param kind string the kind opening
---@param net string|nil its network
---@param data any its data
---@return boolean
function M.awaits(detail, kind, net, data)
    if kind ~= 'listing' or net ~= detail.net or detail.awaiting == nil then return false end
    if data.task ~= detail.awaiting then return false end
    detail.awaiting = nil
    return true
end

-- A query string for /prefilter: s in quotes, its quotes and backslashes
-- escaped
local function quoted(s)
    return "'" .. s:gsub("[\\']", '\\%0') .. "'"
end

-- When a notice came, with how long ago
local function when(win, timestamp, time)
    ---@diagnostic disable-next-line: missing-fields fields.when reads only these of a message
    fields.when(win, {timestamp = timestamp, time = time})
end

-- The chips: stage the unban, or cancel and send it once staged; the
-- test; →cliexit. Only a ban has them.
local function chips(ctx, win, entry)
    local net = ctx.net
    local unban = unbans[entry.kind]
    if not unban then return end
    local opers = net and manager.enabled(net, 'oper')
    local live = opers and manager.connected(net)
    local staged = opers and oper.get(net).staged
    local action = unban:lower()

    if staged and staged.action == action and staged.mask == entry.mask then
        draw.green(win)
        ctx.add_chip(win, 'CANCEL ' .. unban, function() oper.cancel(net) end)
        ctx.chip_gap(win)
        ctx.add_chip(win, scrub(unban .. ' ' .. entry.mask), function() oper.commit(net) end,
            oper.can_send(net) and 'warn' or 'disabled')
    else
        ctx.add_chip(win, action, function() oper.stage_unban(net, entry.kind, entry.mask) end,
            (not live or entry.ended) and 'disabled' or nil)
    end
    ctx.chip_gap(win)

    local can_test = live and oper.can_test_ban(net, entry.kind)
    ctx.add_chip(win, 'test', function()
        ctx.vs.awaiting = oper.test_ban(net, entry.kind, entry.mask).id
    end, not can_test and 'disabled' or nil)

    win:waddstr ' '
    local key_text = entry.kind .. ' ' .. entry.mask
    ctx.add_button(win, '→cliexit', function()
        control.view_state('cliexit').prefilter = 'ban ' .. quoted(key_text)
        control.set_view 'cliexit'
    end, true)
    win:waddstr '\n'
end

-- How a ban stands: in force, or how and when it ended
local function state(win, entry)
    label(win, 'state')
    if not entry.ended then
        draw.red(win)
        win:waddstr 'in force\n'
        draw.normal(win)
        return
    end
    if entry.ended == 'removed' then draw.green(win) else draw.yellow(win) end
    win:waddstr(entry.ended)
    draw.normal(win)
    if entry.removed_by then
        key(win, 'by')
        win:waddstr(scrub(entry.removed_by))
        if entry.removed_by_setter then
            win:waddstr(' (', scrub(entry.removed_by_setter), ')')
        end
    end
    win:waddstr '\n'
    if entry.ended_at then
        label(win, 'ended')
        when(win, entry.ended_at)
        win:waddstr '\n'
    end
end

-- What the server said of a ban the store doesn't hold, when it said so
local function tested(win, test)
    label(win, 'server')
    win:waddstr(test.command, ' said ')
    win:waddstr(test.minutes and string.format('%d min left', test.minutes) or 'permanent')
    win:waddstr '\n'
    label(win, 'asked')
    when(win, test.timestamp, test.time)
    win:waddstr '\n'
end

-- Who set it, or removed or killed, and where it was reported
local function origin(win, entry)
    if entry.timestamp then
        label(win, entry.kind == 'kill' and 'killed' or entry.kind == 'removed' and 'removed' or 'set')
        when(win, entry.timestamp, entry.time)
        win:waddstr '\n'
    end
    if entry.oper then
        label(win, 'by')
        win:waddstr(scrub(entry.oper))
        if entry.setter then win:waddstr(' (', scrub(entry.setter), ')') end
        win:waddstr '\n'
    end
    if entry.server then
        label(win, 'reported')
        win:waddstr(scrub(entry.server), '\n')
    end
end

-- The users it hit, most hits first, then by nick
local function hits(ctx, win, entry)
    local list = {}
    for nick, hit in pairs(entry.hits or {}) do
        table.insert(list, {nick = nick, hit = hit})
    end
    if #list == 0 and not entry.more_hits then return end
    table.sort(list, function(a, b)
        if a.hit.count ~= b.hit.count then return a.hit.count > b.hit.count end
        return a.nick < b.nick
    end)

    local total = entry.more_hits or 0
    for _, x in ipairs(list) do total = total + x.hit.count end
    ctx.keep_heading(win, heading(win, string.format('hit %d %s, %d %s', #list, #list == 1 and 'user' or 'users',
        total, total == 1 and 'time' or 'times')))
    local w = 0
    for _, x in ipairs(list) do w = math.max(w, draw.width(scrub(x.nick))) end
    for _, x in ipairs(list) do
        local hit = x.hit
        win:waddstr('  ', draw.cell(scrub(x.nick), w))
        -- padded by cells: × is two bytes
        local count = hit.count > 1 and '×' .. hit.count or ''
        draw.muted(win)
        win:waddstr(' ', string.rep(' ', 4 - utf8.len(count)), count, ' ')
        draw.normal(win)
        if hit.user and hit.host then
            win:waddstr(scrub(hit.user), '@', scrub(hit.host))
        end
        if hit.ip and hit.ip ~= hit.host then
            draw.muted(win)
            win:waddstr '  '
            draw.normal(win)
            win:waddstr(scrub(hit.ip))
        end
        win:waddstr '\n'
    end
    if entry.more_hits then
        draw.muted(win)
        win:waddstr(string.format('  and %d more %s by users not kept by name\n', entry.more_hits,
            entry.more_hits == 1 and 'hit' or 'hits'))
        draw.normal(win)
    end
end

function M.render(ctx, win)
    local entry = ctx.vs.data.entry
    ctx.keep_heading(win, heading(win, name_of(entry) .. ' ' .. scrub(entry.mask)))
    chips(ctx, win, entry)

    if entry.tested then
        tested(win, entry.tested)
    elseif unbans[entry.kind] then
        state(win, entry)
    end
    origin(win, entry)

    if entry.kind == 'kill' and entry.user and entry.host then
        label(win, 'user')
        win:waddstr(scrub(entry.mask), '!', scrub(entry.user), '@', scrub(entry.host), '\n')
    end
    if entry.duration then
        label(win, 'duration')
        win:waddstr(oper.pretty_duration(entry.duration), '\n')
    elseif unbans[entry.kind] and not entry.tested then
        label(win, 'duration')
        win:waddstr 'permanent\n'
    end
    if entry.reason then
        label(win, 'reason')
        fields.text(ctx, win, entry.reason)
        win:waddstr '\n'
    end

    hits(ctx, win, entry)
end

return M
