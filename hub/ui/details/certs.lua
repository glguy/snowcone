-- The certificates of a network's TLS layers in the detail pane, from
-- /certs (hub.Certs, net/certs.lua): for each established layer, the
-- algorithms its handshake negotiated, the server's certificate and then
-- the layer's client certificate, if any, each with pins of its public
-- key (lib/pin.lua: its SHA-256, and its digest with the layer's pin's
-- digest when that is another) and what OpenSSL prints of it. A
-- snapshot: a reconnect doesn't change it.

local draw   <const> = require 'hub.ui.draw'
local fields <const> = require 'hub.ui.fields'
local scrub  <const> = require 'hub.lib.scrub'

local heading <const> = fields.heading
local label   <const> = fields.label

local M = {kind = 'certs'}

M.events = {
    ['net.certs'] = function(ev) return ev.net, ev.certs end,
}

function M.title(detail)
    return 'certificates ' .. scrub(detail.data.net)
end

---@param win ncurses.Window
---@param cert hub.Cert
---@param pin string|nil NAME:HEX
local function render_cert(win, cert, pin)
    for i, key in ipairs(cert.keys) do
        label(win, i == 1 and 'key' or '')
        win:waddstr(key)
        -- the key in the pin's digest says whether it matches: the last,
        -- or the only one when the pin is sha256 by another name, so the
        -- hex alone is compared
        if pin and i == #cert.keys then
            if key:match ':(.*)' == pin:match ':(.*)' then
                draw.green(win)
                win:waddstr '  pinned'
            else
                draw.red(win)
                win:waddstr '  does not match pin'
            end
            draw.normal(win)
        end
        win:waddstr '\n'
    end
    for line in cert.text:gmatch '[^\n]+' do
        win:waddstr(scrub(line), '\n')
    end
end

-- The handshake's rows, in the order they secure the connection; what
-- OpenSSL didn't say is left out
local handshake_rows <const> = {
    {'protocol', 'version'},
    {'cipher', 'cipher'},
    {'key group', 'group'},
    {'server sig', 'server_signature'},
    {'client sig', 'client_signature'},
}

---@param win ncurses.Window
---@param handshake hub.CertsHandshake
local function render_handshake(win, handshake)
    for _, row in ipairs(handshake_rows) do
        local value = handshake[row[2]]
        if value then
            label(win, row[1])
            win:waddstr(scrub(value), '\n')
        end
    end
end

function M.render(ctx, win)
    ---@type hub.Certs
    local report = ctx.vs.data

    if report.phase ~= 'connected' then
        draw.yellow(win)
        win:waddstr('read while ', report.phase, '\n')
        draw.normal(win)
    end

    for _, layer in ipairs(report.layers) do
        ctx.keep_heading(win, heading(win, string.format('layers[%d] handshake', layer.layer)))
        render_handshake(win, layer.handshake)
        ctx.keep_heading(win, heading(win, string.format('layers[%d] server', layer.layer)))
        render_cert(win, layer.server, layer.pin)
        if layer.client then
            ctx.keep_heading(win, heading(win, string.format('layers[%d] client', layer.layer)))
            render_cert(win, layer.client)
        end
    end
end

return M
