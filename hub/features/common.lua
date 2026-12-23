-- Shared helpers for features: per-network state, command records and
-- senders, and Tab's candidates for a network's servers.
--
-- A feature keeps per-network state in HUB.state.features[name][net],
-- created on first use and dropped when the network is removed.

local completion <const> = require 'hub.lib.complete'
local log      <const> = require 'hub.runtime.log'
local manager  <const> = require 'hub.net.manager'
local send     <const> = require 'hub.net.send'

local M = {}

function M.init_state(S)
    S.features = S.features or {}
end

--- The servers a network is known to have, sorted: its servers file's,
--- and those MAP and LINKS showed while the topology feature runs.
---@param net string network id
---@return string[]
function M.server_names(net)
    local seen = {}
    local cfg = manager.servers(net)
    for name in pairs(cfg and cfg.servers or {}) do seen[name] = true end
    local topology = manager.enabled(net, 'topology') and M.get_state('topology', net)
    if topology then
        for name in pairs(topology.population) do seen[name] = true end
        for name in pairs(topology.links) do seen[name] = true end
    end
    local t = {}
    for name in pairs(seen) do table.insert(t, name) end
    table.sort(t)
    return t
end

--- Tab's candidates for a server: the network's servers starting with
--- seed.
---@param net string network id
---@param seed string
---@return string[]
function M.complete_server(net, seed)
    return completion.starting(M.server_names(net), seed)
end

--- A complete function offering servers for the argument at index i
--- (from 0), and past it the default when a reason follows, else none.
---@param i integer
---@param reason boolean|nil
---@return hub.Complete
function M.server_at(i, reason)
    return function(ctx, before, seed)
        local n = completion.words_before(before)
        if n == i then return M.complete_server(ctx.net, seed) end
        if reason and n > i then return nil end
        return {}
    end
end

--- The feature's state for a network, made by init(rec) on first use.
---@param feature string
---@param net string network id
---@param init fun(rec: hub.Network): table
---@return table
function M.net_state(feature, net, init)
    local all = HUB.state.features[feature]
    if all == nil then
        all = {}
        HUB.state.features[feature] = all
    end
    local s = all[net]
    if s == nil then
        s = init(HUB.state.nets[net])
        all[net] = s
    end
    return s
end

--- The feature's state for a network if it exists.
function M.get_state(feature, net)
    local all = HUB.state.features[feature]
    return all and all[net]
end

--- A maker of the feature's commands, which act on a network that has
--- it: make(name, spec, usage, help, fn, complete, manual) is the command
--- record, complete its Tab's candidates and manual what more to say of
--- it, if any.
---@param feature string
function M.net_command(feature)
    ---@param name string
    ---@param spec string
    ---@param usage string|nil
    ---@param help string
    ---@param fn function
    ---@param complete hub.Complete|nil
    ---@param manual hub.CommandManual|nil
    ---@return table
    return function(name, spec, usage, help, fn, complete, manual)
        return {name = name, spec = spec, usage = usage, scope = 'net', feature = feature, help = help, fn = fn,
            complete = complete, manual = manual}
    end
end

--- A sender for the feature: send(net, command, ...) sends a line
--- (net/send.lua), and when it can't go logs why under the feature's name
--- rather than raising.
---@param feature string
---@return fun(net: string, command: string, ...: string)
function M.sender(feature)
    return function(net, ...)
        local ok, err = pcall(send.send, net, ...)
        if not ok then
            log.add_net(net, feature, '%s', err)
        end
    end
end

--- Forget a removed network's state of the feature.
function M.drop_state(feature, net)
    local all = HUB.state.features[feature]
    if all then all[net] = nil end
end

return M
