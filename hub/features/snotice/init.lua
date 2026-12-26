-- Server notices on networks with the snotice feature: update the stores
-- (snotice/stores.lua) from each (net/snote parses them) and emit `snote`
-- and `snote.<name>` with the network id.
--
-- On becoming an operator it asks for the notices it reads (the
-- network's snomask, else the ircd's default). TESTMASK replies set the
-- counts of the tracked address ranges, which are asked for again on
-- every netsplit and netjoin. The servers file's servers get a row in the
-- load views, and its net_tracks become trackers kept in step with it.
-- The network's configured watches replace those it made before,
-- keeping their hit counts; /addwatch ones stay. /savewatches writes the
-- network's watches as they are into the configuration file.
--
-- Commands: /addwatch, /editwatch, /delwatch and /savewatches.

local bus      <const> = require 'hub.runtime.bus'
local common   <const> = require 'hub.features.common'
local completion <const> = require 'hub.lib.complete'
local fail     <const> = require 'hub.lib.fail'
local config   <const> = require 'hub.runtime.config'
local config_schema <const> = require 'hub.runtime.config_schema'
local ircd     <const> = require 'hub.net.ircd'
local loadavg  <const> = require 'hub.lib.loadavg'
local log      <const> = require 'hub.runtime.log'
local manager  <const> = require 'hub.net.manager'
local matching <const> = require 'hub.lib.matching'
local N        <const> = require 'hub.lib.numerics'
local NH       <const> = require 'hub.lib.numerics_hybrid'
local nettrack <const> = require 'hub.features.snotice.nettrack'
local snote    <const> = require 'hub.net.snote'
local stores   <const> = require 'hub.features.snotice.stores'
local testmask <const> = require 'hub.features.queries.testmask'
local toml_layout <const> = require 'hub.lib.toml_layout'

local M = {}

local query <const> = common.sender 'snotice'

M.name = 'snotice'

--- What chooses the notices we see after opering, by ircd, unless the
--- network configures `snomask`: Solanum's server notice mask, and the
--- user modes OFTC hybrid sends notices by.
M.default_snomask = {
    [ircd.SOLANUM] = 'BFZbcklnsx',
    [ircd.HYBRID] = 'bcfknrs',
}

--- Parse a message into a notice event for a network, or nil.
function M.parse(net, msg)
    local ev = snote.parse(net, msg)
    if ev then
        ev.net = net
        ev.time = msg.time
        ev.epoch = msg.epoch
        ev.timestamp = msg.timestamp
    end
    return ev
end

--- Ask for the user count of every tracked address range.
function M.sync(net)
    for _, tracker in pairs(stores.get(net).net_trackers) do
        for label in pairs(tracker) do
            query(net, 'TESTMASK', '*@' .. label)
        end
    end
end

-- Replies that matter to the notice stores
local replies = {}

-- After opering, ask for the notices we show
replies[N.RPL_YOUREOPER] = function(net)
    local rec = HUB.state.nets[net]
    local ircd_name = ircd.of(net)
    local modes = rec.cfg.snomask or M.default_snomask[ircd_name]
    if ircd_name == ircd.HYBRID then
        query(net, 'MODE', rec.irc.nick, '+' .. modes:gsub('^%+', ''))
    else
        query(net, 'MODE', rec.irc.nick, '+s', modes)
    end
end

local function testmask_reply(net, msg)
    local total, mask = testmask.count(net, msg)
    if not total then return end
    ---@cast mask -nil a count comes with the mask it counted
    if mask:sub(1, 2) == '*@' then
        nettrack.set(stores.get(net).net_trackers, mask:sub(3), total)
    end
end
replies[N.RPL_TESTMASKGECOS] = testmask_reply
replies[NH.RPL_TESTMASK] = testmask_reply

local function on_message(ev)
    if not manager.enabled(ev.net, M.name) then return end
    local note = M.parse(ev.net, ev.msg)
    if note then
        stores.apply(note)
        bus.emit('snote', note)
        bus.emit('snote.' .. note.name, note)
        if note.name == 'netjoin' or note.name == 'netsplit' then
            M.sync(note.net)
        end
        return
    end
    local h = replies[ev.msg.command]
    if h then h(ev.net, ev.msg) end
