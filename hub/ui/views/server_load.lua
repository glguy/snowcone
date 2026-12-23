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
-- Click a column's heading to sort by it, again to reverse, and once more
-- for the order by name; ▲ or ▼ follows the one sorted by. A server with
-- nothing in the column comes last. The filter matches a server's name,
-- alias, region or version.
--
-- View state: scroll, hscroll, filter, sorts (ui/table.lua).

local colors    <const> = require 'hub.ui.colors'
local control   <const> = require 'hub.ui.control'
local dashboard <const> = require 'hub.ui.views.dashboard'
local draw      <const> = require 'hub.ui.draw'
local manager   <const> = require 'hub.net.manager'
local matching  <const> = require 'hub.lib.matching'
local scrub     <const> = require 'hub.lib.scrub'
local tables    <const> = require 'hub.ui.table'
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

-- A column of a server's addresses, yellow 4 and 6 for those in the
-- rotations of the regions regions_of(row) gives, a space for one it
-- doesn't have
local function address_column(header, regions_of)
    return {
        header = header, gap = 2, unsorted = true,
        cell = function(row)
            local info, topo = row.info, row.topo
            local region4, region6 = regions_of(row)
            local function mark(address, region, digit)
                if not address then return ' ' end
                return {digit, color = in_rotation(topo, region, address) and draw.yellow or nil}
            end
            return {mark(info.ipv4, region4, '4'), mark(info.ipv6, region6, '6')}
        end,
    }
end

-- The cells of a version and a startup, at least and at most
local version_cells <const> = 18
local startup_cells <const> = 19

-- The flags of a server as pieces, a space between them: the rotations it
-- is in, those it is expected in and isn't in red, then D and S as one;
-- nil for none
local function flag_pieces(row)
    local info, servers, topo = row.info, row.servers, row.topo
    local pieces = {}
    local function add(piece)
        if pieces[1] then table.insert(pieces, ' ') end
        table.insert(pieces, piece)
    end
    for _, flag in ipairs(servers.flags or {}) do
        if in_rotation(topo, flag, info.ipv4, info.ipv6) then
            add {flag, color = dashboard.color((servers.regions[flag] or {}).color)}
        else
            for _, expected in ipairs(info.expect or {}) do
                if expected == flag then add {flag, color = draw.red} end
            end
        end
    end
    local drain = topo.drains[row.name] and {'D', color = draw.yellow, reverse = true}
    local shed = topo.sheds[row.name] and {'S', color = draw.red, reverse = true}
    if drain then add(drain) end
    if drain and shed then
        table.insert(pieces, shed)
    elseif shed then
        add(shed)
    end
    return pieces[1] and pieces or nil
end

-- The columns. A row holds its server's name, load and info, and the
-- topology and servers it is drawn from.
local function columns_of(spec)
    local one, five, fifteen, graph = dashboard.load_columns(spec.graph)
    return {
        {
            header = 'Server',
            value = function(row) return row.name end,
            -- before the first dot
            cell = function(row, name) return {{name:match '^[^.]*', color = row.color}} end,
            click = function(row, net) return talk.opener(net, row.name, true) end,
        },
        one, five, fifteen, graph,
        address_column('Mn', function() return 'MAIN', 'MAIN' end),
        {
            header = 'Region', none = '',
            value = function(row) return row.info.region end,
            cell = function(row, region)
                return {{region, color = dashboard.color((row.servers.regions[region] or {}).color)}}
            end,
        },
        -- in its region's rotation
        address_column('', function(row) return row.info.region, row.info.region end),
        address_column('AF', function() return 'IPV4', 'IPV6' end),
        {
            header = 'Conns', right = true, gap = 2, none = '?',
            value = function(row) return row.topo.population[row.name] end,
            cell = function(_, count) return dashboard.population(count) end,
        },
        {
            header = 'Up', gap = 2, none = '?',
            value = function(row) return row.topo.upstream[row.name] end,
            -- an alias, or the start of the name: two letters, not cut
            cell = function(row, link)
                local alias = (row.servers.servers[link] or {}).alias
                return {{string.format('%.2s', scrub(alias or link)), color = row.uplink_color[link]}}
            end,
        },
        {
            header = 'Version', width = version_cells, gap = 2, optional = true, none = '?',
            value = function(row) return row.topo.versions[row.name] end,
            cell = function(row, version)
                return {{draw.cut(scrub(version), version_cells), color = row.version_color[version]}}
            end,
        },
        {
            header = 'Startup', width = startup_cells, optional = true, none = '?',
            value = function(row) return row.topo.uptimes[row.name] end,
            cell = function(_, startup) return {draw.cut(scrub(startup), startup_cells)} end,
        },
        {header = 'Flags', optional = true, unsorted = true, none = '', cell = flag_pieces},
    }
end

-- Whether the filter matches a server: its name, alias, region or version
local function matches(name, info, version, pattern)
    if pattern == nil then return true end
    for _, text in ipairs {name, info.alias or '', info.region or '', version or ''} do
        if matching.safematch(text, pattern) then return true end
    end
    return false
end

local function make_view(spec)
    local columns = columns_of(spec)
    return {
        id = spec.id,
        title = spec.id,
        scope = 'net',
        feature = 'snotice',
        document = true,
        wide = true,
        filter = true,

        render = function(ctx, win)
            local S = dashboard.stores(ctx, win)
            if not S then return end
            local topo = dashboard.topology(ctx)
            local servers = manager.servers(ctx.net)
            ---@cast servers -nil the stores exist, so the network does
            local tracker = S.trackers[spec.tracker]
            local pattern = control.filter(ctx.id)

            local version_color = version_colors(topo.versions)
            local uplink_color = make_colors(topo.upstream)
            -- the filter takes an alias too, and not a count or a rate
            local rows = dashboard.load_rows(tracker, function(name)
                return matches(name, servers.servers[name] or {}, topo.versions[name], pattern)
            end)
            for _, row in ipairs(rows) do
                local info = servers.servers[row.name] or {}
                row.info, row.topo, row.servers = info, topo, servers
                row.version_color, row.uplink_color = version_color, uplink_color
                -- one in the main rotation is yellow, its rates too
                row.color = in_rotation(topo, 'MAIN', info.ipv4, info.ipv6) and draw.yellow or nil
            end
            local shown = tables.draw(ctx, win, {
                columns = columns, rows = rows, sort = {column = 1, descending = false},
            })
            if shown == 0 then dashboard.empty(ctx, win, spec.empty) end
        end,

        status = function(ctx, win)
            -- as render: nothing to show without a network that has snotice
            if not (ctx.net and manager.enabled(ctx.net, 'snotice')) then return end
            dashboard.load_status(ctx, win, spec.id == 'connload' and 'cliconn' or 'cliexit', spec.tracker)
            local n = 0
            for _, v in pairs(dashboard.topology(ctx).population) do n = n + v end
            ctx.fragment(win)
            dashboard.draw_population(win, n, draw.magenta)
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
