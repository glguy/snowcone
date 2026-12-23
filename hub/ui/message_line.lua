-- What a message a chat buffer holds says, on one line after its sender:
-- a verb, such as join, and the rest; chat has no verb. The buffer view
-- draws it in full (M.draw), and tells it on the divider, in the
-- divider's color and without formatting (M.plain). What each command
-- says is here once, so the two agree.

local addircstr    <const> = require 'hub.ui.irc_formatting'
local chat         <const> = require 'hub.features.chat'
local draw         <const> = require 'hub.ui.draw'
local message_text <const> = require 'hub.lib.message_text'
local N            <const> = require 'hub.lib.numerics'
local scrub        <const> = require 'hub.lib.scrub'
local strip_formatting <const> = require 'hub.lib.strip_formatting'

local M = {}

--- A piece of a line, unscrubbed, by what it is: a name or other word
--- without formatting, a label before one, or text a user wrote, with its
--- IRC formatting.
---@class hub.LinePiece
---@field [1] 'name'|'label'|'text'
---@field [2] string

local function name(s) return {'name', s or '?'} end
local function label(s) return {'label', s} end
local function text(s) return {'text', s or ''} end

-- By command: the verb, nil for chat, then the pieces
---@type table<string|integer, fun(msg: hub.Message): verb: string|nil, pieces: hub.LinePiece[]>
local says = {}

function says.PRIVMSG(msg)
    local s = msg[2] or ''
    return nil, {text(msg.command == 'PRIVMSG' and message_text.action(s) or s)}
end
says.NOTICE = says.PRIVMSG

function says.WALLOPS(msg) return nil, {text(msg[1])} end
says.OPERWALL = says.WALLOPS

-- with extended-join, the account (* for none) and the realname
function says.JOIN(msg)
    local address = name((msg.user or '?') .. '@' .. (msg.host or '?'))
    local account = msg[2]
    if not account then return 'join', {address} end
    if account == '*' then return 'join', {address, label ' r:', text(msg[3])} end
    return 'join', {address, label ' a:', name(account), label ' r:', text(msg[3])}
end

function says.PART(msg) return 'part', {text(msg[2])} end
function says.QUIT(msg) return 'quit', {text(msg[1])} end
function says.NICK(msg) return 'nick', {name(msg[1])} end
function says.KICK(msg) return 'kick', {name(msg[2]), name ': ', text(msg[3])} end
function says.MODE(msg) return 'mode', {name(table.concat(msg, ' ', 2))} end
function says.TOPIC(msg) return 'topic', {text(msg[2])} end

function says.ACCOUNT(msg)
    if msg[1] == '*' then return 'log-out', {} end
    return 'log-in', {name(msg[1])}
end

function says.CHGHOST(msg) return 'host', {name((msg[1] or '?') .. '@' .. (msg[2] or '?'))} end
function says.SETNAME(msg) return 'realname', {text(msg[1])} end

-- an error about a channel: the nick it names, if any, and the reason
for n, channel_at in pairs(chat.channel_errors) do
    says[n] = function(msg)
        if channel_at == 3 then return 'refused', {name(msg[2]), name ' ', text(msg[#msg])} end
        return 'refused', {text(msg[#msg])}
    end
end

says[N.ERR_LINKCHANNEL] = function(msg)
    return 'forward', {name(msg[2]), name ' → ', name(msg[3])}
end

-- an invite: ours went out (RPL_INVITING), or an op's (INVITE, by
-- invite-notify); the nick invited
says[N.RPL_INVITING] = function(msg) return 'invited', {name(msg[2])} end
function says.INVITE(msg) return 'invited', {name(msg[1])} end

-- a reply to our INVITE naming only the nick: the nick invited, and why
-- it was refused, or its away message
for n in pairs(chat.invite_replies) do
    says[n] = function(msg)
        return n == N.RPL_AWAY and 'away' or 'refused', {name(msg[2]), name ' ', text(msg[#msg])}
    end
end

-- The verb, or nil, and the pieces of any message
---@param msg hub.Message
---@return string|nil verb
---@return hub.LinePiece[]
local function line(msg)
    local say = says[msg.command]
    if not say then
        return tostring(msg.command), {name(table.concat(msg, ' '))}
    end
    return say(msg)
end

--- Draw what a message says at the cursor.
---@param win ncurses.Window
---@param msg hub.Message
function M.draw(win, msg)
    local verb, pieces = line(msg)
    if verb then
        draw.italic(win)
        win:waddstr(scrub(verb))
        draw.normal(win)
        win:waddstr ' '
    end
    for _, piece in ipairs(pieces) do
        local kind, s = piece[1], piece[2]
        if kind == 'text' then
            addircstr(win, s)
        else
            if kind == 'label' then draw.magenta(win) end
            win:waddstr(scrub(s))
            draw.normal(win)
        end
    end
end

--- What a message says as plain text, safe to draw: its verb, nil for
--- chat, and the rest.
---@param msg hub.Message
---@return string|nil verb
---@return string rest
function M.plain(msg)
    local verb, pieces = line(msg)
    local parts = {}
    for i, piece in ipairs(pieces) do
        parts[i] = piece[1] == 'text' and strip_formatting(piece[2]) or piece[2]
    end
    return verb and scrub(verb), scrub(table.concat(parts))
end

return M
