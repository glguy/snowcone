-- Talking: the buffer shown for each network, the settings its next line
-- goes out with (a STATUSMSG prefix or a whisper, and a message it
-- answers), and what of a line the server would relay. Also what leads
-- to a buffer or name from elsewhere: whether a buffer is on screen and
-- →buffer to it, showing a channel's, nick's or server's pane, and what
-- clicking a name does (opener, draw_name).

local bus       <const> = require 'hub.runtime.bus'
local chat      <const> = require 'hub.features.chat'
local control   <const> = require 'hub.ui.control'
local dispatch  <const> = require 'hub.runtime.dispatch'
local irc_model <const> = require 'hub.net.irc'
local manager   <const> = require 'hub.net.manager'
local message_text <const> = require 'hub.lib.message_text'
local scrub     <const> = require 'hub.lib.scrub'

local M = {}

--- The buffer shown for a network, by name.
function M.target(net)
    local vs = control.view_state 'buffer'
    return vs.targets and vs.targets[net]
end

--- Whether a word names someone where it would be sent on a network:
--- the buffer shown, or a member of it when it is a channel. Spell
--- checking leaves names alone.
---@param net string
---@return fun(word: string): boolean
function M.names_here(net)
    local irc = irc_model.of(net)
    local target = M.target(net)
    if not irc then return function() return false end end
    local folded = target and irc_model.fold(irc, target)
    local channel = target and irc_model.is_channel_name(irc, target)
        and irc_model.get_channel(irc, target)
    return function(word)
        if word == '' then return false end
        if folded and irc_model.fold(irc, word) == folded then return true end
        return channel and irc_model.get_member(irc, channel, word) ~= nil or false
    end
end

--- Whether a network's buffer is on screen: the buffer view showing it,
--- on the current network.
---@param net string
---@param name string
---@return boolean
function M.on_screen(net, name)
    local target = M.target(net)
    return HUB.state.ui.view == 'buffer' and control.current_net() == net
        and target ~= nil and chat.fold(net, target) == chat.fold(net, name)
end

--- Show a channel's information in the detail pane, asking the server for
--- what it lacks, as /chaninfo does. `follow` keeps what the pane showed,
--- for its ← to come back to (control.follow_detail).
---@param net string
---@param name string
---@param follow boolean|nil
function M.show_channel(net, name, follow)
    chat.channel_info(net, name)
    local open = follow and control.follow_detail or control.open_detail
    open('channel', net, {name = name})
end

--- Show what we know of a nick in the detail pane, as /nickinfo does;
--- `follow` as for show_channel.
---@param net string
---@param name string
---@param follow boolean|nil
function M.show_nick(net, name, follow)
    local open = follow and control.follow_detail or control.open_detail
    open('nick', net, {name = name})
end

--- Show what we know of a server in the detail pane, as /serverinfo
--- does; `follow` as for show_channel.
---@param net string
---@param name string
---@param follow boolean|nil
function M.show_server(net, name, follow)
    local open = follow and control.follow_detail or control.open_detail
    open('server', net, {name = name})
end

--- What clicking a name does: a channel's opens its information, a
--- server's what we know of it, a nick's what we know of it, following
--- what the pane showed when `follow`; nil for a broadcast mask
--- ($$*.example), for no name ('', '*' or '?'), for the inbox, or
--- without chat.
---@param net string|nil
---@param name string|nil
---@param follow boolean|nil
---@return fun()|nil
function M.opener(net, name, follow)
    if not (net and name and manager.enabled(net, 'chat')) then return nil end
    if name == '' or name == '*' or name == '?' or chat.is_inbox(name) then return nil end
    if chat.is_channel(net, name) then
        return function() M.show_channel(net, name, follow) end
    elseif chat.is_server_name(net, name) then
        return function() M.show_server(net, name, follow) end
    elseif not chat.is_server(net, name) then
        return function() M.show_nick(net, name, follow) end
    end
end

--- Draw a name at the cursor, scrubbed, clicked for its pane (opener,
--- following what the pane showed) when it has one.
---@param ctx hub.ViewContext
---@param win ncurses.Window
---@param net string|nil
---@param name string
---@param shown string|nil what to draw in its place (with a prefix)
function M.draw_name(ctx, win, net, name, shown)
    local open = M.opener(net, name, true)
    local _, x1 = ncurses.getyx(win)
    win:waddstr(shown or scrub(name))
    if open then
        local y, x2 = ncurses.getyx(win)
        ctx.add_click(y, x1, x2, open)
    end
