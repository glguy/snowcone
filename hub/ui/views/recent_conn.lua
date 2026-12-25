-- Recent connections (cliconn) and exits (cliexit).
--
-- Under a heading, a row an entry: its time; how many times the nick has
-- connected (muted the first), or its filter hits, then !; a ◆ in its
-- watch's color when one matched; nick!user@host, green while connected
-- and red once exited, bold while staged; its reason, organization, ASN
-- or address (the action bar's first chip chooses, and the heading
-- names it); its server's alias or the start of its name; its account
-- (· for none) and real name. A terminal too short for the heading and
-- two rows of entries leaves the heading out.
--
-- Clicks: a mask stages a K-Line (with the oper feature), or for a user
-- a ban disconnected, shows the ban in the detail pane
-- (ui/details/ban.lua), where it is removed: the bans view's entry, or
-- for a K-Lined user it has none of, the K-Line the server finds; a
-- server shows only its entries; a ◆ only the entries with that mark.
--
-- Keys: q shows live users only, w exits only, e both. Esc clears the
-- server, live and mark filters and the highlight. /prefilter sets a
-- query (lib/matchdsl.lua) these views keep until it is cleared.
--
-- The last row is the action bar (ui/views/dashboard.lua), with the oper
-- feature. A K-Line staged from another view, as by /kline, shows
-- cliconn, where it is sent.
--
-- View state: scroll, hscroll, filter, prefilter (a /prefilter query),
-- server_filter, conn_filter, mark_filter, highlight (the mask staged),
-- show_reasons.

local addircstr <const> = require 'hub.ui.irc_formatting'
local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.views.dashboard'
local draw      <const> = require 'hub.ui.draw'
local manager   <const> = require 'hub.net.manager'
local matchdsl  <const> = require 'hub.lib.matchdsl'
local oper      <const> = require 'hub.features.oper'
local scrub     <const> = require 'hub.lib.scrub'
local stores    <const> = require 'hub.features.snotice.stores'

-- Compiled /prefilter queries, by source; rebuilt after a reload
local compiled = {}

local function prefilter_of(vs)
    local src = vs.prefilter
    if not src then return nil end
    local f = compiled[src]
    if f == nil then
        local ok, result = pcall(matchdsl.compile, src)
        f = ok and result or false
        compiled[src] = f
    end
    return f or nil
end

-- Cells of the columns after the time
local count_cells <const> = 4
local mask_cells <const> = 64
local info_cells <const> = 39
local server_cells <const> = 3

-- The info column's heading for what it shows (the action bar's first
-- chip), each falling back to the next when an entry has none
local info_headings <const> = {
    reason = 'Reason, organization or address',
    org = 'Organization or address',
    asn = 'ASN, organization or address',
    ip = 'Address',
}

