-- Ban workflow: stage a K-Line, unkline or undline, see how many users it
-- matches, then send it.
--
-- K-Line reasons and tags come from the network's servers file
-- (runtime/config.lua). Staging sends only queries (TESTMASK, TESTKLINE,
-- TESTLINE, WHO, WHOWAS), each from a task that waits for its reply. OFTC
-- hybrid has no TESTKLINE or MASKTRACE: TESTLINE finds the K-Line that hit
-- a user, and there is no trace by mask.
--
-- KLINE, UNKLINE, UNDLINE and NickServ FREEZE go out only from commit,
-- which the UI calls when the operator confirms.

local bus        <const> = require 'hub.runtime.bus'
local common     <const> = require 'hub.features.common'
local completion <const> = require 'hub.lib.complete'
local fail       <const> = require 'hub.lib.fail'
local ircd       <const> = require 'hub.net.ircd'
local irc_model  <const> = require 'hub.net.irc'
local listing    <const> = require 'hub.features.queries.listing'
local log        <const> = require 'hub.runtime.log'
local lookup     <const> = require 'hub.features.queries.lookup'
local manager    <const> = require 'hub.net.manager'
local masks      <const> = require 'hub.features.oper.masks'
local N          <const> = require 'hub.lib.numerics'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local send       <const> = require 'hub.net.send'
local stores     <const> = require 'hub.features.snotice.stores'
local task       <const> = require 'hub.runtime.task'
local testmask   <const> = require 'hub.features.queries.testmask'

local M = {}

M.name = 'oper'

--- K-Line durations offered by the duration button
M.durations = {'4h', '1d', '3d'}

--- What each kind of ban is called.
M.ban_names = {
    kline = 'K-Line',
    dline = 'D-Line',
    xline = 'X-Line',
    resv = 'RESV',
    kill = 'kill',
}

--- A staged ban. count comes from TESTMASK.
---@class hub.Staged
---@field action 'kline'|'unkline'|'undline'|'unxline'|'unresv'
---@field mask string|nil
---@field nick string|nil
---@field user string|nil
---@field host string|nil
---@field ip string|nil
---@field account string|nil the user's when they connected, * for none
---@field count integer|nil

---@class hub.OperSettings
---@field duration string
---@field reason integer index into the servers file's kline_reasons
---@field tag string|nil
---@field trust_uname boolean
---@field add_freeze boolean
---@field tags string[] extra tags added with /tag

--- A network's ban workflow, state.features.oper[net].
---@class hub.OperState
---@field staged hub.Staged|nil
---@field settings hub.OperSettings

---@return hub.OperState
local function new_state()
    return {
        staged = nil,
        settings = {duration = '1d', reason = 1, tag = nil, trust_uname = false, add_freeze = false, tags = {}},
    }
end

---@param net string
---@return hub.OperState
function M.get(net)
    return common.net_state(M.name, net, new_state)
end

-- t:request for a staging query, logging instead of raising when the
-- network can't send it
---@param t hub.Task
---@return (fun(): hub.Message|nil)|nil
local function try_request(t, commands, ...)
    local ok, replies = task.pcall(t.request, t, commands, 30000, ...)
    if ok then return replies end
    t:log('oper', '%s', replies)
end

-- Durations ===========================================================

local units <const> = {m = 1, h = 60, d = 1440, w = 10080, M = 43200, Y = 525600}

-- No ban lasts longer than this many minutes (a hundred years)
local max_minutes <const> = 100 * units.Y

--- Minutes in a duration like '1d', '4h', '1w 2d', or nil if it doesn't
--- parse or is past a hundred years.
function M.parse_duration(str)
    ---@type integer|nil
    local acc = 0
    local leftover = str:gsub(' *(%d+) *([mhdwMY]) *', function(n, u)
        local count = math.tointeger(tonumber(n))
        if acc and count and count <= max_minutes then
            acc = acc + count * units[u]
        else
            acc = nil
        end
        return ''
    end)
    if leftover == '' and acc and acc <= max_minutes then
        return acc
    end
end

--- A duration in minutes for display: '45m', '1.5 h', '3.0 d'.
function M.pretty_duration(minutes)
    local m = tonumber(minutes)
    if not m then return minutes end
    if m >= 1440 then return string.format('%.1f d', m / 1440) end
    if m >= 60 then return string.format('%.1f h', m / 60) end
    return m .. 'm'
