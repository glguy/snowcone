-- A WHOIS reply (hub.Whois, features/queries/whois.lua) in the detail
-- pane, under the nick!user@host it names: its real name; its account,
-- operator status and privset, helpop and bot; the mask the server
-- reports, with its address, ASN and organization; whether it is
-- connected securely, the cipher and certificate fingerprint; its
-- channels, those only operspy shows in magenta, then green where it is
-- an operator and yellow where it has another prefix; when it was last
-- active and signed on, each with how long before the reply; its away
-- message, the server's special lines, and its server.
--
-- Click its nick, or one of its channels, for that one's pane; ← comes
-- back.

local draw      <const> = require 'hub.ui.draw'
local fields    <const> = require 'hub.ui.fields'
local irc_model <const> = require 'hub.net.irc'
local scrub     <const> = require 'hub.lib.scrub'
local talk      <const> = require 'hub.ui.talk'

local heading <const> = fields.heading
local label   <const> = fields.label
local key     <const> = fields.key
local words   <const> = fields.words

local M = {kind = 'whois'}

M.events = {
    ['query.whois'] = function(ev) return ev.net, ev.whois end,
}

function M.title(detail)
    return (detail.data.operspy and 'operspy whois ' or 'whois ') .. scrub(detail.data.nick)
end

-- A channel of the reply split into its prefixes (the network's PREFIX
-- symbols, and ! for one only operspy shows) and its name
local function prefixes(net, entry)
    local irc = irc_model.of(net)
    local symbols = (irc and irc.prefixes or '@+') .. '!'
    local at = 1
    while at <= #entry and symbols:find(entry:sub(at, at), 1, true) do at = at + 1 end
    return entry:sub(1, at - 1), entry:sub(at)
end

local function text(win, value)
    win:waddstr(value and scrub(tostring(value)) or '-')
end

function M.render(ctx, win)
    ---@type hub.Whois
    local w = ctx.vs.data

    -- the nick opens what we know of it; ← comes back here
    local nick = scrub(w.nick)
    heading(win, string.format('%s!%s@%s', nick, scrub(w.user or '?'), scrub(w.host or '?')),
        talk.opener(ctx.net, w.nick, true), draw.width(nick))

    label(win, 'gecos')
    fields.text(ctx, win, w.gecos or '')
    win:waddstr '\n'

    label(win, 'account')
    if w.account then
        draw.cyan(win)
        text(win, w.account)
        draw.normal(win)
    else
        text(win, nil)
    end
    if w.operator then
        key(win, 'operator')
        draw.red(win)
        text(win, w.operator)
        draw.normal(win)
        key(win, 'privset')
        text(win, w.privset)
    elseif w.oper_text then
        key(win, 'operator')
        draw.red(win)
        fields.text(ctx, win, w.oper_text)
        draw.normal(win)
    end
    if w.helpop then
        key(win, 'helpop')
        win:waddstr 'yes'
    end
    if w.bot then
        key(win, 'bot')
        win:waddstr 'yes'
    end
    win:waddstr '\n'

    if w.mask then
        label(win, 'mask')
        text(win, w.mask)
        key(win, 'ip')
        text(win, w.ip)
        key(win, 'asn')
        text(win, w.asn and 'AS' .. w.asn)
        key(win, 'org')
        text(win, w.org)
        win:waddstr '\n'
    end

    label(win, 'secure')
    win:waddstr(w.secure and 'yes' or 'no')
    if w.cipher then
        key(win, 'cipher')
        text(win, w.cipher)
    end
    if w.certfp then
        key(win, 'certfp')
        text(win, w.certfp)
    end
    win:waddstr '\n'

    label(win, 'channels')
    local net = ctx.net
    local channels, split = {}, {}
    for i, channel in ipairs(w.channels) do
        channels[i] = scrub(channel)
        split[i] = {prefixes(net, channel)}
    end
    words(ctx, win, 'channels', channels, function(win_, _, i)
        -- channels only operspy shows stand out, then operators and
        -- voiced users
        local prefix = split[i][1]
        if w.operspy and prefix:find '^!' then draw.magenta(win_)
        elseif prefix:find '@' then draw.green(win_)
        elseif prefix ~= '' then draw.yellow(win_) end
    end, function(i)
        -- a channel opens its information; ← comes back here
        return talk.opener(net, split[i][2], true)
    end)

    -- the last activity and the signon, each a time and how long before
    -- the reply it was
    local function when(name, t)
        label(win, name)
        win:waddstr(draw.date('%c', t))
        key(win, 'ago')
        win:waddstr(draw.duration(w.at - t), '\n')
    end
    if w.idle then when('active', w.at - w.idle) end
    if w.signon then when('signon', w.signon) end

    if w.away then
        label(win, 'away')
        fields.text(ctx, win, w.away)
        win:waddstr '\n'
    end

    for _, special in ipairs(w.specials) do
        label(win, 'special')
        fields.text(ctx, win, special)
        win:waddstr '\n'
    end

    label(win, 'server')
    text(win, w.server)
    if w.server_info then
        win:waddstr '  '
        fields.text(ctx, win, w.server_info)
    end
    win:waddstr '\n'
end

return M
