-- What the client is doing and holding, for a developer who wants to know
-- where the memory is going: the process, tasks, native resources, errors,
-- and how full every store is. Counts only; Lua can't size a value, and
-- shared messages would be counted twice anyway. A ring that is full is
-- normal; a count that keeps growing is the thing to investigate.
--
-- Sections, each heading kept on the top row while its rows scroll: the
-- client (its GC chip collects garbage now), its tasks, longest waiting
-- first, and its stores, a row per network and kind.
--
-- View state: scroll.

local clock      <const> = require 'hub.runtime.clock'
local common     <const> = require 'hub.features.common'
local control    <const> = require 'hub.ui.control'
local draw       <const> = require 'hub.ui.draw'
local fields     <const> = require 'hub.ui.fields'
local loader     <const> = require 'hub.runtime.loader'
local log        <const> = require 'hub.runtime.log'
local manager    <const> = require 'hub.net.manager'
local matching   <const> = require 'hub.lib.matching'
local numerics   <const> = require 'hub.lib.numerics'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local pretty     <const> = require 'pl.pretty'
local resources  <const> = require 'hub.runtime.resources'
local scrub      <const> = require 'hub.lib.scrub'
local task       <const> = require 'hub.runtime.task'

local numeric_names = {}
for name, n in pairs(numerics) do numeric_names[n] = name end

local function count(t)
    local n = 0
    for _ in pairs(t or {}) do n = n + 1 end
    return n
end

local function ring(om)
    return string.format('%d/%d', OrderedMap.size(om), om.max)
end

-- What a task is waiting for, in a few words; its column cuts it
local function waiting_on(t)
    if t.wait == 'irc' then
        local names = {}
        for command in pairs(t.commands or {}) do
            table.insert(names, numeric_names[command] or tostring(command))
        end
        table.sort(names)
        return 'irc ' .. table.concat(names, ' ')
    elseif t.wait == 'event' then
        return 'event ' .. tostring(t.topic)
    end
    return t.wait or 'running'
end

local heading <const> = fields.heading
local label   <const> = fields.label
local key     <const> = fields.key