end

-- Reasons and tags ====================================================

-- Offered when the servers file gives no reasons
local default_reasons <const> = {{name = 'banned', reason = 'You are banned.'}}

--- The reasons offered: {name, reason} entries from the servers file, or a
--- default when it gives none (an empty list would leave nothing to send).
function M.reasons(net)
    local reasons = manager.servers(net).kline_reasons
    if type(reasons) ~= 'table' or #reasons == 0 then
        return default_reasons
    end
    return reasons
end

--- The tags offered: the servers file's, then those added with /tag.
function M.tags(net)
    local list = {}
    for _, t in ipairs(manager.servers(net).kline_tags or {}) do
        table.insert(list, t)
    end
    for _, t in ipairs(M.get(net).settings.tags) do
        table.insert(list, t)
    end
    return list
end

--- The K-Line reason text to send, with the tag added.
function M.reason_text(net)
    local settings = M.get(net).settings
    local reasons = M.reasons(net)
    local entry = reasons[settings.reason] or reasons[1]
    local reason = entry.reason
    local tag = settings.tag
    if tag then
        if reason:find '|' then
            reason = reason .. ' %' .. tag
        else
            reason = reason .. '|%' .. tag
        end
    end
    return reason
end

-- Staging =============================================================

-- Stage a ban, replacing what was staged, and say so for the UI
---@param net string
---@param staged hub.Staged
local function stage(net, staged)
    M.get(net).staged = staged
    bus.emit('oper.staged', {net = net, action = staged.action})
end

-- Count the users a staged K-Line matches
---@param t hub.Task
---@param staged hub.Staged
local function count_matches(t, staged)
    local mask = staged.mask
    local replies = try_request(t, {testmask.numeric(t.net)}, 'TESTMASK', mask)
    if not replies then return end
    for msg in replies do
        local count, counted = testmask.count(t.net, msg)
        if count and counted == mask then
            staged.count = count
            return
        end
    end
    t:log('kline', 'no TESTMASK count for %s', mask)
end

--- Stage a K-Line for a user and ask how many users it matches. The
--- account, when known, is kept for FREEZE: by the time it is sent,
--- someone else may have the nick.
function M.prepare_kline(net, nick, user, host, ip, account)
    local O = M.get(net)
    local ok, mask = pcall(masks, user, ip, host, O.settings.trust_uname)
    if not ok then
        log.add_net(net, 'kline', '%s', mask)
        O.staged = nil
        return
    end
    local staged = {action = 'kline', mask = mask, nick = nick, user = user, host = host, ip = ip,
        account = account}
    stage(net, staged)
    task.spawn('kline count', {net = net, owner = M.name}, count_matches, staged)
end

--- Whether a mask is one KLINE takes as typed: a user and a host about
--- a single @, without a nick or spaces.
---@param mask string
---@return boolean
function M.kline_mask(mask)
    local user, host = mask:match '^([^@!%s]+)@([^@!%s]+)$'
    return user ~= nil and host ~= nil
end

--- Stage a K-Line for a user@host mask as given, and ask how many users
--- it matches. No user goes with it, so no FREEZE either.
---@param net string
---@param mask string
function M.stage_kline(net, mask)
    local staged = {action = 'kline', mask = mask}
    stage(net, staged)
    task.spawn('kline count', {net = net, owner = M.name}, count_matches, staged)
end

--- Stage a K-Line for a connection entry from the notice stores.
function M.entry_to_kline(net, entry)
    M.prepare_kline(net, entry.nick, entry.user, entry.host, entry.ip,
        entry.account or entry.connect_account)
end

-- TESTLINE or TESTKLINE a mask, queued with /testline and the rest, which
-- share their replies: the replies, or nil and the reply that said there
-- were none. Other failures are logged.
local function test_quietly(t, command, mask)
    local ok, replies, why, said = task.pcall(listing.test_quietly, t, command, mask)
    if not ok then
        t:log('oper', '%s', replies)
    elseif not replies and not (said and said.command == N.RPL_NOTESTLINE) then
        t:log('unkline', '%s %s: %s', command, mask, why)
    end
    return ok and replies or nil, said
end

-- A K-Line among the replies: "<client> <type> <duration> <mask> :<reason>",
-- type k (temporary, the minutes it has left) or K
local function kline_of(replies)
    for _, msg in ipairs(replies) do
        if msg.command == N.RPL_TESTLINE and (msg[2] == 'k' or msg[2] == 'K') then
            return msg
        end
    end