end

-- Every known server gets a row in the load views, traffic or not
local function track_servers(net, names)
    local S = stores.get(net)
    for name in pairs(names) do
        loadavg.track(S.trackers.conn, name, 0)
        loadavg.track(S.trackers.exit, name, 0)
    end
end

-- The servers file's servers, and its address ranges to count, made to
-- match the file: trackers it no longer names go, ranges it dropped go,
-- and ranges it keeps keep their counts. Ranges added while opered are
-- counted now; otherwise opering counts them.
local function apply_servers(net)
    local servers = manager.servers(net)
    ---@cast servers -nil snotice is enabled, so the network exists
    track_servers(net, servers.servers)
    local S = stores.get(net)
    local irc = HUB.state.nets[net].irc
    local opered = irc and irc.oper
    local previous = S.net_trackers
    S.net_trackers = {}
    for name, ranges in pairs(servers.net_tracks or {}) do
        local old = previous[name] or {}
        local tracker = {}
        S.net_trackers[name] = tracker
        for _, label in ipairs(ranges) do
            if old[label] then
                tracker[label] = old[label]
            else
                local ok, err = pcall(nettrack.add, S.net_trackers, name, label)
                if not ok then
                    log.add_net(net, 'snotice', 'net_tracks %s: %s', name, err)
                elseif opered then
                    query(net, 'TESTMASK', '*@' .. label)
                end
            end
        end
    end
end

--- Check the watches of a configuration.
---@param cfg table
function M.check_config(cfg)
    for _, net in ipairs(cfg.networks) do
        -- a watch's pattern is a filter pattern (lib/matching.lua)
        for n, watch in ipairs(net.watches or {}) do
            local err = matching.check(watch.pattern)
            if err then
                error(string.format('networks.%s.watches.%d.pattern: %s', net.id, n, err), 0)
            end
        end
    end
end

-- Below, with the configuration's watches
local apply_config

function M.subscribe(sub)
    sub.on('irc.message', on_message)
    sub.on('topology.map', function(ev)
        if manager.enabled(ev.net, M.name) then track_servers(ev.net, ev.population) end
    end)
    sub.on('irc.oper', function(ev)
        if manager.enabled(ev.net, M.name) then M.sync(ev.net) end
    end)
    sub.on('irc.isupport', function(ev)
        if ev.key == 'CASEMAPPING' and manager.enabled(ev.net, M.name) then
            stores.set_casemapping(ev.net, HUB.state.nets[ev.net].irc.casemapping)
        end
    end)
    sub.on('clock.tick', stores.tick)
    -- a network a plugin supplies, or changes, after activation
    sub.on('net.configured', function(ev)
        if manager.enabled(ev.net, M.name) then apply_config(ev.net) end
    end)
    -- a shelved network starts again as at startup
    sub.on('net.discarded', function(ev)
        common.drop_state(M.name, ev.net)
        if not ev.removed and manager.enabled(ev.net, M.name) then apply_config(ev.net) end
    end)
end

-- Watches from configuration ========================================

