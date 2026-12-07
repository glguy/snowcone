-- Nicks and addresses that keep reconnecting, among cliconn's recent
-- connections (the users store).
--
-- Two tables, most first: nicks that connected more than once, with how
-- many times (counted while the store has kept the nick); and addresses
-- more than one nick connected from, with how many nicks, the
-- connections from it the store holds, and its organization. A nick is green while connected and red once it has
-- exited, as in cliconn.
--
-- Each table's heading stays on the top row while its rows scroll.
--
-- Clicks: a nick opens its pane; →cliconn shows cliconn with a
-- prefilter for the row's nick or address. The filter matches a nick, or
-- an address or its organization.
--
-- View state: scroll, filter.

local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.dashboard'
local draw      <const> = require 'hub.ui.draw'
local matching  <const> = require 'hub.lib.matching'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

local nick_cells <const> = 16
local address_cells <const> = 39

-- A string literal of the /prefilter language (lib/matchdsl.lua)
local function literal(text)
    return "'" .. text:gsub("[\\']", '\\%0') .. "'"
end

-- Pad with spaces to the cells after x, where the row's text began
local function pad_from(win, x, cells)
    local _, x2 = ncurses.getyx(win)
    win:waddstr(string.rep(' ', math.max(0, cells - (x2 - x))))
end

local function by_count(x, y)
    if x.count ~= y.count then return x.count > y.count end
    if (x.conns or 0) ~= (y.conns or 0) then return (x.conns or 0) > (y.conns or 0) end
    return x.name < y.name
end

-- The nicks connected more than once, and the addresses of more than one
-- nick, those the filter matches, most first
local function tally(S, pattern)
    local nicks, by_ip = {}, {}
    -- each entry is a connection; a nick's newest is the one its key finds
    for entry in OrderedMap.each(S.users) do
        local current = OrderedMap.lookup(S.users, entry.nick) or entry
        if current == entry and entry.count > 1 and matching.safematch(entry.nick, pattern) then
            table.insert(nicks, {name = entry.nick, count = entry.count, entry = entry})
        end
        local ip = entry.ip
        if ip then
            local row = by_ip[ip]
            if not row then
                row = {name = ip, count = 0, conns = 0, org = entry.org, seen = {}}
                by_ip[ip] = row
            end
            row.conns = row.conns + 1
            if not row.seen[current] then
                row.seen[current] = true
                row.count = row.count + 1
            end
        end
    end
    local addresses = {}
    for _, row in pairs(by_ip) do
        if row.count > 1 and (matching.safematch(row.name, pattern)
            or row.org ~= nil and matching.safematch(row.org, pattern)) then
            table.insert(addresses, row)
        end
    end
    table.sort(nicks, by_count)
    table.sort(addresses, by_count)
    return nicks, addresses
end

local function cliconn_button(ctx, win, query)
    ctx.add_button(win, '→cliconn', function()
        control.view_state('cliconn').prefilter = query
        control.set_view 'cliconn'
    end, true)
end

local function render_nick(ctx, win, row)
    local entry = row.entry
    win:waddstr(string.format('%5d  ', row.count))
    local _, x = ncurses.getyx(win)
    if entry.reason then draw.red(win) else draw.green(win) end
    talk.draw_name(ctx, win, ctx.net, entry.nick, draw.cut(scrub(entry.nick), nick_cells))
    draw.normal(win)
    pad_from(win, x, nick_cells)
    win:waddstr '  '
    cliconn_button(ctx, win, 'nick ' .. literal(entry.nick))
    win:waddstr '\n'
end

local function render_address(ctx, win, row)
    win:waddstr(string.format('%5d  %5d  ', row.count, row.conns))
    local _, x = ncurses.getyx(win)
    draw.yellow(win)
    win:waddstr(draw.cut(scrub(row.name), address_cells))
    draw.normal(win)
    pad_from(win, x, address_cells)
    win:waddstr '  '
    cliconn_button(ctx, win, 'ip ' .. literal(row.name))
    if row.org then
        draw.muted(win)
        win:waddstr('  ', scrub(row.org))
        draw.normal(win)
    end
    win:waddstr '\n'
end

return {
    id = 'repeats',
    title = 'repeats',
    scope = 'net',
    feature = 'snotice',
    document = true,

    render = function(ctx, win)
        local S = dashboard.stores(ctx, win)
        if not S then return end
        local nicks, addresses = tally(S, control.filter(ctx.id))

        draw.heading(win)
        ctx.keep_heading(win)
        win:waddstr(string.format('Conns  %-' .. nick_cells .. 's  Actions\n', 'Nick'))
        draw.normal(win)
        for _, row in ipairs(nicks) do
            render_nick(ctx, win, row)
        end
        if not nicks[1] then
            draw.muted(win)
            win:waddstr 'No nick connected more than once\n'
            draw.normal(win)
        end

        win:waddstr '\n'
        draw.heading(win)
        ctx.keep_heading(win)
        win:waddstr(string.format('Nicks  Conns  %-' .. address_cells .. 's  Actions   Organization\n', 'Address'))
        draw.normal(win)
        for _, row in ipairs(addresses) do
            render_address(ctx, win, row)
        end
        if not addresses[1] then
            draw.muted(win)
            win:waddstr 'No address with more than one nick\n'
            draw.normal(win)
        end
    end,

    status = function(ctx, win)
        dashboard.load_status(ctx, win, 'cliconn', 'conn')
    end,
}