end

--- Find the K-Line that hit a user the bans store has no ban for:
--- TESTKLINE (TESTLINE on OFTC hybrid) their user@address. The K-Line
--- found is logged as a line that shows it in the ban pane, and emitted
--- as oper.ban_found, which shows it there: the store's entry when it
--- holds the K-Line in force, else one of what the server said, its
--- `tested` the reply.
---@param net string
---@param entry table a cliconn or cliexit entry
function M.find_kline(net, entry)
    if not entry.ip then
        log.add_net(net, 'unkline', 'no address known for %s', entry.nick)
        return
    end
    local probe = entry.user .. '@' .. entry.ip
    task.spawn('kline lookup', {net = net, owner = M.name}, function(t)
        local command = ircd.hybrid(t.net) and 'TESTLINE' or 'TESTKLINE'
        local replies, said = test_quietly(t, command, probe)
        -- throttles (!), D-Lines and the auth block are not K-Lines
        local msg = replies and kline_of(replies)
        if not msg then
            if said and said.command == N.RPL_NOTESTLINE then
                t:log('unkline', 'no K-Line matches %s', probe)
            elseif replies then
                t:log('unkline', 'no K-Line found for %s', probe)
            end
            return
        end
        local mask, reason = msg[4], msg[5]
        if ircd.hybrid(t.net) then
            -- "<reason> | <oper reason>", the oper reason maybe empty: as
            -- Solanum and the notices give it, "<reason>[|<oper reason>]"
            local public, private = reason:match '^(.-) | (.*)$'
            if public then reason = private == '' and public or public .. '|' .. private end
        end
        local S = stores.get(t.net)
        local ban = OrderedMap.lookup(S.klines, 'kline ' .. mask)
        if not ban or ban.ended then
            ban = {
                kind = 'kline',
                mask = mask,
                reason = reason,
                server = msg.source,
                tested = {
                    command = command,
                    minutes = msg[2] == 'k' and math.tointeger(tonumber(msg[3])) or nil,
                    timestamp = msg.timestamp,
                    time = msg.time,
                },
            }
        end
        log.add_detail(t.net, 'ban', {kind = 'ban', data = {entry = ban}}, 'K-Line %s hit %s', mask, entry.nick)
        bus.emit('oper.ban_found', {net = t.net, entry = ban, nick = entry.nick})
    end)
end

--- Stage removing a K-Line by mask (from the bans view), and check with
--- TESTKLINE (TESTLINE on OFTC hybrid) that one still matches it.
function M.stage_unkline(net, mask)
    local staged = {action = 'unkline', mask = mask}
    stage(net, staged)
    task.spawn('unkline check', {net = net, owner = M.name}, function(t)
        local command = ircd.hybrid(t.net) and 'TESTLINE' or 'TESTKLINE'
        local replies, said = test_quietly(t, command, mask)
        if M.get(t.net).staged ~= staged then return end
        local found = replies and kline_of(replies)
        if found then
            -- the server answers with the best match for the mask's
            -- address, which may be another K-Line: the staged one may
            -- be gone, or only hidden behind a narrower one, so it stays
            -- staged with a word of warning
            if found[4]:lower() ~= mask:lower() then
                t:log('unkline', 'no K-Line %s found; %s matches it', mask, found[4])
            end
            return
        end
        -- NOTESTLINE when nothing matches; hybrid's TESTLINE sends the
        -- auth block as a TESTLINE of type I when no ban does. A D-Line
        -- may hide a K-Line, so that leaves it staged.
        local auth = false
        for _, msg in ipairs(replies or {}) do
            auth = auth or msg.command == N.RPL_STATSILINE or msg[2] == 'I'
        end
        if auth or said and said.command == N.RPL_NOTESTLINE then
            t:log('unkline', 'no K-Line matches %s', mask)
            M.get(t.net).staged = nil
        end
    end)
end

--- Stage removing a D-Line by mask.
function M.stage_undline(net, mask)
    stage(net, {action = 'undline', mask = mask})
end