end

--- Draw →buffer at the cursor, showing a buffer as /talk does, unless it
--- is on screen already; it comes and goes, so it goes last on its row,
--- after two spaces.
---@param ctx hub.ViewContext
---@param win ncurses.Window
---@param net string
---@param buffer hub.ChatBuffer|nil
function M.buffer_link(ctx, win, net, buffer)
    if not buffer or M.on_screen(net, buffer.name) then return end
    local name = buffer.name
    win:waddstr '  '
    ctx.add_button(win, '→buffer', function()
        bus.emit('chat.focus', {net = net, target = name})
    end, true)
end

--- Show a buffer of a network, remembering the one shown before.
function M.set_target(net, target)
    local vs = control.view_state 'buffer'
    vs.targets = vs.targets or {}
    vs.previous = vs.previous or {}
    local current = vs.targets[net]
    if current ~= target then
        vs.previous[net] = current
        vs.targets[net] = target
        vs.scroll = 0
        vs.pin = nil
    end
    dispatch.dirty()
end

--- Go to a buffer of a network, at its newest messages, even from
--- further back in it: what choosing a buffer does.
---@param net string
---@param target string
function M.visit(net, target)
    M.set_target(net, target)
    control.view_state 'buffer'.scroll = 0
end

--- The buffer with activity to move to on a network (M-a), or nil.
--- Not the one on screen, which can have activity still to be drawn,
--- unless it is scrolled back from that.
---@param net string
---@return hub.ChatBuffer|nil
function M.next_active(net)
    local target = M.target(net)
    local from = target and chat.fold(net, target)
    local shown = HUB.state.ui.view == 'buffer' and control.view_state 'buffer'.scroll == 0 and from or nil
    return chat.next_buffer(net, from or '', true, shown)
end

--- Dismiss the unseen messages of buffers on a network without going to
--- them (chat.dismiss), and withdraw their notifications, so the next
--- message notifies again. All the network's buffers when none are given.
---@param net string
---@param buffers hub.ChatBuffer[]|nil
function M.dismiss(net, buffers)
    if not buffers then
        buffers = {}
        for _, buffer in pairs(chat.get(net).buffers) do table.insert(buffers, buffer) end
    end
    for _, buffer in ipairs(buffers) do
        if buffer.activity > 0 then
            chat.dismiss(buffer)
            dispatch.route 'notify.dismiss' (net, buffer.name)
        end
    end
end

--- Follow a buffer's rename (chat.rename): the shown and previous buffers
--- that named it by its old name name it by its new one. Unlike a move to
--- another buffer, it changes nothing M-s goes back to.
---@param net string
---@param from string
---@param to string
function M.rename(net, from, to)
    local vs = control.view_state 'buffer'
    local key = chat.fold(net, from)
    for _, names in ipairs {vs.targets or {}, vs.previous or {}} do
        local name = names[net]
        if name and chat.fold(net, name) == key then names[net] = to end
    end
    dispatch.dirty()
end

---@class hub.TalkSettings
---@field prefix string|nil a STATUSMSG prefix ('@' or '+'): the line goes to those in the channel with it
---@field whisper string|nil a nick: the line goes privately to it, shown in the channel (channel-context)
---@field reply hub.Message|nil the message the line answers (+reply)

-- The settings table of a network's buffer, by default the shown one,
-- made when `make`
local function settings_of(net, target, make)
    target = target or M.target(net)
    if not target then return nil end
    local vs = control.view_state 'buffer'
    local key = chat.fold(net, target)
    if make then
        vs.settings = vs.settings or {}
        vs.settings[net] = vs.settings[net] or {}
        vs.settings[net][key] = vs.settings[net][key] or {}
    end
    return vs.settings and vs.settings[net] and vs.settings[net][key]
end

--- The settings the next line to a network's shown buffer goes out with:
--- at most one of a STATUSMSG prefix and a whisper, and a message it
--- answers. Each buffer keeps its own until a
--- line is sent or they are cleared, so leaving one and coming back
--- keeps them. Not to be changed: see the setters.
---@param net string
---@return hub.TalkSettings
function M.settings(net)
    return settings_of(net) or {}