-- Sorted "name count" pairs, largest first, at most `limit`
local function top(counts, limit)
    local list = {}
    for k, v in pairs(counts) do table.insert(list, {k, v}) end
    table.sort(list, function(a, b)
        if a[2] ~= b[2] then return a[2] > b[2] end
        return a[1] < b[1]
    end)
    local parts = {}
    for i = 1, math.min(limit, #list) do
        table.insert(parts, scrub(tostring(list[i][1])) .. ' ' .. list[i][2])
    end
    if #list > limit then table.insert(parts, '…') end
    return table.concat(parts, ', ')
end

-- Whether a network holds more than startup made for it: an empty
-- console and notice stores with only the configured watches. A shelved,
-- idle network holds no more until /addwatch@ or /talk@ adds something.
local function beyond_startup(id, rec)
    if rec.irc or OrderedMap.size(rec.console) > 0 then return true end
    if common.get_state('topology', id) or common.get_state('chat', id) then return true end
    local sn = common.get_state('snotice', id)
    if sn then
        for _, om in ipairs {sn.users, sn.exits, sn.klines, sn.new_channels} do
            if OrderedMap.size(om) > 0 then return true end
        end
        for _, watch in ipairs(sn.watches) do
            if not watch.from_config then return true end
        end
    end
    return false
end

-- One row per network and store family: {net, store, key, value, ...}
local function store_rows()
    local rows = {}
    local function row(...) table.insert(rows, {...}) end

    local S = HUB.state
    local muted = 0
    for _, m in pairs(S.features.notify.muted) do muted = muted + count(m) end
    row('-', 'client', 'status log', ring(S.log),
        'plugins', count(S.features.plugins), 'notified buffers', muted)

    for _, id in ipairs(control.net_ids()) do
        local rec = S.nets[id]
        -- a shelved network shown only while it holds something
        if rec.shelved and rec.phase == 'idle' and not beyond_startup(id, rec) then
            goto continue
        end
        row(id, 'console', 'ring', ring(rec.console))

        if rec.irc then
            row(id, 'irc', 'users', count(rec.irc.users), 'channels', count(rec.irc.channels),
                'batches', count(rec.irc.batches))
        end

        local sn = common.get_state('snotice', id)
        if sn then
            local ranges = 0
            for _, tracker in pairs(sn.net_trackers) do ranges = ranges + count(tracker) end
            -- what the rings' entries hold
            local ban_nicks, flagged = 0, 0
            for entry in OrderedMap.each(sn.klines) do ban_nicks = ban_nicks + count(entry.nicks or {}) end
            for entry in OrderedMap.each(sn.new_channels) do flagged = flagged + #(entry.channels or {}) end
            row(id, 'snotice', 'users', ring(sn.users), 'exits', ring(sn.exits), 'bans', ring(sn.klines),
                'channels', ring(sn.new_channels), 'watches', #sn.watches, 'ranges', ranges)
            row(id, 'snotice', 'ban nicks', ban_nicks, 'flagged channels', flagged)
        end

        local topo = common.get_state('topology', id)
        if topo then
            row(id, 'topology', 'servers', count(manager.servers(id).servers), 'mapped', count(topo.population),
                'links', count(topo.links), 'versions', count(topo.versions))
        end

        local chat = common.get_state('chat', id)
        if chat then
            local messages = 0
            for _, buffer in pairs(chat.buffers) do messages = messages + OrderedMap.size(buffer.messages) end
            local pending = 0
            for _, entries in pairs(chat.pending) do pending = pending + count(entries) end
            row(id, 'chat', 'buffers', count(chat.buffers), 'messages', messages,
                'awaiting replies', pending, 'closing', count(chat.closing))
        end
        ::continue::
    end
    return rows
end

return {
    id = 'client',
    title = 'client',
    scope = 'global',
    document = true,

    render = function(ctx, win)
        ctx.keep_heading(win, heading(win, 'Client'))

        label(win, 'process')
        win:waddstr(_VERSION)
        key(win, 'memory')
        win:waddstr(pretty.number(collectgarbage 'count' * 1024, 'M'), ' ')
        ctx.add_chip(win, 'GC', function() collectgarbage() end)
        key(win, 'up')
        win:waddstr(draw.duration(clock.uptime()))
        key(win, 'filters')
        win:waddstr(matching.kind, '\n')

        label(win, 'code')
        key(win, 'generation')
        win:waddstr(tostring(HUB.current.id))
        key(win, 'config')
        win:waddstr(scrub(HUB.current.config.file or '?'))
        local last = loader.last_reload()
        if last then
            key(win, 'last load')
            win:waddstr(os.date('%H:%M:%S', last.at), ' ')
            if last.ok then
                draw.green(win)
                win:waddstr 'ok'
            else
                draw.red(win)
                win:waddstr('failed: ', scrub(last.error or '?'))
            end
            draw.normal(win)
        end
        win:waddstr '\n'

        -- resources by kind, and by owner
        local kinds, owners = {}, {}
        for _, entry in resources.each() do
            kinds[entry.kind] = (kinds[entry.kind] or 0) + 1
            owners[entry.owner] = (owners[entry.owner] or 0) + 1
        end
        label(win, 'resources')
        win:waddstr(next(kinds) and top(kinds, 8) or 'none', '\n')
        if next(owners) then
            label(win, 'owners')
            win:waddstr(top(owners, 6), '\n')
        end

        local errors = log.errors()
        label(win, 'errors')
        if errors.total > 0 then
            draw.red(win)
            win:waddstr(tostring(errors.total))
            draw.normal(win)
            win:waddstr('  ', top(errors.by_origin, 5))
        else
            win:waddstr '0'
        end
        win:waddstr '\n'

        -- tasks, longest waiting first
        local tasks = task.list()
        local now = clock.now()
        table.sort(tasks, function(a, b) return (a.wait_since or now) < (b.wait_since or now) end)
        ctx.keep_heading(win, heading(win, string.format('Tasks (%d)', #tasks)))
        if tasks[1] then
            draw.heading(win)
            win:waddstr('  ', draw.cell('Network', 10), ' ', draw.cell('Task', 20), ' ',
                draw.cell('Waiting for', 46), ' For\n')
            draw.normal(win)
        else
            draw.muted(win)
            win:waddstr '  none\n'
            draw.normal(win)
        end
        for _, t in ipairs(tasks) do
            win:waddstr('  ', draw.cell(t.net or '-', 10), ' ', draw.cell(scrub(t.name), 20), ' ')
            draw.cyan(win)
            win:waddstr(draw.cell(scrub(waiting_on(t)), 46))
            draw.normal(win)
            if t.wait_since then
                win:waddstr(' ', draw.duration(now - t.wait_since))
            end
            win:waddstr '\n'
        end

        ctx.keep_heading(win, heading(win, 'Stores (entries, or used/capacity)'))
        draw.heading(win)
        win:waddstr('  ', draw.cell('Network', 10), ' ', draw.cell('Store', 9), '  Counts\n')
        draw.normal(win)
        for _, r in ipairs(store_rows()) do
            draw.bold(win)
            win:waddstr('  ', draw.cell(scrub(r[1]), 10), ' ')
            draw.bold_(win)
            draw.blue(win)
            win:waddstr(string.format('%-9s', r[2]))
            draw.normal(win)
            for i = 3, #r, 2 do
                key(win, r[i])
                win:waddstr(tostring(r[i + 1]))
            end
            win:waddstr '\n'
        end
    end,
}
