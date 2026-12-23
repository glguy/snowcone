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

--- A field's label and kind, from how the fields lists write it.
---@param spec string
---@return string label
---@return string|nil kind
function M.field(spec)
    local label, kind = spec:match '^(.-):(%a+)$'
    return label or spec, kind
end

--- Match a reply's arguments, after its target, to its fields: calls fn
--- with each field's label and kind, in order, and its argument, nil when
--- the reply has none for it. Fields labeled - are skipped.
---@param specs string[] the numeric's fields
---@param msg hub.Message
---@param fn fun(label: string, kind: string|nil, value: string|nil)
---@return integer # the first argument the fields don't name
function M.each_field(specs, msg, fn)
    local i = 2
    for k, spec in ipairs(specs) do
        local label, kind = M.field(spec)
        local value
        if kind == 'rest' then
            -- leave one argument for each field after this one
            local last = #msg - (#specs - k)
            value = last >= i and table.concat(msg, ' ', i, last) or nil
            i = math.max(i, last + 1)
        else
            value = msg[i]
            i = i + 1
        end
        if label ~= '-' then fn(label, kind, value) end
    end
    return i
end

--- Whether a field (its label and kind, as the fields lists give them)
--- holds a name to show the pane of: a channel's, a nick's or a server's.
---@param label string
---@param kind string|nil
---@return boolean
function M.names(label, kind)
    return kind == 'chan' or label == 'nick'
end

return M