local function make_view(id, title, store, tracker)
    local function show_entry(vs, pattern, prefilter)
        return function(entry)
            if prefilter and not prefilter(entry) then
                return false
            end
            return (vs.server_filter == nil or vs.server_filter == entry.server)
               and (vs.conn_filter == nil or vs.conn_filter == not entry.reason)
               and (vs.mark_filter == nil or vs.mark_filter == entry.mark)
               and (pattern == nil or stores.matches(entry, pattern))
        end
    end

    local function has_net(ctx) return ctx.net ~= nil end
    local keys = {
        {key = 'q', help = 'live users only', when = has_net, run = function(ctx) ctx.vs.conn_filter = true end},
        {key = 'w', help = 'exits only', when = has_net, run = function(ctx) ctx.vs.conn_filter = false end},
        {key = 'e', help = 'live users and exits', when = has_net, run = function(ctx) ctx.vs.conn_filter = nil end},
    }

    local function draw_entry(ctx, win, entry)
        local vs = ctx.vs
        local net = ctx.net
        local y = ncurses.getyx(win)
        local mask_color = entry.reason and draw.red or draw.green

        -- filter hits or connections
        win:waddstr ' '
        if entry.filters then
            mask_color(win)
            win:waddstr(draw.cell(entry.filters .. '!', count_cells, true))
        elseif entry.count then
            if entry.count < 2 then draw.muted(win) else draw.normal(win) end
            win:waddstr(draw.cell(tostring(entry.count), count_cells, true))
        else
            win:waddstr(string.rep(' ', count_cells))
        end

        if entry.mark then
            local color = dashboard.color(entry.mark)
            if color then color(win) end
            ctx.add_button(win, '◆', function() vs.mark_filter = entry.mark end, true)
        else
            win:waddstr ' '
        end

        -- nick!user@host, the host cut to the cells left
        local _, mask_x = ncurses.getyx(win)
        if vs.highlight == entry.mask then draw.bold(win) end
        mask_color(win)
        win:waddstr(scrub(entry.nick))
        draw.muted(win)
        win:waddstr '!'
        mask_color(win)
        win:waddstr(scrub(entry.user))
        draw.muted(win)
        win:waddstr '@'
        mask_color(win)
        local _, x = ncurses.getyx(win)
        win:waddstr(draw.cut(scrub(entry.host), math.max(1, mask_x + mask_cells - x)))
        draw.normal(win)
        local _, mask_end = ncurses.getyx(win)
        draw.pad_from(win, mask_x, mask_cells)
        win:waddstr ' '

        -- address, organization or reason
        if not entry.reason then
            draw.yellow(win)
        elseif entry.reason == 'K-Lined' then
            draw.red(win)
        else
            draw.magenta(win)
        end
        local shown = vs.show_reasons or 'reason'
        local info
        if shown == 'reason' and entry.reason then
            info = scrub(entry.reason)
        elseif shown == 'asn' and entry.asn then
            info = string.format('AS%-6d ', entry.asn) .. scrub(entry.org or '')
        elseif shown ~= 'ip' and entry.org then
            info = scrub(entry.org)
        elseif entry.ip then
            info = scrub(entry.ip)
        else
            info = '·'
        end
        win:waddstr(draw.cell(info, info_cells), ' ')

        -- server, which shows only its entries
        draw.blue(win)
        local info_server = manager.servers(net).servers[entry.server] or {}
        local _, server_x = ncurses.getyx(win)
        local server = info_server.alias or scrub(entry.server)
        win:waddstr(string.format('%.' .. server_cells .. 's', server))
        ctx.add_click(y, server_x, server_x + math.min(server_cells, draw.width(server)),
            function() vs.server_filter = entry.server end)

        -- account and gecos, the spaces before them only with them, so the
        -- row ends in its text (draw.mark_cut)
        draw.normal(win)
        local gecos = entry.gecos ~= '' and entry.gecos or nil
        if entry.account or gecos then
            draw.pad_from(win, server_x, server_cells)
        end
        if entry.account then
            draw.cyan(win)
            win:waddstr(' ', entry.account == '*' and '·' or scrub(entry.account))
        end
        if gecos then
            win:waddstr ' '
            addircstr(win, gecos)
        end

        -- a user a ban disconnected shows the ban; staging belongs to the
        -- oper feature, which shows what it stages
        local ban = entry.ban
        if ban then
            ctx.add_click(y, mask_x, mask_end, function() control.open_detail('ban', net, {entry = ban}) end)
        elseif manager.enabled(net, 'oper') then
            ctx.add_click(y, mask_x, mask_end, function()
                if entry.reason == 'K-Lined' then
                    oper.find_kline(net, entry)
                else
                    oper.entry_to_kline(net, entry)
                    vs.highlight = entry.mask
                end
            end)
        end
    end

    -- The heading, over the columns draw_entry draws after the time
    local function draw_heading(ctx, win)
        local shown = ctx.vs.show_reasons or 'reason'
        draw.heading(win)
        win:waddstr(draw.cell('Time', 8), ' ', draw.cell('#', count_cells, true), ' ',
            draw.cell('User', mask_cells), ' ', draw.cell(info_headings[shown], info_cells), ' ',
            draw.cell('Srv', server_cells), ' Account, real name')
        draw.normal(win)
        draw.mark_cut(win, ctx.vs, 0)
    end

    return {
        id = id,
        title = title,
        scope = 'net',
        feature = 'snotice',
        filter = true,

        render = function(ctx, win)
            local S = dashboard.stores(ctx, win)
            if not S then return end
            local data = S[store]
            local vs = ctx.vs
            local show = show_entry(vs, control.filter(id), prefilter_of(vs))
            -- the heading's row, then the entries, then the action bar's;
            -- the heading only with two rows left under it, an entry and
            -- the divider
            local start = 0
            if ctx.rows >= 4 then
                draw_heading(ctx, win)
                start = 1
            end
            draw.draw_rotation(win, vs, start, math.max(1, ctx.rows - 1 - start), data, show, function(w, entry)
                draw_entry(ctx, w, entry)
            end)
            dashboard.action_bar(ctx, win, ctx.rows - 1)
        end,

        keys = keys,

        reset = function(vs)
            vs.server_filter = nil
            vs.conn_filter = nil
            vs.mark_filter = nil
            vs.highlight = nil
        end,

        status = function(ctx, win)
            dashboard.load_status(ctx, win, id, tracker)
        end,

        modes = function(ctx)
            local vs = ctx.vs
            local modes = {}
            if vs.conn_filter ~= nil then
                table.insert(modes, vs.conn_filter and 'live' or 'dead')
            end
            if vs.server_filter then table.insert(modes, 'server') end
            if vs.mark_filter then table.insert(modes, 'marked') end
            if vs.prefilter then table.insert(modes, 'pf') end
            return modes
        end,
    }
end

-- The views that show the action bar, where a staged K-Line is sent
local action_views <const> = {cliconn = true, cliexit = true}

return {
    make_view('cliconn', 'cliconn', 'users', 'conn'),
    make_view('cliexit', 'cliexit', 'exits', 'exit'),

    -- a K-Line staged elsewhere, as by /kline, shows cliconn, where it's
    -- sent; not for a network not shown, which cliconn wouldn't show it
    -- for. An unban is staged and sent from its ban's pane.
    subscribe = function(sub)
        sub.on('oper.staged', function(ev)
            if ev.action == 'kline' and ev.net == control.current_net() and manager.enabled(ev.net, 'snotice')
                and not action_views[HUB.state.ui.view] then
                control.set_view 'cliconn'
            end
        end)
    end,

    commands = {
        {
            name = 'prefilter',
            spec = '$R',
            usage = '[query]',
            group = 'snotice',
            scope = 'net',
            feature = 'snotice',
            help = "Query for cliconn/cliexit: nick |re| and not (account '*' or server 'x'); empty clears",
            fn = function(_, query)
                local view = HUB.state.ui.view
                if view ~= 'cliconn' and view ~= 'cliexit' then
                    view = 'cliconn'
                end
                if query == '' then
                    control.view_state(view).prefilter = nil
                    return
                end
                matchdsl.compile(query) -- raises on a bad query
                control.view_state(view).prefilter = query
            end,
        },
    },
}
