-- The server software a network runs, from its `ircd` setting: Solanum
-- or OFTC hybrid. Their numerics, server notices, CHALLENGE and the
-- modes that choose notices differ; each feature asks here which to use.

local irc_model       <const> = require 'hub.net.irc'
local numerics        <const> = require 'hub.lib.numerics'
local numerics_hybrid <const> = require 'hub.lib.numerics_hybrid'

local M = {}

M.SOLANUM = 'solanum'
M.HYBRID = 'oftc-hybrid'

--- A network's ircd; Solanum for a network that isn't configured.
---@param net string|nil
---@return string
function M.of(net)
    local rec = net and HUB.state.nets[net]
    return rec and rec.cfg.ircd or M.SOLANUM
end

--- The network runs OFTC hybrid.
---@param net string|nil
function M.hybrid(net)
    return M.of(net) == M.HYBRID
end

local by_ircd <const> = {
    [M.SOLANUM] = numerics,
    [M.HYBRID] = numerics_hybrid,
}

local names_by_ircd <const> = {}
for ircd, t in pairs(by_ircd) do
    local names = {}
    for name, n in pairs(t) do names[n] = name end
    names_by_ircd[ircd] = names
end

--- The name of a numeric on a network, or nil.
---@param net string|nil
---@param command string|integer
---@return string|nil
function M.numeric_name(net, command)
    return names_by_ircd[M.of(net)][command]
end

-- The failures to become an operator that come as a NOTICE from the
-- server, by text, and what to log for them
local oper_notices <const> = {
    [M.SOLANUM] = {
        -- modules/m_oper.c and m_challenge.c
        ['You must be using a secure connection to /OPER on this server'] = 'the server wants TLS for OPER',
        ['You must be using a secure connection to /CHALLENGE on this server'] = 'the server wants TLS for CHALLENGE',
        ["I'm sorry, PK authentication is not enabled for your oper{} block."] = 'no key in the oper block',
        ['Failed to generate challenge.'] = "the server can't make a challenge",
    },
    [M.HYBRID] = {
        -- modules/m_challenge.c and m_oper.c
        ["I'm sorry, PK authentication is not enabled for your oper{} block."] = 'no key in the oper block',
        ["Can't attach conf!"] = "the server can't attach the oper block",
    },
}

--- What went wrong with OPER or CHALLENGE, when msg is a NOTICE from the
--- server saying so; nil for any other message, a user's NOTICE included.
---@param net string|nil
---@param msg hub.Message
---@return string|nil
function M.oper_failure(net, msg)
    if msg.command == 'NOTICE' and irc_model.bare_source(msg.source) then
        return oper_notices[M.of(net)][msg[2]]
    end
end

return M
