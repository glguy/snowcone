-- Connections (connload) and exits (exitload) per server, with the
-- network's topology.
--
-- A table under a heading kept on the top row, a server a row: its name
-- before the first dot, which opens its pane (ui/details/server.lua);
-- its 1, 5 and 15 minute averages and the last minute, newest first; a
-- yellow 4 or 6 for an address in a DNS rotation (the main one, its
-- region's, then the IPv4 and IPv6 ones); its users, the server it links
-- through, its version and startup, the flags of the rotations it is in
-- (red for one it is expected in and isn't), and D for a drain, S for
-- user shedding. A server in the main rotation has its name in yellow.
-- Versions run from green, the newest, through yellow to red, the
-- oldest, each against others of its kind.
--
-- Its rows don't wrap: ← and → scroll it sideways, the heading too.
--
-- Click a column's heading to sort by it, again to reverse; ▲ or ▼
-- follows the one sorted by. The filter matches a server's name, alias,
-- region or version.
--
-- View state: scroll, hscroll, filter, ordering (a column, nil for the
-- name), descending.

local colors    <const> = require 'hub.ui.colors'
local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.dashboard'
local draw      <const> = require 'hub.ui.draw'
local manager   <const> = require 'hub.net.manager'
local matching  <const> = require 'hub.lib.matching'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

local palette <const> = {draw.red, draw.green, draw.yellow, draw.blue, draw.magenta, draw.cyan, draw.white}

-- A color for each distinct value, the empty value black
local function make_colors(values)
    local list = {}
    for _, v in pairs(values) do table.insert(list, v) end
    table.sort(list)
    local assignment = {[''] = draw.muted}
    local i = 2
    for _, v in ipairs(list) do
        if not assignment[v] then
            assignment[v] = palette[i]
            i = i % #palette + 1
        end
    end
    return assignment
end

-- Versions in order of age: runs of digits compare as numbers, so
-- 1.10 follows 1.9 as 20240102 follows 20231231
local function version_key(v)
    return (v:gsub('%d+', function(d)
        d = d:gsub('^0+', '')
        return string.char(math.min(#d, 255)) .. d
    end))
end

local function version_less(a, b)
    local ka, kb = version_key(a), version_key(b)
    return ka < kb or ka == kb and a < b
end

-- A color for each distinct version on a gradient from red, the oldest,
-- through yellow to green, the newest; the empty value black. Versions
-- age against others of their kind, those with the same text before the
-- first digit: services' "atheme-7.3.0" apart from the ircd's.
local function version_colors(versions)
    local seen, kinds = {}, {}
    for _, v in pairs(versions) do
        if v ~= '' and not seen[v] then
            seen[v] = true
            local kind = v:match '^%D*'
            local list = kinds[kind] or {}
            kinds[kind] = list
            table.insert(list, v)
        end
    end
    local count = ncurses.COLORS
    local assignment = {[''] = draw.muted}
    for _, list in pairs(kinds) do
        table.sort(list, version_less)
        for i, v in ipairs(list) do
            -- age: 0 for the newest, 1 for the oldest
            local age = #list == 1 and 0 or (#list - i) / (#list - 1)
            local red = math.floor(math.min(1, 2 * age) * 255 + 0.5)
            local green = math.floor(math.min(1, 2 - 2 * age) * 255 + 0.5)
            local color = colors.rgb(red << 16 | green << 8, count)
            assignment[v] = function(w) ncurses.colorset(color, nil, w) end
        end
    end
    return assignment
end

local function in_rotation(topo, region, a1, a2)
    local ips = topo.rotations[region] or {}
    return (a1 and ips[a1]) or (a2 and ips[a2])
end

local function render_rotation(win, topo, region, addr, str)
    if not addr then
        win:waddstr ' '
    elseif in_rotation(topo, region, addr) then
        draw.yellow(win)
        win:waddstr(str)
        draw.normal(win)
    else
        win:waddstr(str)
    end
end

local function orderings(topo, info)
    local function by(key)
        return function(x, y)
            local a, b = key(x), key(y)
            return a < b or a == b and x.name < y.name
        end
    end
    return {
        name = function(x, y) return x.name < y.name end,
        load1 = by(function(r) return r.load[1] end),
        load5 = by(function(r) return r.load[5] end),
        load15 = by(function(r) return r.load[15] end),
        region = by(function(r) return (info[r.name] or {}).region or '' end),
        conns = by(function(r) return topo.population[r.name] or -1 end),
        version = function(x, y)
            local a, b = topo.versions[x.name] or '', topo.versions[y.name] or ''
            if a == b then return x.name < y.name end
            return version_less(a, b)
        end,
        uptime = by(function(r) return topo.uptimes[r.name] or '' end),
        uplink = by(function(r) return topo.upstream[r.name] or '' end),
    }
end


-- The cells of the columns after the averages
local graph_cells <const> = 62
local version_cells <const> = 18
local startup_cells <const> = 19

-- A server's name as its column shows it: before the first dot
local function short_name(name)
    return scrub((name:gsub('%..*', '', 1)))
end

-- Whether the filter matches a server: its name, alias, region or version
local function matches(name, info, version, pattern)
    if pattern == nil then return true end
    for _, text in ipairs {name, info.alias or '', info.region or '', version or ''} do
        if matching.safematch(text, pattern) then return true end
    end
    return false
end

-- A column's heading, a button that sorts by it, padded to its cells
-- (right-aligned when `right`), then `gap` spaces, the first of them ▲ or
-- ▼ when the rows are sorted by it
local function sort_heading(ctx, win, text, cells, ordering, gap, right)
    local vs = ctx.vs
    local active = ordering == (vs.ordering or 'name')
    ctx.add_button(win, draw.cell(text, cells, right), function()
        if active then
            vs.descending = not vs.descending
        else
            vs.ordering = ordering
            vs.descending = false
        end
    end, true)
    if active then
        win:waddstr(vs.descending and '▼' or '▲', string.rep(' ', gap - 1))
    else
        win:waddstr(string.rep(' ', gap))
    end
end

local function render_heading(ctx, win, spec, cells, has_versions, has_uptimes, has_flags)
    draw.heading(win)
    ctx.keep_heading(win)
    sort_heading(ctx, win, 'Server', cells.name, 'name', 1)
    sort_heading(ctx, win, '1m', 5, 'load1', 1, true)
    sort_heading(ctx, win, '5m', 5, 'load5', 1, true)
    sort_heading(ctx, win, '15m', 5, 'load15', 1, true)
    win:waddstr(draw.cell(spec.graph, graph_cells), ' Mn  ')
    sort_heading(ctx, win, 'Region', cells.region + 3, 'region', 2)
    win:waddstr 'AF  '
    sort_heading(ctx, win, 'Conns', 5, 'conns', 2, true)
    -- two spaces before a version or startup, one before the flags
    sort_heading(ctx, win, 'Up', 2, 'uplink', (has_versions or has_uptimes) and 2 or 1)
    if has_versions then
        sort_heading(ctx, win, 'Version', version_cells, 'version', has_uptimes and 2 or 1)
    end
    if has_uptimes then
        sort_heading(ctx, win, 'Startup', startup_cells, 'uptime', 1)
    end
    if has_flags then win:waddstr 'Flags' end
    win:waddstr '\n'
    draw.normal(win)
end

local function render_row(ctx, win, row, cells, topo, servers, columns)
    local name = row.name
    local info = servers.servers[name] or {}

    -- a server in the main rotation is yellow, its averages too
    local _, x = ncurses.getyx(win)
    if in_rotation(topo, 'MAIN', info.ipv4, info.ipv6) then draw.yellow(win) end
    talk.draw_name(ctx, win, ctx.net, name, draw.cut(short_name(name), cells.name))
    draw.pad_from(win, x, cells.name)
    win:waddstr ' '
    dashboard.draw_load(win, row.load)
    draw.normal(win)
    win:waddstr ' '

    render_rotation(win, topo, 'MAIN', info.ipv4, '4')
    render_rotation(win, topo, 'MAIN', info.ipv6, '6')
    win:waddstr '  '

    local region = info.region
    if region then
        local color = dashboard.color((servers.regions[region] or {}).color)
        if color then color(win) end
    end
    win:waddstr(draw.cell(region and scrub(region) or '', cells.region), ' ')
    draw.normal(win)
    render_rotation(win, topo, region, info.ipv4, '4')
    render_rotation(win, topo, region, info.ipv6, '6')
    win:waddstr '  '

    render_rotation(win, topo, 'IPV4', info.ipv4, '4')
    render_rotation(win, topo, 'IPV6', info.ipv6, '6')
    win:waddstr '  '

    dashboard.add_population(win, topo.population[name])
    win:waddstr '  '

    local link = topo.upstream[name]
    ;(columns.uplink_color[link or ''] or draw.normal)(win)
    -- an alias, or the start of the name: two letters, not cut
    local linktext = (servers.servers[link] or {}).alias or link or '?'
    win:waddstr(string.format('%-2.2s', scrub(linktext)))
    draw.normal(win)

    if columns.has_versions then
        local version = topo.versions[name]
        ;(columns.version_color[version or ''] or draw.normal)(win)
        win:waddstr('  ', draw.cell(scrub(version or '?'), version_cells))
        draw.normal(win)
    end

    if columns.has_uptimes then
        win:waddstr('  ', draw.cell(topo.uptimes[name] or '?', startup_cells))
    end

    for _, flag in ipairs(servers.flags or {}) do
        if in_rotation(topo, flag, info.ipv4, info.ipv6) then
            local color = dashboard.color((servers.regions[flag] or {}).color)
            if color then color(win) end
            win:waddstr(' ' .. flag)
            draw.normal(win)
        else
            for _, expected in ipairs(info.expect or {}) do
                if expected == flag then
                    draw.red(win)
                    win:waddstr(' ' .. flag)
                    draw.normal(win)
                end
            end
        end
    end

    win:waddstr ' '
    if topo.drains[name] then
        draw.yellow(win)
        draw.reversevideo(win)
        win:waddstr 'D'
        draw.normal(win)
    end
    if topo.sheds[name] then
        draw.red(win)
        draw.reversevideo(win)
        win:waddstr 'S'
        draw.normal(win)
    end
    win:waddstr '\n'
end

local function make_view(spec)
    return {
        id = spec.id,
        title = spec.id,
        scope = 'net',
        feature = 'snotice',
        document = true,
        wide = true,

        render = function(ctx, win)
            local S = dashboard.stores(ctx, win)
            if not S then return end
            local topo = dashboard.topology(ctx)
            local servers = manager.servers(ctx.net)
            ---@cast servers -nil the stores exist, so the network does
            local tracker = S.trackers[spec.tracker]
            local vs = ctx.vs
            local pattern = control.filter(ctx.id)

            local rows = {}
            local cells = {name = 0, region = 3}
            for server, avg in pairs(tracker.detail) do
                local info = servers.servers[server] or {}
                if matches(server, info, topo.versions[server], pattern) then
                    table.insert(rows, {name = server, load = avg})
                    cells.name = math.max(cells.name, draw.width(short_name(server)))
                    if info.region then
                        cells.region = math.max(cells.region, draw.width(scrub(info.region)))
                    end
                end
            end
            -- the heading's ▲ fits in the gap after the name
            cells.name = math.max(cells.name, draw.width 'Server')

            local by = orderings(topo, servers.servers)
            local order = by[vs.ordering or 'name'] or by.name
            if vs.descending then
                local forward = order
                order = function(x, y) return forward(y, x) end
            end
            table.sort(rows, order)

            local columns = {
                has_versions = next(topo.versions) ~= nil,
                has_uptimes = next(topo.uptimes) ~= nil,
                version_color = version_colors(topo.versions),
                uplink_color = make_colors(topo.upstream),
            }
            render_heading(ctx, win, spec, cells, columns.has_versions, columns.has_uptimes,
                servers.flags ~= nil)
            for _, row in ipairs(rows) do
                render_row(ctx, win, row, cells, topo, servers, columns)
            end
            if not rows[1] then
                draw.muted(win)
                win:waddstr(spec.empty, '\n')
                draw.normal(win)
            end
        end,

        status = function(ctx, win)
            -- as render: nothing to show without a network that has snotice
            if not (ctx.net and manager.enabled(ctx.net, 'snotice')) then return end
            dashboard.load_status(ctx, win, spec.id == 'connload' and 'cliconn' or 'cliexit', spec.tracker)
            local n = 0
            for _, v in pairs(dashboard.topology(ctx).population) do n = n + v end
            ctx.fragment(win)
            draw.magenta(win)
            dashboard.add_population(win, n)
            draw.normal(win)
        end,
    }
end

return {
    make_view {
        id = 'connload',
        tracker = 'conn',
        graph = 'Connections in the last minute',
        empty = 'No server has reported a connection',
    },
    make_view {
        id = 'exitload',
        tracker = 'exit',
        graph = 'Exits in the last minute',
        empty = 'No server has reported an exit',
    },
}
