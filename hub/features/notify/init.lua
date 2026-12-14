-- Notifications of mentions, and of what plugins post, while the
-- terminal is unfocused.
--
-- `[notifications] backend` picks one of: bell, mac (terminal-notifier)
-- or iterm2. A buffer gets one notification until it is seen; viewing it
-- with the terminal focused dismisses it.
--
-- Muted entries are keyed by the folded target, both when a notification
-- is recorded and when it is dismissed, so the two always meet whatever
-- case the target arrives in.
--
-- Others, plugins, post under an owner and a key of their choosing
-- (M.post), one notification for each until they withdraw it (M.withdraw).
-- These are kept across reloads, as mentions' are, so a plugin that posts
-- again on its next start makes no second one.

local chat             <const> = require 'hub.features.chat'
local manager          <const> = require 'hub.net.manager'
local message_text     <const> = require 'hub.lib.message_text'
local tty              <const> = require 'hub.runtime.tty'

local M = {}

M.name = 'notify'

-- Backend modules by name, one for each the schema allows
-- (config_schema.notification_backends), loaded with this module so one
-- that fails fails the load. A backend has:
--
--   notify(previous, n) -> handle: nothing new when previous, the handle
--             of the notification already standing for n.id
--   dismiss(handle)
--
-- n is {id, title, text}: id names what it is about, the network and
-- folded target of a buffer or the owner and key of a post, words and
-- punctuation only; title says where it is from, as the network and
-- buffer; text is what to say, without IRC formatting (a mention's comes
-- through lib/message_text.lua).

local backends <const> = {
    bell = require 'hub.features.notify.bell',
    iterm2 = require 'hub.features.notify.iterm2',
    mac = require 'hub.features.notify.mac',
}

---@class hub.NotifyState
---@field muted table<string, table<string, any>> the backend's handle of each
--- notified buffer, by network id, then folded target
---@field posted table<string, table<string, any>> the backend's handle of
--- each post, by owner, then key

function M.init_state(S)
    S.features.notify = S.features.notify or {}
    S.features.notify.muted = S.features.notify.muted or {}
    S.features.notify.posted = S.features.notify.posted or {}
end

-- The configured backend module, or nil
local function backend()
    local cfg = HUB.state.config and HUB.state.config.notifications
    local name = cfg and cfg.backend
    -- the schema refused any other name
    return name and backends[name]
end

local function muted(net)
    local all = HUB.state.features.notify.muted
    local m = all[net]
    if not m then
        m = {}
        all[net] = m
    end
    return m
end

--- Notify about a message in a buffer, unless the terminal has focus.
function M.notify(net, target, nick, text)
    local impl = backend()
    if not impl or tty.focused() then return end
    local key = chat.fold(net, target)
    local m = muted(net)
    m[key] = impl.notify(m[key], {
        id = net .. '.' .. key,
        title = net .. ' ' .. target,
        text = string.format('<%s> %s', nick or '?', message_text.plain(text)),
    })
end

--- Withdraw a buffer's notification once it is seen.
function M.dismiss(net, target)
    local impl = backend()
    local m = muted(net)
    local key = chat.fold(net, target)
    local handle = m[key]
    if handle == nil then return end
    m[key] = nil
    if impl and impl.dismiss then
        impl.dismiss(handle)
    end
end

--- Post a notification for owner under key, unless the terminal has
--- focus or there is no backend; nothing new while one stands for the key.
---@param owner string such as 'plugin:<name>'
---@param key string
---@param title string
---@param text string
---@return boolean posted whether one stands for the key now
function M.post(owner, key, title, text)
    local impl = backend()
    local all = HUB.state.features.notify.posted
    local p = all[owner]
    if not impl or tty.focused() then return p ~= nil and p[key] ~= nil end
    if not p then
        p = {}
        all[owner] = p
    end
    p[key] = impl.notify(p[key], {id = owner .. '.' .. key, title = title, text = text})
    return true
end

--- Withdraw owner's notification under key, or all of owner's without one.
---@param owner string
---@param key string|nil
function M.withdraw(owner, key)
    local all = HUB.state.features.notify.posted
    local p = all[owner]
    if not p then return end
    local handles = {}
    if key == nil then
        for _, handle in pairs(p) do table.insert(handles, handle) end
        all[owner] = nil
    elseif p[key] ~= nil then
        handles[1] = p[key]
        p[key] = nil
        if next(p) == nil then all[owner] = nil end
    end
    local impl = backend()
    if impl and impl.dismiss then
        for _, handle in ipairs(handles) do impl.dismiss(handle) end
    end
end

function M.subscribe(sub)
    sub.on('chat.message', function(ev)
        if ev.mention and manager.enabled(ev.net, 'chat') then
            local text = ev.msg[2] or ''
            M.notify(ev.net, ev.target, ev.msg.nick, text)
        end
    end)
    -- a renamed buffer's notification is dismissed under its new name
    sub.on('chat.rename', function(ev)
        local m = muted(ev.net)
        local from, to = chat.fold(ev.net, ev.from), chat.fold(ev.net, ev.to)
        if from ~= to and m[from] ~= nil and m[to] == nil then
            m[to], m[from] = m[from], nil
        end
    end)
    sub.on('net.discarded', function(ev)
        HUB.state.features.notify.muted[ev.net] = nil
    end)
end

M.routes = {
    ['notify.dismiss'] = M.dismiss,
}

return M