--- Stage removing a ban of a kind the bans store keeps (kline, dline,
--- xline or resv) by its mask.
---@param net string
---@param kind string
---@param mask string
function M.stage_unban(net, kind, mask)
    if kind == 'kline' then
        M.stage_unkline(net, mask)
    elseif kind == 'dline' or kind == 'xline' or kind == 'resv' then
        stage(net, {action = 'un' .. kind, mask = mask})
    else
        error('no unban for ' .. tostring(kind), 2)
    end
end

--- Whether a ban of a kind the bans store keeps can be asked about with
--- test_ban: OFTC hybrid has no TESTGECOS for an X-Line.
---@param net string
---@param kind string
---@return boolean
function M.can_test_ban(net, kind)
    if kind == 'xline' then return not ircd.hybrid(net) end
    return kind == 'kline' or kind == 'dline' or kind == 'resv'
end

--- Ask the server what it holds of a ban, shown as /testkline and the
--- rest show it: TESTKLINE a K-Line's or D-Line's mask (TESTLINE on OFTC
--- hybrid), TESTGECOS an X-Line's, TESTLINE a RESV's channel, or its nick
--- as nick!*@*, which is how TESTLINE looks for one.
---@param net string
---@param kind string
---@param mask string
---@return hub.Task
function M.test_ban(net, kind, mask)
    local opts = {net = net, owner = M.name}
    if kind == 'kline' or kind == 'dline' then
        if ircd.hybrid(net) then
            return task.spawn('testline', opts, listing.testline, mask)
        end
        return task.spawn('testkline', opts, listing.testkline, mask)
    elseif kind == 'xline' then
        return task.spawn('testgecos', opts, listing.testgecos, mask)
    elseif kind == 'resv' then
        if not irc_model.is_channel_name(irc_model.of(net), mask) then
            mask = mask .. '!*@*'
        end
        return task.spawn('testline', opts, listing.testline, mask)
    end
    error('no test for ' .. tostring(kind), 2)
end

function M.cancel(net)
    M.get(net).staged = nil
end

--- The staged action is complete enough to send.
function M.ready(net)
    local staged = M.get(net).staged
    return staged ~= nil and staged.mask ~= nil
end

--- Whether the staged action can go out now: complete, and connected as
--- an operator, whom alone the server takes it from.
---@param net string
---@return boolean
function M.can_send(net)
    local irc = manager.connected(net)
    return irc ~= nil and irc.oper == true and M.ready(net)
end

--- The account to freeze with a staged K-Line: when freezing is on, a tag
--- is chosen and the user staged connected with an account.
function M.freeze_account(net)
    local O = M.get(net)
    local staged = O.staged
    if staged and staged.action == 'kline' and O.settings.add_freeze and O.settings.tag
        and staged.account ~= '*'
    then
        return staged.account
    end
end

--- MASKTRACE the staged mask, to see who it would hit, in the detail
--- pane.
function M.trace(net)
    local staged = M.get(net).staged
    if staged and staged.mask then
        if ircd.hybrid(net) then
            log.add_net(net, 'oper', 'OFTC hybrid has no MASKTRACE')
        else
            task.spawn('masktrace', {net = net, owner = M.name}, listing.masktrace, staged.mask)
        end
    end
end

--- Send the staged action.
function M.commit(net)
    local O = M.get(net)
    local staged = O.staged
    if not (staged and staged.mask) then
        fail.raise('nothing ready to send')
    end
    if staged.action == 'kline' then
        local freeze = M.freeze_account(net)
        send.send(net, 'KLINE', M.parse_duration(O.settings.duration), staged.mask, M.reason_text(net))
        if freeze then
            send.send(net, 'NS', 'FREEZE', freeze, 'ON', '%' .. O.settings.tag)
        end
    elseif staged.action == 'unkline' then
        send.send(net, 'UNKLINE', staged.mask)
    elseif staged.action == 'undline' then
        send.send(net, 'UNDLINE', staged.mask)
    elseif staged.action == 'unxline' then
        send.send(net, 'UNXLINE', staged.mask)
    elseif staged.action == 'unresv' then
        send.send(net, 'UNRESV', staged.mask)
    end
    O.staged = nil
end

-- Settings ============================================================