end

--- The STATUSMSG prefix of a network's shown buffer, or nil.
---@param net string
---@return string|nil
function M.statusmsg(net)
    return M.settings(net).prefix
end

-- Set one field of a buffer's settings, `clears` the one it excludes
local function set(net, target, field, value, clears)
    local settings = settings_of(net, target, true)
    if not settings then return end
    settings[field] = value
    if value ~= nil and clears then settings[clears] = nil end
    dispatch.dirty()
end

--- Set the STATUSMSG prefix of a network's buffer, by default the shown
--- one, which ends a whisper; nil sends to the whole target again.
---@param net string
---@param prefix string|nil
---@param target string|nil
function M.set_statusmsg(net, prefix, target)
    set(net, target, 'prefix', prefix, 'whisper')
end

--- Whisper the next line in a network's channel, by default the shown
--- one, to a nick, which ends a STATUSMSG prefix; nil sends to the whole
--- channel again.
---@param net string
---@param nick string|nil
---@param target string|nil
function M.set_whisper(net, nick, target)
    set(net, target, 'whisper', nick, 'prefix')
end

--- Answer a message with the next line to a network's buffer, by default
--- the shown one; nil answers none.
---@param net string
---@param msg hub.Message|nil
---@param target string|nil
function M.set_reply(net, msg, target)
    set(net, target, 'reply', msg)
end

--- Clear the settings of a network's buffer, by default the shown one.
---@param net string
---@param target string|nil
function M.clear_settings(net, target)
    target = target or M.target(net)
    local vs = control.view_state 'buffer'
    local nets = target and vs.settings and vs.settings[net]
    if nets then
        nets[chat.fold(net, target)] = nil
        dispatch.dirty()
    end
end

--- The settings of a network's shown buffer as words, scrubbed: its
--- STATUSMSG prefix, or → and the nick whispered to, then ↩ and the
--- sender of the message answered; nil when there are none. Without the
--- prefix, for a status bar that shows it before the buffer's name.
---@param net string
---@param no_prefix boolean|nil
---@return string|nil
function M.settings_text(net, no_prefix)
    local settings = M.settings(net)
    local words = {}
    if settings.prefix and not no_prefix then table.insert(words, scrub(settings.prefix)) end
    if settings.whisper then table.insert(words, '→ ' .. scrub(settings.whisper)) end
    local reply = settings.reply
    if reply then
        local who = reply.source == '>>>' and 'you' or reply.nick or reply.source or '?'
        table.insert(words, '↩ ' .. scrub(who))
    end
    return words[1] and table.concat(words, ' ') or nil
end

--- The buffer a reply to a message would be set in: the one holding it,
--- the shown one when it does; and why there can't be one, when not: the
--- message is no chat line with a msgid, or the network refuses +reply.
--- There is no fallback, such as a `nick: text` line.
---@param net string
---@param msg hub.Message
---@return hub.ChatBuffer|nil buffer
---@return string|nil refusal
function M.reply_buffer(net, msg)
    local msgid = msg.tags.msgid
    if not message_text.is_chat(msg.command) or type(msgid) ~= 'string' or msgid == '' then
        return nil, 'not a message to reply to'
    end
    local buffer = chat.holder(net, msg, M.target(net))
    if not buffer then return nil, 'not in a buffer' end
    local refusal = chat.client_tag_refusal(net, '+reply')
    if refusal then return nil, refusal end
    return buffer
end

--- The channel buffer a whisper to a message's sender would be set in,
--- and the sender; or why there can't be one: the message is our own, or
--- no chat line in a channel's buffer, or the network refuses
--- channel-context.
---@param net string
---@param msg hub.Message
---@return hub.ChatBuffer|nil buffer
---@return string nick_or_refusal
function M.whisper_buffer(net, msg)
    local irc = irc_model.of(net)
    if not (message_text.is_chat(msg.command) and msg.nick) or (irc and irc_model.is_me(irc, msg.nick)) then
        return nil, 'not a message from someone else'
    end
    local buffer = chat.holder(net, msg, M.target(net))
    if not (buffer and irc and irc_model.is_channel_name(irc, buffer.name)) then
        return nil, 'not in a channel'
    end
    local refusal = chat.client_tag_refusal(net, irc_model.channel_context_tag)
    if refusal then return nil, refusal end
    return buffer, msg.nick
