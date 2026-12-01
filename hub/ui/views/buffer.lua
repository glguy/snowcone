-- A chat buffer of the current network.
--
-- Keys:
--
--   t, a        talk and action modes, which tell the buffer we are typing
--   Meta-T      quiet talk mode, which doesn't
--   T           notice mode
--   @, +        toggle sending the next line to a channel's ops or voiced
--               users (STATUSMSG), shown before the channel's name in the
--               status bar and in the input mode; no typing notices go
--               there
--   r           answer the inspected message with the next line (+reply),
--               to its audience unless one is chosen: the same STATUSMSG
--               prefix, or a whisper back to a whisper; again, answer none
--   w           whisper the next line to the inspected message's sender,
--               in this channel (channel-context); again, to the whole
--               channel. /wmsg whispers to anyone
--   [, ]        inspect the message before or after the inspected one,
--               of those shown, in the detail pane, scrolled into view;
--               [ with none inspected starts at the newest
--   n, p        step through the network's buffers
--   j           list them in the detail pane, to jump to by label
--               (ui/details/jump.lua)
--   i           open the shown buffer's information in the detail pane,
--               as clicking its name in the status bar does
--   Meta-H      show the messages the hide rules hide (chat/hide.lua;
--               joins, parts, quits and identity changes unless configured
--               otherwise) in the shown buffer, which keeps that until
--               Meta-H there again; the mode reads `show` meanwhile
--   Meta-Ctrl-K close the shown buffer, as /close does
--   Esc         clear the talk settings
--
-- @, +, r and w only choose settings (ui/talk.lua) for t, a or T to send
-- with: r t replies, w r t whispers a reply. The status bar shows them
-- after the buffer's name. Each buffer keeps its own until a line is sent
-- there, or Esc clears them; without a message inspected here, or the
-- server's support, r and w do nothing. A server's buffer takes no lines:
-- there t, Meta-T, a, T, r and w only say so (a broadcast mask's does).
--
-- Messages: click a sender to inspect the message in the detail pane.
-- Before the sender, ▸ marks each message whose text matched the mention
-- settings (magenta; not every private message, though each is a mention
-- of its buffer) and the message that had made the buffer unseen when it
-- last came into sight (yellow): switched to, or seen again after another
-- view or with the terminal focused again. History never makes a buffer
-- unseen. A private message meant for a channel (channel-context, sent
-- with /wmsg) is shown there marked >, after its sender; ours marked <,
-- after its recipient. A reply (the +reply tag) starts with ↩: click it
-- to inspect the message it answers, scrolled into view. The inspected
-- message's sender is drawn as a button would be. A
-- channel's buffer shows why the server refused our JOIN, or a change we
-- asked for there; when it forwards the JOIN elsewhere, both buffers say
-- so and the view follows.
--
-- Status bar: ← when there is a previous buffer, to click back to it as
-- Meta-S goes; the buffer's name; click a channel's for its information
-- (ui/details/channel.lua), a nick's or a server's for what we know of
-- it (ui/details/nick.lua, ui/details/server.lua). Then the two who most
-- recently started typing there (not those who paused), then up to four
-- buffers with unseen messages, mentions first, and a count of the rest,
-- which opens the jump
-- list.
--
-- With no buffer chosen, the view shows one with a mention, else one with
-- activity, else the first by name. Viewing a buffer while the terminal is
-- focused marks it seen and withdraws its notification. The terminal's
-- title names the shown buffer.
--
-- View state:
--
--   scroll, hscroll
--   showing    buffers showing their hidden messages, weak-keyed
--   unseen     the shown buffer, weak-keyed, to the message that had made
--              it unseen when it last came into sight, or false
--   watched    the frame it was last seen in
--   reveal     a message to scroll to on the next frame
--
-- and kept here by ui/talk.lua:
--
--   targets    the shown buffer's name, by network
--   previous   the previously shown buffer's name, by network
--   settings   each buffer's talk settings, by network and folded name

local addircstr  <const> = require 'hub.ui.irc_formatting'
local chat       <const> = require 'hub.features.chat'
local common     <const> = require 'hub.features.common'
local control    <const> = require 'hub.ui.control'
local dispatch   <const> = require 'hub.runtime.dispatch'
local draw       <const> = require 'hub.ui.draw'
local editor     <const> = require 'hub.ui.editor'
local irc_model  <const> = require 'hub.net.irc'
local log        <const> = require 'hub.runtime.log'
local matching   <const> = require 'hub.lib.matching'
local OrderedMap <const> = require 'hub.lib.OrderedMap'
local message_text <const> = require 'hub.lib.message_text'
local talk             <const> = require 'hub.ui.talk'
local ui_keys    <const> = require 'hub.ui.keys'
local N          <const> = require 'hub.lib.numerics'
local scrub      <const> = require 'hub.lib.scrub'
local strip_formatting <const> = require 'hub.lib.strip_formatting'
local tty        <const> = require 'hub.runtime.tty'

local meta_ctrl  <const> = ui_keys.meta_ctrl
local meta       <const> = ui_keys.meta

-- How many of those typing the status bar names
local typing_shown <const> = 2

-- How many buffers with unseen messages the status bar names
local active_shown <const> = 4

local function chat_renderer(win, msg)
    local text = msg[2] or ''
    local action = msg.command == 'PRIVMSG' and message_text.action(text)
    addircstr(win, action or text)
end

local renderer = {
    PRIVMSG = chat_renderer,
    NOTICE = chat_renderer,
    WALLOPS = function(win, msg) addircstr(win, msg[1] or '') end,
}
renderer.OPERWALL = renderer.WALLOPS

function renderer.JOIN(win, msg)
    draw.italic(win)
    win:waddstr 'join '
    draw.normal(win)
    win:waddstr(scrub(msg.user or '?'), '@', scrub(msg.host or '?'))
    local account = msg[2]
    if account then
        if account ~= '*' then
            draw.magenta(win)
            win:waddstr ' a:'
            draw.normal(win)
            win:waddstr(scrub(account))
        end
        draw.magenta(win)
        win:waddstr ' r:'
        addircstr(win, msg[3] or '')
    end
end

function renderer.PART(win, msg)
    draw.italic(win)
    win:waddstr 'part '
    addircstr(win, msg[2] or '')
end

function renderer.QUIT(win, msg)
    draw.italic(win)
    win:waddstr 'quit '
    addircstr(win, msg[1] or '')
end

function renderer.NICK(win, msg)
    draw.italic(win)
    win:waddstr 'nick '
    draw.normal(win)
    win:waddstr(scrub(msg[1]))
end

function renderer.KICK(win, msg)
    draw.italic(win)
    win:waddstr 'kick '
    draw.italic_(win)
    win:waddstr(scrub(msg[2] or ''), ': ')
    addircstr(win, msg[3] or '')
end

function renderer.MODE(win, msg)
    draw.italic(win)
    win:waddstr 'mode'
    draw.italic_(win)
    for i = 2, #msg do
        win:waddstr(' ', scrub(msg[i]))
    end
end

function renderer.TOPIC(win, msg)
    draw.italic(win)
    win:waddstr 'topic '
    addircstr(win, msg[2] or '')
end

function renderer.ACCOUNT(win, msg)
    draw.italic(win)
    if msg[1] == '*' then
        win:waddstr 'log-out'
    else
        win:waddstr 'log-in '
        draw.italic_(win)
        win:waddstr(scrub(msg[1] or ''))
    end
end

function renderer.CHGHOST(win, msg)
    draw.italic(win)
    win:waddstr 'host '
    draw.italic_(win)
    win:waddstr(scrub(msg[1] or ''), '@', scrub(msg[2] or ''))
end

-- an error about a channel: the nick it names, if any, and the reason
local function channel_error(win, msg)
    draw.italic(win)
    win:waddstr 'refused '
    if chat.channel_errors[msg.command] == 3 then
        draw.normal(win)
        win:waddstr(scrub(msg[2] or ''), ' ')
    end
    addircstr(win, msg[#msg] or '')
end
for n in pairs(chat.channel_errors) do
    renderer[n] = channel_error
end

renderer[N.ERR_LINKCHANNEL] = function(win, msg)
    draw.italic(win)
    win:waddstr 'forward '
    draw.normal(win)
    win:waddstr(scrub(msg[2] or ''), ' → ', scrub(msg[3] or ''))
end

-- Inspect the message with msgid `id`, scrolled to (see reveal)
local function jump(ctx, buffer, id)
    local msg = chat.find(buffer, id)
    if not msg then
        log.add('error', 'the message replied to is not in this buffer')
        return
    end
    control.open_detail('message', ctx.net, msg)
    ctx.vs.reveal = msg
end

local function render_msg(ctx, win, buffer, msg)
    local command = msg.command
    local source = msg.nick or (msg.source or '?'):match '^[^.!]*'
    local action = command == 'PRIVMSG' and message_text.action(msg[2] or '')

    -- between the time and the sender, ▸ marks a mention in magenta, and
    -- in yellow the message that had made the buffer unseen when it came
    -- into sight
    local first_unseen = ctx.vs.unseen and ctx.vs.unseen[buffer]
    if msg.mention then
        draw.magenta(win)
        win:waddstr '▸'
    elseif msg == first_unseen then
        draw.yellow(win)
        win:waddstr '▸'
    else
        win:waddstr ' '
    end

    if source == '>>>' then
        local color
        source, color = draw.outbound(msg)
        color(win)
    elseif action then
        draw.blue(win)
    elseif command == 'PRIVMSG' then
        draw.cyan(win)
    elseif command == 'NOTICE' then
        draw.green(win)
    else
        draw.magenta(win)
    end
    -- ours, shown in a channel (channel-context), names whom it went to
    -- in place of >>> or our nick
    if msg.context == '<' then
        source = (source:match '^(.-)>>>$' or '') .. (msg[1] or '?')
    end

    -- the inspected message shows its sender as a button would
    local detail = control.detail()
    local marked = detail and detail.data == msg
    ctx.add_button(win, string.format('%16.16s', scrub(source)), function()
        control.open_detail('message', ctx.net, msg)
    end, not marked)

    local label = msg.statusmsg or msg.context
    if label then
        draw.red(win)
        win:waddstr(scrub(label))
    else
        win:waddstr ' '
    end
    draw.normal(win)

    local parent = msg.tags and msg.tags['+reply']
    if parent then
        ctx.add_button(win, '↩', function() jump(ctx, buffer, parent) end, true)
        win:waddstr ' '
    end

    local h = renderer[command]
    if h then h(win, msg) end
end

-- The buffers showing their hidden messages, kept by the buffer itself
-- so a renamed private buffer keeps it
local function showing(vs)
    local set = vs.showing
    if not set then
        set = setmetatable({}, {__mode = 'k'})
        vs.showing = set
    end
    return set
end

-- What a filter searches: the source, command and arguments, without
-- formatting, and a message's text as mentions and hide rules see it
-- (lib/message_text.lua)
local function haystack(msg)
    local args = {}
    for i, arg in ipairs(msg) do args[i] = arg end
    local text = message_text.of(msg)
    if text then args[2] = text end
    local parts = {tostring(msg.command), table.concat(args, ' ')}
    if msg.source then table.insert(parts, 1, msg.source) end
    return strip_formatting(table.concat(parts, ' '))
end

-- Buffer names of a network, sorted by folded name
local function sorted_names(net)
    local list = {}
    for key, buffer in pairs(chat.get(net).buffers) do
        table.insert(list, {key, buffer.name})
    end
    table.sort(list, function(a, b) return a[1] < b[1] end)
    return list
end

local function step_buffer(ctx, forward)
    local net = ctx.net
    local names = sorted_names(net)
    if #names == 0 then return end
    local current = talk.target(net)
    local key = current and chat.fold(net, current)
    local index
    for i, entry in ipairs(names) do
        if entry[1] == key then index = i end
    end
    if index then
        index = (index - 1 + (forward and 1 or -1)) % #names + 1
    else
        index = 1
    end
    talk.set_target(net, names[index][2])
end

-- Which of a buffer's messages the view shows, nil for all: a filter
-- searches every message, hidden or not
local function shown_filter(ctx, buffer)
    local pattern = control.filter(ctx.id)
    if pattern then
        return function(msg) return matching.safematch(haystack(msg), pattern) end
    elseif not showing(ctx.vs)[buffer] then
        return function(msg) return not chat.hidden(buffer, msg) end
    end
end

local function current_buffer(ctx)
    if not (ctx.net and common.enabled(ctx.net, 'chat')) then return nil end
    local target = talk.target(ctx.net)
    return target and chat.buffer(ctx.net, target), target
end

-- Inspect the message shown before the inspected one (`older`), or the one
-- after it, scrolled into view and at the level the detail had; with none
-- of the buffer's inspected, older starts at the newest
local function step(ctx, older)
    local buffer = current_buffer(ctx)
    if not buffer then return end
    local show = shown_filter(ctx, buffer)
    local detail = control.detail()
    local inspected = detail and detail.kind == 'message' and detail.data or nil
    local list, at = {}, nil
    for msg in OrderedMap.each(buffer.messages) do
        if not show or show(msg) then
            table.insert(list, msg)
            if msg == inspected then at = #list end
        end
    end
    local pick
    if at then
        pick = list[older and at + 1 or at - 1]
    elseif older then
        pick = list[1]
    end
    if not pick then return end
    -- found only with a message inspected
    ---@diagnostic disable-next-line: need-check-nil
    local level = at and detail.level
    control.open_detail('message', ctx.net, pick)
    control.detail().level = level
    ctx.vs.reveal = pick
end

-- The inspected message, when the shown buffer holds it
local function inspected_here(ctx)
    local buffer = current_buffer(ctx)
    local detail = control.detail()
    local msg = buffer and detail and detail.kind == 'message' and detail.data
    ---@cast buffer -nil there is a message only with a buffer
    if msg and chat.holder(ctx.net, msg, buffer.name) == buffer then return msg end
end

-- Whether the shown buffer takes lines: not a server's, which says so; a
-- broadcast mask's does
local function takes_lines(ctx)
    local target = talk.target(ctx.net)
    if target and chat.is_server_name(ctx.net, target) then
        log.add('error', '%s is a server, which takes no messages', target)
        return false
    end
    return true
end

local keys = {
    [meta 'h'] = function(ctx)
        local buffer = current_buffer(ctx)
        if not buffer then return end
        local set = showing(ctx.vs)
        set[buffer] = not set[buffer] or nil
    end,
    [string.byte 'n'] = function(ctx) step_buffer(ctx, true) end,
    [string.byte 'p'] = function(ctx) step_buffer(ctx, false) end,
    [string.byte 'j'] = function(ctx) control.open_detail('jump', ctx.net, {}) end,
    [string.byte 'i'] = function(ctx)
        local buffer, target = current_buffer(ctx)
        local open = talk.opener(ctx.net, buffer and buffer.name or target)
        if open then open() end
    end,
    [string.byte '['] = function(ctx) step(ctx, true) end,
    [string.byte ']'] = function(ctx) step(ctx, false) end,
    -- nothing without a message inspected here, or the capability
    [string.byte 'r'] = function(ctx)
        local msg = takes_lines(ctx) and inspected_here(ctx)
        if msg then talk.reply_to(ctx.net, msg) end
    end,
    [string.byte 'w'] = function(ctx)
        local msg = takes_lines(ctx) and inspected_here(ctx)
        if msg then talk.whisper_to(ctx.net, msg) end
    end,
    [meta_ctrl 'k'] = function(ctx)
        -- a line being typed stays with the buffer it was meant for
        if HUB.state.ui.input.mode then return end
        local target = talk.target(ctx.net)
        if target then chat.close(ctx.net, target) end
    end,
}

-- the input modes, for a buffer that takes lines
for k, mode in pairs {[string.byte 't'] = 'talk', [meta 't'] = 'quiet',
                      [string.byte 'a'] = 'action', [string.byte 'T'] = 'notice'} do
    keys[k] = function(ctx)
        if not takes_lines(ctx) then return end
        editor.reset(control.editor())
        control.set_input_mode(mode)
    end
end

-- @ and + toggle sending to the channel's ops or voiced users (STATUSMSG)
local function toggle_statusmsg(ctx, prefix)
    local net = ctx.net
    local irc = HUB.state.nets[net].irc
    local target = talk.target(net)
    if not (irc and target and irc_model.is_channel_name(irc, target)) then
        log.add('error', 'only a channel takes %s', prefix)
    elseif not irc.statusmsg:find(prefix, 1, true) then
        log.add('error', '%s does not take %s (STATUSMSG)', net, prefix)
    elseif talk.statusmsg(net) == prefix then
        talk.set_statusmsg(net, nil)
    else
        talk.set_statusmsg(net, prefix)
    end
end

for prefix in ('@+'):gmatch '.' do
    keys[string.byte(prefix)] = function(ctx) toggle_statusmsg(ctx, prefix) end
end

return {
    id = 'buffer',
    title = 'buffer',
    scope = 'net',
    feature = 'chat',

    render = function(ctx, win)
        if not ctx.net then
            win:waddstr 'No network selected\n'
            return
        end
        if not common.enabled(ctx.net, 'chat') then
            win:waddstr(ctx.net .. ' does not have the chat feature\n')
            return
        end
        -- with none chosen, show the one Meta-A would, else the first
        if not talk.target(ctx.net) then
            local best = chat.next_buffer(ctx.net, '')
            if best then talk.set_target(ctx.net, best.name) end
        end
        local buffer, target = current_buffer(ctx)
        if not buffer then
            win:waddstr(target and ('No buffer ' .. scrub(target) .. '\n') or 'No buffer: /talk <target>\n')
            return
        end

        -- the message that made the buffer unseen is taken when the
        -- buffer comes into sight: switched to, or seen again after another
        -- view or with the terminal focused again, unless nothing came
        -- meanwhile. It stays marked while the buffer stays in sight. Weak,
        -- so a closed buffer goes.
        local focused = tty.focused()
        local frame = HUB.state.ui.frame
        local unseen = ctx.vs.unseen
        local shown = unseen and unseen[buffer] ~= nil
        if not shown then
            ctx.vs.unseen = setmetatable({[buffer] = buffer.first_unseen or false}, {__mode = 'k'})
        elseif focused and ctx.vs.watched ~= frame - 1 and buffer.first_unseen then
            unseen[buffer] = buffer.first_unseen
        end

        -- seen only while someone can see it
        if focused then
            chat.look(buffer)
            ctx.vs.watched = frame
            dispatch.route 'notify.dismiss' (ctx.net, target)
        end

        -- a message to bring into view clears what would hide it
        local show = shown_filter(ctx, buffer)
        local reveal = ctx.vs.reveal
        if reveal and show and not show(reveal) then
            control.set_filter(ctx.id, nil)
            if chat.hidden(buffer, reveal) then showing(ctx.vs)[buffer] = true end
            show = shown_filter(ctx, buffer)
        end
        if reveal then
            ctx.vs.reveal = nil
            draw.scroll_to(ctx.vs, ctx.rows, buffer.messages, show, function(msg) return msg == reveal end)
        end
        draw.draw_rotation(win, ctx.vs, 0, ctx.rows, buffer.messages, show, function(w, msg)
            render_msg(ctx, w, buffer, msg)
        end)
    end,

    -- Esc clears the talk settings; it also scrolls back to the newest
    reset = function()
        local net = control.current_net()
        if net then talk.clear_settings(net) end
    end,

    modes = function(ctx)
        local buffer = current_buffer(ctx)
        return {buffer and showing(ctx.vs)[buffer] and 'show' or nil}
    end,

    terminal_title = function(ctx)
        return ctx.net and talk.target(ctx.net)
    end,

    keypress = function(ctx, key)
        local h = keys[key]
        if h and ctx.net then
            h(ctx)
            return true
        end
    end,

    -- ← back to the previous buffer, the target behind its STATUSMSG
    -- prefix (red) and before its other talk settings (red), colored by whether we can reach it and in italics when
    -- it is a nick known to be away, who is typing there, then buffers
    -- with unseen messages (magenta for mentions): a few, mentions first,
    -- then how many more (click it for the jump list)
    status = function(ctx, win)
        local net = ctx.net
        if not (net and common.enabled(net, 'chat')) then return end
        local rec = HUB.state.nets[net]
        local irc = rec.irc
        local target = talk.target(net)

        if target then
            ctx.fragment(win)
            -- ← goes back to the previous buffer, as Meta-S does
            local previous = ctx.vs.previous and ctx.vs.previous[net]
            if previous then
                local _, x1 = ncurses.getyx(win)
                win:waddstr '←'
                local _, x2 = ncurses.getyx(win)
                ctx.add_click(tty_height - 1, x1, x2, function() talk.set_target(net, previous) end)
                win:waddstr ' '
            end
            local prefix = talk.statusmsg(net)
            if prefix then
                draw.red(win)
                win:waddstr(prefix)
            end
            local live = common.connected(net)
            if not live then
                draw.yellow(win)
            elseif irc_model.is_channel_name(live, target) then
                if irc_model.get_channel(live, target) then draw.green(win) else draw.red(win) end
            elseif irc_model.has_monitor(live) and irc_model.get_monitor(live, target) then
                local entry = irc_model.get_monitor(live, target)
                ---@cast entry -nil found by the condition above
                if entry.user then
                    if entry.user.away then draw.magenta(win) else draw.green(win) end
                else
                    draw.red(win)
                end
            else
                draw.yellow(win)
            end
            local buffer = chat.buffer(net, target)
            local name = buffer and buffer.name or target
            local _, x1 = ncurses.getyx(win)
            draw.bold(win)
            local user = irc and irc_model.find_user(irc, target)
            if user and user.away then draw.italic(win) end
            win:waddstr(scrub(name))
            draw.normal(win)
            -- a channel's name opens its information, a nick's or a
            -- server's what we know of it, connected or not; a broadcast
            -- mask's nothing
            local _, x2 = ncurses.getyx(win)
            local open = talk.opener(net, name)
            if open then ctx.add_click(tty_height - 1, x1, x2, open) end
            -- the rest of the settings the next line goes out with
            local settings = talk.settings_text(net, true)
            if settings then
                draw.red(win)
                win:waddstr(' ', settings)
                draw.normal(win)
            end

            local nicks = {}
            for _, entry in ipairs(buffer and chat.typing(net, buffer) or {}) do
                if #nicks == typing_shown then break end
                if entry.state == 'active' then
                    table.insert(nicks, scrub(entry.nick))
                end
            end
            if #nicks > 0 then
                ctx.fragment(win)
                draw.italic(win)
                win:waddstr(table.concat(nicks, ', '), '…')
                draw.normal(win)
            end
        end

        -- mentions first, then by name; past active_shown, only a count
        local active, others = {}, {}
        for _, entry in ipairs(sorted_names(net)) do
            local buffer = chat.get(net).buffers[entry[1]]
            if buffer.activity > 0 then
                table.insert(buffer.mention and active or others, buffer)
            end
        end
        table.move(others, 1, #others, #active + 1, active)
        for i = 1, math.min(#active, active_shown) do
            local buffer = active[i]
            ctx.fragment(win)
            if buffer.mention then draw.magenta(win) else draw.yellow(win) end
            local name = buffer.name
            local _, x1 = ncurses.getyx(win)
            win:waddstr(scrub(name))
            local _, x2 = ncurses.getyx(win)
            ctx.add_click(tty_height - 1, x1, x2, function()
                talk.set_target(net, name)
            end)
        end
        if #active > active_shown then
            ctx.fragment(win)
            if active[active_shown + 1].mention then draw.magenta(win) else draw.yellow(win) end
            local _, x1 = ncurses.getyx(win)
            win:waddstr('+', tostring(#active - active_shown))
            local _, x2 = ncurses.getyx(win)
            ctx.add_click(tty_height - 1, x1, x2, function()
                control.open_detail('jump', net, {})
            end)
        end
        draw.normal(win)
    end,

    subscribe = function(sub)
        sub.on('chat.focus', function(ev)
            control.set_current_net(ev.net)
            talk.set_target(ev.net, ev.target)
            control.set_view 'buffer'
        end)
        -- a private buffer renamed with its nick stays shown
        sub.on('chat.rename', function(ev)
            talk.rename(ev.net, ev.from, ev.to)
        end)
        -- a forwarded JOIN takes the buffer we were joining to where we went
        sub.on('chat.forward', function(ev)
            local current = talk.target(ev.net)
            if current and chat.fold(ev.net, current) == chat.fold(ev.net, ev.from) then
                talk.set_target(ev.net, ev.to)
            end
        end)
        -- closing the shown buffer moves to one with a mention, else back
        -- to the previous one (as after Meta-A into a query), else one
        -- with activity, else the next by name; Meta-S no longer goes
        -- back to a closed buffer
        sub.on('chat.buffer', function(ev)
            if ev.opened then return end
            local net = ev.net
            local key = chat.fold(net, ev.target)
            local vs = control.view_state 'buffer'
            local previous = vs.previous and vs.previous[net]
            if previous and chat.fold(net, previous) == key then
                previous = nil
                vs.previous[net] = nil
            end
            -- reopened, it starts without settings
            talk.clear_settings(net, ev.target)
            local current = talk.target(net)
            if current and chat.fold(net, current) == key then
                local best = chat.next_buffer(net, key, true)
                if not (best and best.mention) then
                    best = previous and chat.buffer(net, previous)
                        or best or chat.next_buffer(net, key)
                end
                talk.set_target(net, best and best.name)
                if best and previous and chat.fold(net, previous) == chat.fold(net, best.name) then
                    previous = nil
                end
                vs.previous[net] = previous
            end
        end)
    end,
}
