-- The text of a chat message as it is matched and quoted: mention
-- patterns, hide rules, filters and notifications all see it without IRC
-- formatting, and an action (CTCP ACTION, /me) without its framing.
-- CTCP framing is read here and nowhere else.

local strip_formatting <const> = require 'hub.lib.strip_formatting'

local M = {}

--- A CTCP message's name and arguments, without its framing, whose
--- closing \x01 may be missing; nil when the text is not CTCP.
---@param text string
---@return string|nil name
---@return string|nil args
function M.ctcp(text)
    return text:match '^\x01([^\x01 ]+) ?([^\x01]*)\x01?$'
end

--- An action's text without its CTCP framing; nil when the text is not
--- an action.
---@param text string
---@return string|nil
function M.action(text)
    local name, args = M.ctcp(text)
    if name == 'ACTION' then return args end
    return nil
end

--- Text as it is matched: an action's without its framing, and without
--- formatting.
---@param text string
---@return string
function M.plain(text)
    return strip_formatting(M.action(text) or text)
end

--- Whether a command carries chat text: PRIVMSG and NOTICE.
---@param command string|integer|nil
---@return boolean
function M.is_chat(command)
    return command == 'PRIVMSG' or command == 'NOTICE'
end

--- A chat message's text as it is matched (M.plain); nil for other
--- commands.
---@param msg hub.Message
---@return string|nil
function M.of(msg)
    if not M.is_chat(msg.command) then return nil end
    return M.plain(msg[2] or '')
end

return M