-- Make a network's configured watches current: configured ones are
-- replaced (keeping hit counts by pattern), /addwatch ones stay.
local function apply_watches(id)
    local S = stores.get(id)
    local hits = {}
    local kept = {}
    for _, watch in ipairs(S.watches) do
        if watch.from_config then
            hits[watch.pattern] = watch.hits
        else
            table.insert(kept, watch)
        end
    end
    local configured = {}
    for i, w in ipairs(HUB.state.nets[id].cfg.watches or {}) do
        if matching.compile(w.pattern) then
            table.insert(configured, {
                pattern = w.pattern,
                color = w.color,
                beep = w.beep,
                flash = w.flash,
                active = w.active,
                hits = hits[w.pattern] or 0,
                from_config = true,
                config_index = i,
                loaded = {pattern = w.pattern, color = w.color, beep = w.beep,
                          flash = w.flash, active = w.active},
            })
        else
            log.add_net(id, 'config', 'bad watch pattern: %s', w.pattern)
        end
    end
    table.move(kept, 1, #kept, #configured + 1, configured)
    S.watches = configured
end

-- What a network's stores start with: the servers file's servers and
-- ranges, and the configured watches
function apply_config(id)
    apply_servers(id)
    apply_watches(id)
end

function M.activate()
    for _, id in ipairs(manager.ids()) do
        if manager.enabled(id, M.name) then apply_config(id) end
    end
end

-- Commands ============================================================

local colors <const> = config_schema.colors

-- A watch's options as typed: each a quoted pattern, its escapes kept
-- for the pattern, or a run of anything but spaces and quotes. Each is
-- {lo, hi, word} or {lo, hi, pattern, closed}, by byte.
local function watch_words(args)
    local words, pos = {}, 1
    while true do
        local lo = args:match('^ *()', pos)
        if lo > #args then break end
        local quote = args:sub(lo, lo)
        if quote == "'" or quote == '"' then
            local i = lo + 1
            while i <= #args and args:sub(i, i) ~= quote do
                i = i + (args:sub(i, i) == '\\' and 2 or 1)
            end
            local closed = i <= #args
            local hi = math.min(i, #args)
            local pattern = args:sub(lo + 1, closed and hi - 1 or hi)
            table.insert(words, {lo = lo, hi = hi, pattern = pattern, closed = closed})
        else
            local hi = (args:find('[ \'"]', lo) or #args + 1) - 1
            table.insert(words, {lo = lo, hi = hi, word = args:sub(lo, hi)})
        end
        pos = words[#words].hi + 1
    end
    return words
end

-- What one option sets: the field and its value, or nil and why not.
-- filter takes the cliconn view's filter.
local switches <const> = {
    beep = {'beep', true}, nobeep = {'beep', false},
    flash = {'flash', true}, noflash = {'flash', false},
}
local function watch_option(ctx, w)
    if w.pattern then
        if not w.closed then return nil, 'unclosed quote: ' .. w.pattern end
        if not matching.compile(w.pattern) then return nil, 'bad pattern: ' .. w.pattern end
        return 'pattern', w.pattern
    elseif w.word == 'filter' then
        local pattern = ctx.filter
        if not pattern or not matching.compile(pattern) then
            return nil, 'the cliconn filter is not a valid pattern'
        end
        return 'pattern', pattern
    elseif switches[w.word] then
        return table.unpack(switches[w.word])
    elseif colors[w.word] then
        return 'color', w.word
    end
    return nil, 'unexpected token: ' .. w.word
end

-- A watch's options, in any order: 'pattern' or filter, a color, [no]beep
-- and [no]flash; a later one setting what an earlier did wins
local function watch_options(ctx, args)
    local watch = {}
    for _, w in ipairs(watch_words(args)) do
        local field, value = watch_option(ctx, w)
        if field == nil then fail.raise(value) end
        watch[field] = value
    end
    return watch
end

-- What each placeholder of /addwatch and /editwatch stands for
local placeholder_fields <const> = {
    ["'pattern'|filter"] = 'pattern', color = 'color', ['[no]beep'] = 'beep', ['[no]flash'] = 'flash',
}

-- The watch a number (read as $i reads one) names on a network with
-- the feature, if any
local function numbered_watch(net, word)
    if not (net and manager.enabled(net, M.name) and word and word:match '^[+-]?%d+$') then return nil end
    local i = math.tointeger(tonumber(word))
    return i and stores.get(net).watches[i]
end

-- A watch's settings, as the options that would set them, by placeholder
local function watch_settings(watch)
    local function switch(value, name)
        if value == nil then return nil end
        return value and name or 'no' .. name
    end
    -- in the quotes that can be typed around it
    local quote = watch.pattern:find("'", 1, true) and not watch.pattern:find('"', 1, true) and '"' or "'"
    return {
        ["'pattern'|filter"] = quote .. watch.pattern .. quote,
        color = watch.color,
        ['[no]beep'] = switch(watch.beep, 'beep'),
        ['[no]flash'] = switch(watch.flash, 'flash'),
    }
end

-- The options as the input line shows them, read as the command reads
-- them: red when one isn't an option, which a pattern or filter stays
-- however the line goes on. Still to come, the options not yet given:
-- for a watch being edited, as it has them now.
local function watch_shape(ctx, rest, slot, before)
    local words, given = {}, {}
    for _, w in ipairs(watch_words(rest)) do
        local field = watch_option(ctx, w)
        if field then given[field] = true end
        local final = w.pattern and w.closed or w.word == 'filter'
        table.insert(words, {lo = w.lo, hi = w.hi, ok = field ~= nil, final = final})
    end
    local watch = numbered_watch(ctx.net, before[1])
    local now = watch and watch_settings(watch) or {}
    local ghosts = {}
    for _, p in ipairs(slot) do
        if not given[placeholder_fields[p.label]] then
            local setting = now[p.label]
            table.insert(ghosts, setting and {label = setting, optional = p.optional, repeats = false} or p)
        end
    end
    return {words = words, ghosts = ghosts}
end

local function addwatch(ctx, args)
    local S = stores.get(ctx.net)
    local watch = watch_options(ctx, args)
    if watch.pattern == nil then
        fail.raise('no watch pattern given')
    end
    watch.active = true
    watch.hits = 0
    table.insert(S.watches, watch)
    log.add_net(ctx.net, 'addwatch', 'Added watch #%d', #S.watches)
end

-- A watch number names one of the network's watches
local function watch_exists(ctx, i, word)
    return i ~= 1 or numbered_watch(ctx.net, word) ~= nil
end

-- The network's watches, by number
local function watch_numbers(ctx)
    local t = {}
    for i in ipairs(stores.get(ctx.net).watches) do table.insert(t, tostring(i)) end
    return t
end

-- Tab on a watch's options: filter, the colors and the switches, but for
-- what the options before it set; nothing in a pattern's quotes
local function complete_options(ctx, before, seed)
    local given = {}
    for _, w in ipairs(watch_words(before)) do
        if w.pattern and not w.closed then return {} end
        local field = watch_option(ctx, w)
        if field then given[field] = true end
    end
    if seed:find '^[\'"]' then return {} end
    local t = {}
    if not given.pattern then table.insert(t, 'filter') end
    if not given.color then
        for color in pairs(colors) do table.insert(t, color) end
    end
    for word, switch in pairs(switches) do
        if not given[switch[1]] then table.insert(t, word) end
    end
    return completion.starting(t, seed)
end

local function editwatch(ctx, id, args)
    local previous = stores.get(ctx.net).watches[id]
    if not previous then
        fail.raise('no such watch: ' .. id)
    end
    -- none changes nothing: the input line showed how it is
    local watch = watch_options(ctx, args)
    if next(watch) == nil then return end
    for k, v in pairs(watch) do previous[k] = v end
    log.add_net(ctx.net, 'editwatch', 'Updated watch #%d', id)
end

-- A watch's fields, in the order a new entry in the file has them
local watch_fields <const> = {'pattern', 'color', 'beep', 'flash', 'active'}
local watch_schema <const> = config_schema.network.fields.watches.elements.fields

-- Whether a field's new value goes into an entry: a new entry has what
-- isn't the default; one from the file changes only where the watch
-- changed since it was loaded, so an override stays out of the file
local function write_field(watch, key)
    local v = watch[key]
    if watch.loaded then
        return v ~= watch.loaded[key]
    end
    return v ~= watch_schema[key].default
end

-- Write the network's watches, in their order, as its `watches` in the
-- configuration file. A configured watch keeps its entry, with its
-- comments, and changes only in what changed since it was loaded. One
-- whose entry the file no longer has where it was refuses the save:
-- the file changed since, and needs /reload first.
local function savewatches(ctx)
    local watches = stores.get(ctx.net).watches
    config.save(function(raw)
        local net
        for _, n in ipairs(raw.networks or {}) do
            if n.id == ctx.net then net = n end
        end
        if not net then
            fail.raise('the configuration file has no network ' .. ctx.net)
        end
        local before = net.watches or {}
        local list = {}
        for _, watch in ipairs(watches) do
            local entry
            if watch.config_index then
                entry = before[watch.config_index]
                if not (entry and watch.loaded and entry.pattern == watch.loaded.pattern) then
                    fail.raise('the watches in the configuration file changed since it was loaded; /reload first')
                end
            else
                entry = toml_layout.table({}, watch_fields)
            end
            for _, key in ipairs(watch_fields) do
                if write_field(watch, key) then
                    entry[key] = watch[key]
                end
            end
            table.insert(list, entry)
        end
        if not list[1] then
            net.watches = nil
        else
            -- into the file's own list, which keeps how it is written
            local into = net.watches or {}
            for i = #into, 1, -1 do into[i] = nil end
            table.move(list, 1, #list, 1, into)
            net.watches = into
        end
    end)
    -- the file has them now: the reload replaces them all
    for _, watch in ipairs(watches) do watch.from_config = true end
    log.add_net(ctx.net, 'savewatches', 'Saved %d watches to %s', #watches, HUB.state.config.file)
end

M.commands = {
    {
        name = 'addwatch', spec = '$r', scope = 'net', feature = 'snotice',
        usage = "'pattern'|filter [color] [[no]beep] [[no]flash]",
        help = 'Mark and alert on connections; the options in any order',
        fn = addwatch,
        shape = watch_shape,
        complete = complete_options,
        manual = {
            text = {
                'Every new connection is checked against the pattern, as /filter checks rows. One that matches '
                    .. 'is marked in the cliconn view, and counted in the watches view.',
                'The watch lasts until snowcone exits; /savewatches keeps it.',
            },
            examples = {
                {"/addwatch 'badbot' yellow beep", 'mark it yellow, and ring the bell'},
                {'/addwatch filter flash', "watch for the cliconn view's filter, and flash the screen"},
            },
            sections = {{
                title = 'Options',
                {"'pattern'", 'the pattern, in single or double quotes'},
                {'filter', "the cliconn view's filter as the pattern"},
                {'color', 'black, red, green, yellow, blue, magenta, cyan or white; red without one'},
                {'beep, flash', 'ring the bell, or flash the screen, at each match'},
            }},
            see = {'watches', 'editwatch', 'delwatch', 'savewatches', 'filter'},
        },
    },
    {
        name = 'editwatch', spec = '$i $R', scope = 'net', feature = 'snotice',
        usage = "number ['pattern'|filter] [color] [[no]beep] [[no]flash]",
        help = 'Change a watch by number; the options in any order',
        fn = editwatch,
        shape = watch_shape,
        exists = watch_exists,
        complete = function(ctx, before, seed)
            local number, options = before:match '^ *(%S+) (.*)$'
            if not number then return completion.starting(watch_numbers(ctx), seed) end
            return complete_options(ctx, options, seed)
        end,
        manual = {
            text = {
                'Only what you give changes. The watches view shows the numbers, and the options are '
                    .. 'those of /addwatch.',
            },
            examples = {
                {'/editwatch 1 cyan nobeep', 'another color, and no bell'},
                {"/editwatch 1 'worsebot'", 'another pattern'},
            },
            see = {'watches', 'addwatch', 'delwatch', 'savewatches'},
        },
    },
    {
        name = 'delwatch', spec = '$i', usage = 'number', scope = 'net', feature = 'snotice',
        help = 'Remove a watch by number',
        exists = watch_exists,
        fn = function(ctx, i)
            local watches = stores.get(ctx.net).watches
            if not watches[i] then
                fail.raise('no such watch: ' .. tostring(i))
            end
            table.remove(watches, i)
        end,
        complete = completion.one_of(watch_numbers),
    },
    {
        name = 'savewatches', spec = '', scope = 'net', feature = 'snotice',
        help = "Write the network's watches into the configuration file",
        fn = savewatches,
    },
}

return M
