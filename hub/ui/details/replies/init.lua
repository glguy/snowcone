-- What a network's replies mean, by its ircd (net/ircd.lua): the fields
-- of its numerics, and the letters and sigils in them
-- (ui/details/replies/solanum.lua, which documents the fields, and
-- hybrid.lua). The message detail and the listings' tables
-- (ui/details/message.lua, listing.lua) show replies by them.

local hybrid  <const> = require 'hub.ui.details.replies.hybrid'
local ircd    <const> = require 'hub.net.ircd'
local solanum <const> = require 'hub.ui.details.replies.solanum'

local M = {}

local by_ircd <const> = {
    [ircd.SOLANUM] = solanum,
    [ircd.HYBRID] = hybrid,
}

--- What a network's replies mean.
---@param net string|nil
function M.of(net)
    return by_ircd[ircd.of(net)]
end

M.address = solanum.address

--- Whether a field (its label and kind, as the fields lists give them)
--- holds a name to show the pane of: a channel's, a nick's or a server's.
---@param label string
---@param kind string|nil
---@return boolean
function M.names(label, kind)
    return kind == 'chan' or label == 'nick'
end

return M