end

--- Answer a message with the next line to the buffer holding it (`r`;
--- reply_buffer), or stop answering it when the line already does. With
--- no audience chosen, the line goes to the audience of the message: to
--- the same STATUSMSG prefix, and to a private line shown in a channel as
--- a whisper back. Returns the buffer, or nil and why not.
---@param net string
---@param msg hub.Message
---@return hub.ChatBuffer|nil buffer
---@return string|nil refusal
function M.reply_to(net, msg)
    local buffer, refusal = M.reply_buffer(net, msg)
    if not buffer then return nil, refusal end
    local name = buffer.name
    local settings = settings_of(net, name) or {}
    if settings.reply == msg then
        M.set_reply(net, nil, name)
        return buffer
    end
    M.set_reply(net, msg, name)
    if settings.prefix or settings.whisper then return buffer end
    local irc = HUB.state.nets[net].irc
    if not (irc and irc_model.is_channel_name(irc, name)) then return buffer end
    if msg.statusmsg then
        M.set_statusmsg(net, msg.statusmsg, name)
    elseif msg[1] and not irc_model.is_channel_name(irc, msg[1]) then
        -- a private line: back to its recipient when ours, else its sender
        local ours = msg.source == '>>>' or (msg.nick and irc_model.is_me(irc, msg.nick))
        M.set_whisper(net, ours and msg[1] or msg.nick, name)
    end
    return buffer
end

--- Whisper the next line to a message's sender, in the channel holding
--- it (`w`; whisper_buffer), or stop when the line already whispers to
--- them. Returns the buffer, or nil and why not.
---@param net string
---@param msg hub.Message
---@return hub.ChatBuffer|nil buffer
---@return string|nil refusal
function M.whisper_to(net, msg)
    local buffer, nick = M.whisper_buffer(net, msg)
    if not buffer then return nil, nick end
    local settings = settings_of(net, buffer.name) or {}
    local same = settings.whisper and chat.fold(net, settings.whisper) == chat.fold(net, nick)
    M.set_whisper(net, not same and nick or nil, buffer.name)
    return buffer
end

--- Where the next line to a network's shown buffer goes and the tags it
--- carries, by its settings: the buffer behind its STATUSMSG prefix, or
--- the nick whispered to with the channel as its channel-context; and
--- the message it answers as +reply. Nil without a shown buffer.
---@param net string
---@return string|nil target
---@return table<string, string> tags
function M.destination(net)
    local target = M.target(net)
    local tags = {}
    if not target then return nil, tags end
    local settings = M.settings(net)
    local reply = settings.reply
    local msgid = reply and reply.tags.msgid
    if msgid and msgid ~= true then tags['+reply'] = msgid end
    if settings.whisper then
        tags[irc_model.channel_context_tag] = target
        return settings.whisper, tags
    end
    return (settings.prefix or '') .. target, tags
end

--- Input modes whose line goes to the shown buffer, and the command it
--- goes out as.
M.modes = {talk = 'PRIVMSG', quiet = 'PRIVMSG', action = 'PRIVMSG', notice = 'NOTICE'}

-- whatever the mode, a line said in a buffer goes into the one history
for mode in pairs(M.modes) do control.input_histories[mode] = 'chat' end

--- Where a line in a talk mode stops reaching others, when the server
--- relays it to the network's shown buffer: the bytes that do, whole
--- characters of them, and how far over the line is. Nothing when it all
--- fits, or there is nowhere to send it yet.
---@param net string
---@param mode string one of modes
---@param text string valid UTF-8, as the editor gives it
---@return integer|nil cut
---@return integer|nil over
function M.overflow(net, mode, text)
    local irc = HUB.state.nets[net].irc
    local target = M.destination(net)
    if not (irc and target) then return end
    local room = irc_model.text_room(irc, M.modes[mode], target)
    if mode == 'action' then room = room - chat.action_overhead end
    room = math.max(room, 0)
    if #text <= room then return end
    local over = #text - room
    -- back to the start of a character the cut would break
    while text:byte(room + 1) & 0xC0 == 0x80 do room = room - 1 end
    return room, over
end

return M