--- Step through the offered durations (backwards when shifted).
function M.cycle_duration(net, back)
    local settings = M.get(net).settings
    local i = 0
    for k, d in ipairs(M.durations) do
        if d == settings.duration then i = k end
    end
    settings.duration = M.durations[(i + (back and -2 or 0)) % #M.durations + 1]
end

function M.cycle_reason(net, back)
    local settings = M.get(net).settings
    local n = #M.reasons(net)
    settings.reason = (settings.reason + (back and -2 or 0)) % n + 1
end

--- Step through the tags and no tag.
function M.cycle_tag(net, back)
    local settings = M.get(net).settings
    local tags = M.tags(net)
    local i = 0
    for k, t in ipairs(tags) do
        if t == settings.tag then i = k end
    end
    i = (i + (back and -1 or 1)) % (#tags + 1)
    settings.tag = tags[i]
end

--- Turn adding a NickServ FREEZE to K-Lines on or off.
function M.toggle_freeze(net)
    local settings = M.get(net).settings
    settings.add_freeze = not settings.add_freeze
end

--- Toggle trusting unidented usernames, restaging a staged K-Line.
function M.toggle_trust(net)
    local O = M.get(net)
    O.settings.trust_uname = not O.settings.trust_uname
    local staged = O.staged
    if staged and staged.action == 'kline' and staged.user then
        M.prepare_kline(net, staged.nick, staged.user, staged.host, staged.ip, staged.account)
    end
end

-- Events ==============================================================

function M.subscribe(sub)
    sub.on('net.discarded', function(ev) common.drop_state(M.name, ev.net) end)
    -- a K-Line staged without its count is counted once we can ask again
    sub.on('irc.oper', function(ev)
        local O = common.get_state(M.name, ev.net)
        local staged = O and O.staged
        if staged and staged.action == 'kline' and staged.count == nil then
            task.spawn('kline count', {net = ev.net, owner = M.name}, count_matches, staged)
        end
    end)
end

-- Commands ============================================================

-- Find a user that isn't in the connection store and stage a K-Line;
-- without an address the mask comes from a gateway cloak or fails
local function kline_lookup(t, nick)
    local found, err = lookup(t, nick)
    if not found then return t:log('kline', '%s', err) end
    M.prepare_kline(t.net, found.nick, found.user, found.host, found.ip)
end

-- The nick's connection in the store, if it holds one
local function connection_of(net, nick)
    return manager.enabled(net, 'snotice') and OrderedMap.lookup(stores.get(net).users, nick) or nil
end

--- Whether kline_nick can stage a K-Line for a nick now: one the
--- connection store holds can be staged while the network is down, and is
--- counted later; a lookup needs the connection.
---@param net string
---@param nick string
---@return boolean
function M.can_kline_nick(net, nick)
    return manager.enabled(net, M.name)
        and (manager.connected(net) ~= nil or connection_of(net, nick) ~= nil)
end

--- Stage a K-Line for a nick: from the connection store when it holds
--- the nick, else from a lookup.
---@param net string
---@param nick string
function M.kline_nick(net, nick)
    local entry = connection_of(net, nick)
    if entry then
        M.entry_to_kline(net, entry)
    else
        task.spawn('kline lookup', {net = net, owner = M.name}, kline_lookup, nick)
    end
end

local oper_command <const> = common.net_command(M.name)

M.commands = {
    oper_command('kline', '$a', 'nick|user@host',
        'Stage a K-Line for a mask as typed, or for a nick, looking it up if needed',
    function(ctx, target)
        -- no nick has an @
        if target:find '@' then
            if not M.kline_mask(target) then fail.raise('not a user@host mask: ' .. target) end
            return M.stage_kline(ctx.net, target)
        end
        M.kline_nick(ctx.net, target)
    end, completion.default_first(), {
        text = {
            'Nothing is sent yet. The cliconn view shows the K-Line in its bottom row, with how many '
                .. 'users it would hit; click it there to send it, or CANCEL KLINE to drop it.',
            "A nick is banned by its address, or by its gateway's cloak. The duration, reason and tag "
                .. 'are those the bottom row shows.',
        },
        examples = {
            {'/kline somebot', 'work out the mask from the nick'},
            {'/kline *@192.0.2.7', 'this mask, as typed'},
            {'/kline *@192.0.2.0/24', 'a range of addresses'},
        },
        see = {'duration', 'tag', 'unkline', 'masktrace', 'testkline', 'dline'},
    }),
    oper_command('duration', '$r', 'duration', 'Set the K-Line duration: 4h, 1d, 1w 2d ...', function(ctx, text)
        text = text:gsub(' +', '')
        local n = M.parse_duration(text)
        if not n or n <= 0 then
            fail.raise('bad duration: ' .. text)
        end
        M.get(ctx.net).settings.duration = text
    end, nil, {
        text = {
            'It holds for the K-Lines staged on this network from now on, until changed or snowcone exits. '
                .. 'The bottom row of the cliconn view shows it; a click there steps through 4h, 1d and 3d.',
            '/dline, /xline and /resv take a duration of their own instead.',
        },
        examples = {
            {'/duration 4h', 'four hours'},
            {'/duration 1w 2d', 'nine days'},
        },
        see = {'kline', 'tag'},
    }),
    oper_command('tag', '$g', 'tag', 'Choose a K-Line tag, adding it if new', function(ctx, tag)
        local settings = M.get(ctx.net).settings
        local known = false
        for _, t in ipairs(M.tags(ctx.net)) do
            if t == tag then known = true end
        end
        if not known then
            table.insert(settings.tags, tag)
        end
        settings.tag = tag
    end, completion.one_of(function(ctx) return M.tags(ctx.net) end)),
    oper_command('droptag', '', nil, 'Stop tagging, and forget the tag if /tag added it', function(ctx)
        local settings = M.get(ctx.net).settings
        for i, t in ipairs(settings.tags) do
            if t == settings.tag then
                table.remove(settings.tags, i)
                break
            end
        end
        settings.tag = nil
    end),
    oper_command('testline', '$g', 'mask', 'TESTLINE a mask: the bans and auth block it matches, shown as a table',
    function(ctx, mask)
        if not listing.testline_mask(ctx.net, mask, true) then fail.raise('not a mask TESTLINE takes: ' .. mask) end
        task.spawn('testline', {net = ctx.net, owner = M.name}, listing.testline, mask)
    end, completion.default_first(), {
        text = {
            'Changes nothing. Solanum answers with the first it finds: a D-Line, a K-Line, a RESV on the '
                .. 'nick, or else the auth block the user would connect through.',
            'An address or host alone finds only the K-Lines that cover every username: for one on '
                .. 'bob@192.0.2.7, give the username too. The server looks up no names, so test a user by '
                .. 'hostname and again by address.',
        },
        examples = {
            {'/testline 192.0.2.7', 'bans on everyone at an address'},
            {'/testline bob@host.example.net', 'a username and host'},
            {'/testline alice!bob@192.0.2.7', 'the same, and RESVs on the nick'},
            {'/testline #badplace', 'whether a channel is reserved'},
        },
        see = {'testkline', 'testgecos', 'masktrace'},
    }),
    oper_command('testkline', '$g', 'mask', 'TESTKLINE a mask: the D-Line or K-Line it matches, shown as a table',
    function(ctx, mask)
        if ircd.hybrid(ctx.net) then fail.raise('OFTC hybrid has no TESTKLINE') end
        if not listing.testline_mask(ctx.net, mask) then fail.raise('not a mask TESTKLINE takes: ' .. mask) end
        task.spawn('testkline', {net = ctx.net, owner = M.name}, listing.testkline, mask)
    end, completion.default_first(), {
        text = {
            'Changes nothing. It is /testline for bans alone: no RESVs and no auth block. '
                .. 'OFTC hybrid has only /testline.',
            'An address or host alone finds only the K-Lines that cover every username: for one on '
                .. 'bob@192.0.2.7, give the username too.',
        },
        examples = {
            {'/testkline 192.0.2.7', 'bans on everyone at an address'},
            {'/testkline bob@host.example.net', 'a username and host'},
        },
        see = {'testline', 'testgecos', 'unkline', 'undline'},
    }),
    oper_command('testgecos', '$r', 'realname', 'TESTGECOS a realname: the X-Line it matches, shown as a table',
    function(ctx, realname)
        task.spawn('testgecos', {net = ctx.net, owner = M.name}, listing.testgecos, realname)
    end, nil, {
        text = {'Changes nothing. Give a realname as a user has it, spaces and all, not a mask.'},
        examples = {{'/testgecos get free coins here', 'the X-Line that would stop this realname'}},
        see = {'xline', 'unxline', 'testline'},
    }),
    oper_command('kill', '$a $T', 'nick [reason]', 'KILL a nick off the network', function(ctx, nick, reason)
        if reason ~= '' then
            send.send_typed(ctx.net, nil, 'KILL', nick, reason)
        else
            send.send(ctx.net, 'KILL', nick)
        end
    end),
}

return M
