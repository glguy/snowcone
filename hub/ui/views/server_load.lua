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

-- A column's text for a server's addresses: 4 and 6, a space for one it
-- doesn't have
local function address_text(info)
    return (info.ipv4 and '4' or ' ') .. (info.ipv6 and '6' or ' ')
end

-- Draw address_text, yellow for an address in its rotation
local function paint_addresses(win, topo, info, region4, region6)
    for _, a in ipairs {{info.ipv4, region4, '4'}, {info.ipv6, region6, '6'}} do
        if a[1] and in_rotation(topo, a[2], a[1]) then draw.yellow(win) end
        win:waddstr(a[1] and a[3] or ' ')
        draw.normal(win)
    end
end

-- The cells of a version and a startup, at least and at most
local version_cells <const> = 18
local startup_cells <const> = 19

-- A server's name as its column shows it: before the first dot
local function short_name(name)
    return (name:gsub('%..*', '', 1))
end

-- The flags of a server as pieces {text, color, reversed}, those of
-- rotations each its own word, then D and S as one
local function flags_of(row)
    local info, servers, topo = row.info, row.servers, row.topo
    local flags = {}
    for _, flag in ipairs(servers.flags or {}) do
        if in_rotation(topo, flag, info.ipv4, info.ipv6) then
            table.insert(flags, {flag, dashboard.color((servers.regions[flag] or {}).color)})
        else
            for _, expected in ipairs(info.expect or {}) do
                if expected == flag then table.insert(flags, {flag, draw.red}) end
            end
        end
    end
    local drained = topo.drains[row.name]
    if drained then table.insert(flags, {'D', draw.yellow, true}) end
    if topo.sheds[row.name] then table.insert(flags, {'S', draw.red, true, joined = drained}) end
    return flags
end

-- The columns. A row holds its server's name, load and info, and the
-- topology and servers it is drawn from.
local function columns_of(spec)
    local one, five, fifteen, graph = dashboard.load_columns(spec.graph)
    return {
        {
            header = 'Server',
            text = function(row) return short_name(row.name) end,
            paint = function(win, row)
                if row.color then row.color(win) end
                win:waddstr(scrub(short_name(row.name)))
                draw.normal(win)
            end,
            click = function(row, net) return talk.opener(net, row.name, true) end,
        },
        one, five, fifteen, graph,
        {
            header = 'Mn', gap = 2, unsorted = true,
            text = function(row) return address_text(row.info) end,
            paint = function(win, row) paint_addresses(win, row.topo, row.info, 'MAIN', 'MAIN') end,
        },
        {
            -- the region, then its rotation's addresses in a column
            header = 'Region', gap = 2,
            text = function(row)
                return draw.cell(scrub(row.info.region or ''), row.region_cells) .. ' ' .. address_text(row.info)
            end,
            key = function(row)
                if not row.info.region then return false end
                return tables.text_key(row.info.region)
            end,
            paint = function(win, row)
                local region = row.info.region
                local color = region and dashboard.color((row.servers.regions[region] or {}).color)
                if color then color(win) end
                win:waddstr(draw.cell(scrub(region or ''), row.region_cells), ' ')
                draw.normal(win)
                paint_addresses(win, row.topo, row.info, region, region)
            end,
        },
        {
            header = 'AF', gap = 2, unsorted = true,
            text = function(row) return address_text(row.info) end,
            paint = function(win, row) paint_addresses(win, row.topo, row.info, 'IPV4', 'IPV6') end,
        },
        {
            header = 'Conns', right = true, gap = 2, none = '?',
            text = function(row)
                local users = row.topo.population[row.name]
                return users and tostring(users)
            end,
            key = function(row) return row.topo.population[row.name] end,
            paint = function(win, row) dashboard.add_population(win, row.topo.population[row.name], 0) end,
        },
        {
            header = 'Up', gap = 2, none = '?',
            -- an alias, or the start of the name: two letters, not cut
            text = function(row)
                local link = row.topo.upstream[row.name]
                return link and string.format('%.2s', scrub((row.servers.servers[link] or {}).alias or link))
            end,
            key = function(row) return tables.text_key(row.topo.upstream[row.name]) end,
            paint = function(win, row)
                local link = row.topo.upstream[row.name]
                ;(row.uplink_color[link] or draw.normal)(win)
                win:waddstr(string.format('%.2s', scrub((row.servers.servers[link] or {}).alias or link)))
                draw.normal(win)
            end,
        },
        {
            header = 'Version', width = version_cells, gap = 2, optional = true, none = '?',
            text = function(row)
                local version = row.topo.versions[row.name]
                return version and draw.cut(scrub(version), version_cells)
            end,
            key = function(row) return tables.text_key(row.topo.versions[row.name]) end,
            paint = function(win, row)
                local version = row.topo.versions[row.name]
                ;(row.version_color[version] or draw.normal)(win)
                win:waddstr(draw.cut(scrub(version), version_cells))
                draw.normal(win)
            end,
        },
        {
            header = 'Startup', width = startup_cells, optional = true, none = '?',
            text = function(row)
                local uptime = row.topo.uptimes[row.name]
                return uptime and draw.cut(uptime, startup_cells)
            end,
        },
        {
            header = 'Flags', optional = true, unsorted = true, none = '',
            text = function(row)
                local text = ''
                for _, flag in ipairs(flags_of(row)) do
                    text = text .. ((text == '' or flag.joined) and '' or ' ') .. flag[1]
                end
                return text ~= '' and text or nil
            end,
            paint = function(win, row)
                for i, flag in ipairs(flags_of(row)) do
                    if i > 1 and not flag.joined then win:waddstr ' ' end
                    if flag[2] then flag[2](win) end
                    if flag[3] then draw.reversevideo(win) end
                    win:waddstr(flag[1])
                    draw.normal(win)
                end
            end,
        },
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
            local rows = {}
            local region_cells = 3
            for name, avg in pairs(tracker.detail) do
                local info = servers.servers[name] or {}
                if matches(name, info, topo.versions[name], pattern) then
                    table.insert(rows, {
                        name = name, load = avg, info = info, topo = topo, servers = servers,
                        version_color = version_color, uplink_color = uplink_color,
                        -- one in the main rotation is yellow, its rates too
                        color = in_rotation(topo, 'MAIN', info.ipv4, info.ipv6) and draw.yellow or nil,
                    })
                    region_cells = math.max(region_cells, draw.width(scrub(info.region or '')))
                end
            end
            for _, row in ipairs(rows) do row.region_cells = region_cells end
            dashboard.draw_table(ctx, win, columns, rows)
            if not rows[1] then
                dashboard.empty(ctx, win, spec.empty)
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
