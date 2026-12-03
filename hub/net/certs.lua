-- The certificates a connection's TLS layers saw, for /certs. The native
-- connection reports each layer's server certificate, and its client
-- certificate when it has one, DER encoded (snowcone.LayerInfo).

local pin_lib <const> = require 'hub.lib.pin'

local M = {}

--- A certificate, described for /certs.
---@class hub.Cert
---@field keys string[] pins of its key (lib/pin.lua): sha256, then in the
--- layer's pin's digest and length when that is another
---@field text string what OpenSSL prints of it, a line per field

---@param der string DER certificate
---@param pin string|nil the layer's pin, NAME:HEX
---@return hub.Cert
local function describe(der, pin)
    local x509 <close> = myopenssl.read_x509_der(der)
    local pkey <close> = x509:get_pubkey()
    local spki = pkey:to_public_der()
    local keys = {pin_lib.of(spki, 'sha256')}
    if pin then
        -- another name for sha256 gives the same hex: shown once
        local key = pin_lib.like(spki, pin)
        if key:match ':(.*)' ~= keys[1]:match ':(.*)' then
            table.insert(keys, key)
        end
    end
    return {keys = keys, text = x509:to_text()}
end

--- The certificates of one established TLS layer.
---@class hub.CertsLayer
---@field layer integer index in the network's layers
---@field pin string|nil the pin the attempt checked it against
---@field server hub.Cert
---@field client hub.Cert|nil

--- The certificates of a network's TLS layers, as /certs shows them.
---@class hub.Certs
---@field net string
---@field phase string the network's phase when they were read
---@field layers hub.CertsLayer[] in layer order

--- The certificates of the TLS layers the network's current or last
--- attempt established, in layer order.
---@param rec hub.Network
---@return hub.Certs
function M.report(rec)
    local layers = {}
    -- a lost PROGRESS can leave a gap, so not ipairs
    for i, info in pairs(rec.established) do
        if info.type == 'tls' and info.server_cert then
            local pin = rec.pins and rec.pins[i]
            table.insert(layers, {
                layer = i,
                pin = pin,
                server = describe(info.server_cert, pin),
                client = info.client_cert and describe(info.client_cert),
            })
        end
    end
    table.sort(layers, function(a, b) return a.layer < b.layer end)
    return {net = rec.id, phase = rec.phase, layers = layers}
end

return M
