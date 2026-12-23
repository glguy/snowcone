-- A server in the detail pane (/serverinfo, a server's buffer name in the
-- status bar, or i in its buffer), from what the hub already knows: its
-- entry in the servers file (alias, region, addresses, whether it is the
-- primary hub), what the topology feature has seen of it while that runs
-- (users, the link towards the primary hub and the servers linked to it,
-- version, startup time, and whether it is being emptied), and its
-- buffer: when it last sent something there and what is unseen.
--
-- [motd] [info] [lusers] [version] [admin] [time] ask the server itself
-- as the commands of those names do, the reply shown as tables and
-- followed from this pane, so ← comes back here; disabled while not
-- connected. [close] closes its buffer, and →buffer, last, shows the
-- buffer when it isn't on screen already. A linked server's name opens its
-- own pane.
--
-- Detail data: {name}; the detail keeps awaiting, the id of the task its
-- last query started, until that task's listing opens.

local chat      <const> = require 'hub.features.chat'
local common    <const> = require 'hub.features.common'
local draw      <const> = require 'hub.ui.draw'
local fields    <const> = require 'hub.ui.fields'
local manager    <const> = require 'hub.net.manager'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local queries   <const> = require 'hub.features.queries'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

local heading <const> = fields.heading
local label   <const> = fields.label
local key     <const> = fields.key
local words   <const> = fields.words

local M = {kind = 'server'}

M.events = {
    ['chat.show_server'] = function(ev) return ev.net, {name = ev.target} end,
}

function M.title(detail)
    return 'server ' .. scrub(detail.data.name)
end

--- Whether a detail opening by event follows this one: the listing its
--- query asked for, by its task, so ← comes back here.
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

-- The listings its chips ask the server for (queries.listing), in order
local chips <const> = {'motd', 'info', 'lusers', 'version', 'admin', 'time'}

-- The newest message the server sent to the buffer
local function newest(net, buffer, name)
    local name_key = chat.fold(net, name)
    return buffer and OrderedMap.find(buffer.lines, function(line)
        local msg = line.msg
        return msg.nick == nil and msg.source ~= nil and chat.fold(net, msg.source) == name_key
    end)
end

-- What the servers file says of it
local function configured(win, net, name)
    local file = manager.servers(net)
    local entry = file and file.servers and file.servers[name]
    if file and file.primary_hub == name then
        label(win, 'role')
        win:waddstr 'primary hub\n'
    end
    if not entry then return end
    if entry.alias then
        label(win, 'alias')
        win:waddstr(scrub(entry.alias), '\n')
    end
    if entry.region then
        label(win, 'region')
        win:waddstr(scrub(entry.region), '\n')
    end
    if entry.ipv4 or entry.ipv6 then
        label(win, 'address')
        if entry.ipv4 then win:waddstr(scrub(entry.ipv4)) end
        if entry.ipv4 and entry.ipv6 then win:waddstr '  ' end
        if entry.ipv6 then win:waddstr(scrub(entry.ipv6)) end
        win:waddstr '\n'
    end
end

-- What the topology feature has seen of it
local function topology(ctx, win, net, name)
    local T = manager.enabled(net, 'topology') and common.get_state('topology', net)
    if not T then return end

    local users = T.population[name]
    if users then
        label(win, 'users')
        win:waddstr(tostring(users), '\n')
    end

    local up = T.upstream[name]
    if up and up ~= name then
        label(win, 'upstream')
        talk.draw_name(ctx, win, net, up)
        win:waddstr '\n'
    end

    local linked = T.links[name]
    if linked then
        local list = {}
        for server in pairs(linked) do table.insert(list, server) end
        table.sort(list)
        local texts = {}
        for i, server in ipairs(list) do texts[i] = scrub(server) end
        label(win, 'links')
        words(ctx, win, 'links', texts, nil, function(i)
            return talk.opener(net, list[i], true)
        end)
    end

    if T.versions[name] then
        label(win, 'version')
        win:waddstr(scrub(T.versions[name]), '\n')
    end
    if T.uptimes[name] then
        label(win, 'startup')
        win:waddstr(scrub(T.uptimes[name]), '\n')
    end

    local shed = T.sheds[name]
    if T.drains[name] or shed then
        label(win, 'emptying')
        draw.yellow(win)
        if T.drains[name] then win:waddstr 'drain' end
        if T.drains[name] and shed then win:waddstr '  ' end
        if shed then win:waddstr('shedding every ', draw.duration(shed)) end
        draw.normal(win)
        win:waddstr '\n'
    end
end

function M.render(ctx, win)
    local net = ctx.net
    local name = ctx.vs.data.name
    local chats = net and manager.enabled(net, 'chat')
    local buffer = chats and chat.buffer(net, name) or nil
    local vs = ctx.vs

    heading(win, scrub(name))

    local offline = not manager.connected(net) and 'disabled' or nil
    for i, chip in ipairs(chips) do
        if i > 1 then ctx.chip_gap(win) end
        ctx.add_chip(win, chip, function()
            vs.awaiting = queries.listing(net, chip, name).id
        end, offline)
    end
    if buffer then
        ctx.chip_gap(win)
        ctx.add_chip(win, 'close', function()
            local open = chat.buffer(net, name)
            if open then chat.close(net, open.name) end
        end)
    end
    talk.buffer_link(ctx, win, net, buffer)
    win:waddstr '\n'

    configured(win, net, name)
    topology(ctx, win, net, name)

    local last = newest(net, buffer, name)
    if last then
        label(win, 'last')
        fields.when_line(win, last)
        win:waddstr '\n'
    end

    if buffer and buffer.activity > 0 then
        label(win, 'unseen')
        if buffer.mention then draw.magenta(win) else draw.yellow(win) end
        win:waddstr(tostring(buffer.activity), buffer.activity == 1 and ' message' or ' messages')
        draw.normal(win)
        if buffer.first_unseen then
            key(win, 'from')
            fields.when_line(win, buffer.first_unseen)
        end
        win:waddstr '\n'
    end
end

return M
