-- An IRC message in the detail pane, at one of three levels, which the
-- control at the top, [summary|message|raw], switches between (the level
-- shown lit):
--
--   summary  what it means, for a command that has one; the pane opens
--            here when there is one. The channels and nicks it names
--            click for their panes, ← coming back
--   message  as the server sent it: tags, source, our delivery and the
--            server's receipt, command and arguments
--   raw      that with its strings escaped, and a chip that copies the
--            whole line, tags and all, as one escaped string: selected on
--            the screen, it would come in pieces with line breaks
--
-- After it, the places the message can be shown, each marked with an
-- arrow as a jump and not a mode: →buffer, for a message a chat buffer
-- holds, shows that buffer (the one shown, when it is among them)
-- scrolled to the message, marked as the one inspected; →console, for
-- one the network's console holds, shows it there; →parent, for a reply
-- whose buffer holds the message it answers, shows that message here,
-- ← coming back. A line under them names the hide rule that decided the
-- message in that buffer (chat/hide.lua), when one did.

local chat        <const> = require 'hub.features.chat'
local clicks      <const> = require 'hub.ui.clicks'
local command_color <const> = require 'hub.ui.command_color'
local control     <const> = require 'hub.ui.control'
local draw        <const> = require 'hub.ui.draw'
local fields      <const> = require 'hub.ui.fields'
local irc_model   <const> = require 'hub.net.irc'
local ircd        <const> = require 'hub.net.ircd'
local message_text <const> = require 'hub.lib.message_text'
local numerics    <const> = require 'hub.lib.numerics'
local OrderedMap  <const> = require 'hub.lib.OrderedMap'
local read        <const> = require 'hub.ui.details.replies.read'
local replies     <const> = require 'hub.ui.details.replies'
local scrub       <const> = require 'hub.lib.scrub'
local send        <const> = require 'hub.net.send'
local snote       <const> = require 'hub.net.snote'
local sorted      <const> = require 'hub.lib.sorted'
local tablex      <const> = require 'pl.tablex'
local talk        <const> = require 'hub.ui.talk'
local tty         <const> = require 'hub.runtime.tty'

local M = {kind = 'message'}

--- What the levels draw with: the pane's context, with the line of the
--- message in the buffer that holds it, for what chat makes of it there.
--- The detail keeps the line, for when the buffer closes or drops it; nil
--- when no buffer has held it while the pane was open.
---@class hub.MessageContext: hub.ViewContext
---@field line hub.ChatLine|nil

local escapes <const> = {
    ['"'] = '\\"',
    ['\\'] = '\\\\',
    ['\a'] = '\\a',
    ['\b'] = '\\b',
    ['\f'] = '\\f',
    ['\n'] = '\\n',
    ['\r'] = '\\r',
    ['\t'] = '\\t',
    ['\v'] = '\\v',
}

local function rawstr(str)
    str = string.gsub(str, '[\x00-\x1f"\\\x7f-\xff]', function(c)
        return escapes[c] or string.format('\\x%02x', string.byte(c))
    end)
    return '"' .. str .. '"'
end

function M.title(detail)
    local msg = detail.data
    local name = ircd.numeric_name(detail.net, msg.command)
    return string.format('message %s%s', scrub(tostring(msg.command)), name and ' ' .. name or '')
end

-- Shared parts ======================================================

-- What the rate limit did with our line, and its color; nil when it never
-- held it back
local function delivery_text(msg)
    local delivery = msg.delivery
    if not delivery then return nil end
    if delivery.state == 'sent' then
        return string.format('sent after %.1f s in the queue', delivery.delay)
    end
    return delivery.state, draw.yellow
end

-- The server's receipt of our labeled line, and its color; nil without one
local function receipt_text(line)
    local receipt = line and line.receipt
    if not receipt then return nil end
    ---@cast line -nil it has a receipt
    local color = receipt == 'received' and draw.green or receipt == 'rejected' and draw.red or draw.yellow
    if line.rejection then return receipt .. ': ' .. scrub(line.rejection), color end
    return receipt, color
end

-- Width of a summary's label column
local summary_width <const> = 8

-- A line of a summary: its label, then each part {text, color, links =},
-- the text scrubbed already, separated by commas, wrapping under the
-- first. Each link {skip, cells, action} clicks `cells` cells after the
-- part's first `skip`, when the part doesn't wrap before them. Nothing
-- without a part.
local function line(ctx, win, label, parts)
    if #parts == 0 then return end
    fields.label(win, label, summary_width)
    for i, part in ipairs(parts) do
        if part[2] then part[2](win) end
        local y1, x1 = ncurses.getyx(win)
        if i > 1 then x1 = x1 + 1 end
        draw.wrap_text(win, (i > 1 and ' ' or '') .. part[1] .. (i < #parts and ',' or ''),
            ctx.cols, summary_width + 2)
        local y2 = ncurses.getyx(win)
        for _, link in ipairs(part.links or {}) do
            -- the first part starts the value column, so what starts it
            -- stays on its row however the rest wraps
            if (i == 1 and link[1] == 0) or y1 == y2 then
                ctx.add_click(y1, x1 + link[1], x1 + link[1] + link[2], link[3])
            end
        end
        draw.normal(win)
    end
    win:waddstr '\n'
end

-- A part naming channels or nicks, each clicked for its pane (← comes
-- back here): pieces are text between the names, and {name} for a name;
-- a name that opens nothing (a broadcast mask's) is only text
local function named(net, pieces, color)
    local text, links = '', {}
    for _, piece in ipairs(pieces) do
        if type(piece) == 'table' then
            local shown = scrub(piece[1])
            local open = talk.opener(net, piece[1])
            if open then table.insert(links, {draw.width(text), draw.width(shown), open}) end
            text = text .. shown
        else
            text = text .. piece
        end
    end
    return {text, color, links = links}
end

-- Text with its formatting under a label, wrapping under its column
local function formatted(ctx, win, label, text)
    fields.label(win, label, summary_width)
    fields.text(ctx, win, text, summary_width + 2)
    win:waddstr '\n'
end

-- Text a user gave, such as a reason, unless they gave none
local function reason(ctx, win, label, text)
    if text and text ~= '' then formatted(ctx, win, label, text) end
end

-- Arguments first to last, on one line, unless there are none
local function args_line(ctx, win, msg, first, last)
    if first > last then return end
    local args = {}
    for i = first, last do table.insert(args, scrub(msg[i])) end
    line(ctx, win, 'args', {{table.concat(args, ' ')}})
end

-- Parts that say when a message was sent, after `parts`: by its
-- server-time tag, else when it came or we sent it, written alike. History
-- without a tag doesn't tell.
local function stamped(parts, msg)
    local time = msg.tags.time or not msg.replayed and draw.date('!%Y-%m-%dT%H:%M:%SZ', msg.epoch) or '?'
    table.insert(parts, {'at ' .. scrub(time)})
    if msg.replayed then
        table.insert(parts, {'from history', draw.yellow})
    end
    return parts
end

-- Parts that say who set something and when, as far as we know: `time`
-- in epoch seconds
local function set_by(net, who, time)
    local parts = {}
    if who then
        local nick, rest = who:match '^([^!]*)(.*)$'
        table.insert(parts, named(net, {'by ', {nick}, scrub(rest)}))
    end
    if time then
        local ago = math.max(0, os.time() - time)
        table.insert(parts, {draw.date('%Y-%m-%d %H:%M', time) .. ', ' .. draw.duration(ago) .. ' ago'})
    end
    return parts
end

-- The sender's prefix modes in a channel as of the message, read out
local function rank_text(irc, msg)
    if msg.replayed then return 'rank unknown, from history' end
    local modes = msg.member_modes
    if not modes then return 'not a member' end
    local prefixes, letters = {}, {}
    if irc then
        for i = 1, #irc.prefixes do
            local p = irc.prefixes:sub(i, i)
            local mode = irc.prefix_to_mode[p]
            if mode and modes[mode] then
                table.insert(prefixes, p)
                table.insert(letters, mode)
            end
        end
    end
    -- modes the network no longer has a prefix for
    for mode in sorted.pairs(modes) do
        if not tablex.find(letters, mode) then table.insert(letters, mode) end
    end
    if #letters == 0 then return 'no channel modes' end
    local text = '+' .. table.concat(letters)
    if #prefixes > 0 then text = table.concat(prefixes) .. ' ' .. text end
    return text
end

-- A tag's value, or nil when it has none
local function tag_value(tags, key)
    local v = tags[key]
    if v ~= nil and v ~= true and v ~= '' then return v end
end

-- Who sent the message, on three lines, each left out with nothing to
-- say: where it came from, the identity behind it, and its role (rank in
-- the channel it was sent to, bot, oper). Every summary starts with it.
local function sender(ctx, win, msg)
    local irc = irc_model.of(ctx.net)
    local tags = msg.tags
    local ours = msg.source == '>>>'

    local from, identity, role = {}, {}, {}
    if ours then
        table.insert(from, {'you', draw.bold})
        if irc and irc.nick then table.insert(from, named(ctx.net, {{irc.nick}})) end
    elseif msg.nick then
        local address = ''
        if msg.user or msg.host then
            address = ' ' .. scrub(msg.user or '?') .. '@' .. scrub(msg.host or '?')
        end
        table.insert(from, named(ctx.net, {{msg.nick}, address}, draw.bold))
        local realhost = tag_value(tags, 'solanum.chat/realhost')
        if realhost and realhost ~= msg.host then table.insert(from, {'real host ' .. scrub(realhost)}) end

        local caps = irc and irc.caps_enabled or {}
        local account = tag_value(tags, 'account')
        -- identified means the nick belongs to the account, grouped or not
        local identified = tags['solanum.chat/identified'] ~= nil
        if account then
            table.insert(identity, {'account ' .. scrub(account)})
            if not identified and irc and irc_model.fold(irc, account) ~= irc_model.fold(irc, msg.nick) then
                table.insert(identity, {'not the nick', draw.yellow})
            end
        elseif caps['account-tag'] then
            table.insert(identity, {'not logged in', draw.yellow})
        end
        if identified then
            table.insert(identity, {'identified', draw.green})
        elseif caps['solanum.chat/identify-msg'] then
            table.insert(identity, {'not identified', draw.yellow})
        end

        if tags.bot ~= nil or tags['draft/bot'] ~= nil then
            table.insert(role, {'bot', draw.magenta})
        end
        local oper = tags['solanum.chat/oper']
        if oper ~= nil then
            local name = tag_value(tags, 'solanum.chat/oper')
            table.insert(role, {name and 'oper ' .. scrub(name) or 'oper', draw.green})
        end
    elseif msg.source then
        table.insert(from, {scrub(msg.source), draw.bold})
        table.insert(from, {'server'})
    end
    if (msg.nick or ours) and irc and irc_model.sent_to_channel(irc, msg) then
        table.insert(role, 1, {rank_text(irc, msg)})
    end

    line(ctx, win, 'from', from)
    line(ctx, win, 'identity', identity)
    line(ctx, win, 'role', role)
end

-- Summaries, by command, after the sender ============================

local summaries = {}

-- What kind of chat line a PRIVMSG or NOTICE is (message, notice,
-- action, CTCP), scrubbed, and its text without CTCP framing
local function chat_kind(msg)
    local text = msg[2] or ''
    local ctcp, args = message_text.ctcp(text)
    if ctcp == 'ACTION' then
        return 'action', args
    elseif ctcp then
        return 'CTCP ' .. scrub(ctcp) .. (msg.command == 'NOTICE' and ' reply' or ''), args
    end
    return msg.command == 'NOTICE' and 'notice' or 'message', text
end

-- The message a reply answers (its +reply tag names the msgid), when
-- the buffer holding the reply holds it too, and that buffer; nil for a
-- message that answers none
local function parent_of(net, msg)
    local id = tag_value(msg.tags, '+reply')
    if not id then return nil end
    local buffer = net and chat.holder(net, msg, talk.target(net))
    local answered = buffer and chat.find(buffer, id)
    local parent = answered and answered.msg
    if parent and not message_text.is_chat(parent.command) then parent = nil end
    return parent, buffer
end

-- What a reply answers: the kind of line and its sender, the nick clicked
-- for its pane (← comes back), then its text
local function replied_to(ctx, win, msg)
    local net = ctx.net
    local parent, buffer = parent_of(net, msg)
    if not parent then
        local where = buffer and ', not in ' .. scrub(buffer.name) or ''
        line(ctx, win, 'reply to', {{'an earlier message' .. where, draw.yellow}})
        return
    end
    local kind, text = chat_kind(parent)
    local who = parent.source == '>>>' and 'you' or {parent.nick or parent.source or '?'}
    line(ctx, win, 'reply to', {named(net, {kind .. ' from ', who})})
    formatted(ctx, win, 'original', text)
end

-- A PRIVMSG or NOTICE between users or to a channel: how it was sent,
-- what it answers, what became of our own, and the text
local function chat_summary(ctx, win, msg)
    local prefix = msg.statusmsg
    local target = (msg[1] or ''):sub(#(prefix or '') + 1)
    local kind, text = chat_kind(msg)
    local net = ctx.net
    local sent = {named(net, {kind .. ' to ', {target}})}
    if prefix then
        table.insert(sent, {scrub(prefix) .. ' and above only', draw.red})
    end
    local irc = irc_model.of(ctx.net)
    local channel = not prefix and not irc_model.is_channel_name(irc, target)
        and irc_model.channel_context_name(irc, msg.tags)
    if channel then
        table.insert(sent, named(net, {'privately, in ', {channel}}, draw.red))
    end
    line(ctx, win, 'sent', stamped(sent, msg))
    if tag_value(msg.tags, '+reply') then replied_to(ctx, win, msg) end

    local fate = {}
    for _, part in ipairs {{delivery_text(msg)}, {receipt_text(ctx.line)}} do
        if part[1] then table.insert(fate, part) end
    end
    line(ctx, win, 'delivery', fate)

    formatted(ctx, win, 'text', text)
end

summaries.PRIVMSG = chat_summary
summaries.NOTICE = chat_summary

-- Topic text under a label, or what stands in for it
local function topic_line(ctx, win, label, topic)
    if topic == nil then
        line(ctx, win, label, {{'not known', draw.yellow}})
    elseif topic == '' then
        line(ctx, win, label, {{'none', draw.yellow}})
    else
        formatted(ctx, win, label, topic)
    end
end

-- A topic change: the new topic and the one it replaced
function summaries.TOPIC(ctx, win, msg)
    line(ctx, win, 'changed', stamped({named(ctx.net, {'topic of ', {msg[1] or '?'}})}, msg))

    if msg[2] == '' then
        line(ctx, win, 'topic', {{'cleared', draw.yellow}})
    else
        topic_line(ctx, win, 'topic', msg[2])
    end

    local before = msg.topic_before or {}
    topic_line(ctx, win, 'before', before.topic)
    line(ctx, win, 'was set', set_by(ctx.net, before.who, before.time))
end

-- Joining a channel: with extended-join, the realname too
function summaries.JOIN(ctx, win, msg)
    line(ctx, win, 'joined', stamped({named(ctx.net, {{msg[1] or '?'}})}, msg))
    reason(ctx, win, 'realname', msg[3])
end

function summaries.PART(ctx, win, msg)
    line(ctx, win, 'left', stamped({named(ctx.net, {{msg[1] or '?'}})}, msg))
    reason(ctx, win, 'reason', msg[2])
end

function summaries.INVITE(ctx, win, msg)
    line(ctx, win, 'invited', stamped({named(ctx.net, {{msg[1] or '?'}, ' to ', {msg[2] or '?'}})}, msg))
end

function summaries.KICK(ctx, win, msg)
    line(ctx, win, 'kicked', stamped({named(ctx.net, {{msg[2] or '?'}, ' from ', {msg[1] or '?'}})}, msg))
    reason(ctx, win, 'reason', msg[3])
end

-- A quit reason of two server names is how a netsplit reads; servers
-- that hide their names show non-opers `*.net *.split` instead
local function netsplit(text)
    return text and text:match '^[%w*-]+%.[%w.-]+ [%w*-]+%.[%w.-]+$' ~= nil
end

function summaries.QUIT(ctx, win, msg)
    local quit = stamped({}, msg)
    if netsplit(msg[1]) then table.insert(quit, 1, {'netsplit', draw.yellow}) end
    line(ctx, win, 'quit', quit)
    reason(ctx, win, 'reason', msg[1])
    local channels = {}
    for _, name in ipairs(msg.channels or {}) do table.insert(channels, named(ctx.net, {{name}})) end
    line(ctx, win, 'left', channels)
end

function summaries.NICK(ctx, win, msg)
    line(ctx, win, 'renamed', stamped({named(ctx.net, {'to ', {msg[1] or '?'}}, draw.bold)}, msg))
end

function summaries.ACCOUNT(ctx, win, msg)
    local account = msg[1]
    local change = account == '*' and {'logged out', draw.yellow}
        or {'logged in as ' .. scrub(account or '?'), draw.green}
    line(ctx, win, 'account', stamped({change}, msg))
end

-- The source holds the old user@host, which `from` shows
function summaries.CHGHOST(ctx, win, msg)
    local now = 'now ' .. scrub(msg[1] or '?') .. '@' .. scrub(msg[2] or '?')
    line(ctx, win, 'host', stamped({{now, draw.bold}}, msg))
end

function summaries.SETNAME(ctx, win, msg)
    line(ctx, win, 'realname', stamped({{'changed'}}, msg))
    formatted(ctx, win, 'to', msg[1] or '')
end

local function wallops_summary(ctx, win, msg)
    line(ctx, win, 'sent', stamped({{msg.command == 'OPERWALL' and 'operwall' or 'wallops'}}, msg))
    formatted(ctx, win, 'text', msg[1] or '')
end

summaries.WALLOPS = wallops_summary
summaries.OPERWALL = wallops_summary

function summaries.MODE(ctx, win, msg)
    local irc = irc_model.of(ctx.net)
    local target = msg[1] or '?'
    -- the network's model, for a channel's modes
    local chan_irc = irc and irc_model.is_channel_name(irc, target) and irc or nil
    line(ctx, win, 'changed', stamped({named(ctx.net, {'modes of ', {target}})}, msg))

    -- without chan_irc, for user modes, none takes an argument
    for i, change in ipairs(irc_model.mode_changes(chan_irc, msg[2] or '', msg, 3)) do
        local sign, flag, arg = change.sign, change.flag, change.arg
        if i == 1 then
            fields.label(win, 'modes', summary_width)
        else
            win:waddstr(string.rep(' ', summary_width + 2))
        end
        if sign == '+' then draw.green(win) else draw.red(win) end
        win:waddstr(sign, scrub(flag))
        draw.normal(win)
        if arg then
            win:waddstr ' '
            -- a prefix mode's argument is a member's nick
            if chan_irc and chan_irc.mode_to_prefix[flag] then
                talk.draw_name(ctx, win, ctx.net, arg)
            else
                win:waddstr(scrub(arg))
            end
        end
        local name
        if chan_irc then
            local prefix = chan_irc.mode_to_prefix[flag]
            local meant = replies.of(ctx.net)
            name = prefix and meant.prefix_names[prefix] or meant.mode_names[flag]
        end
        if name then
            draw.blue(win)
            win:waddstr(' ', name)
            draw.normal(win)
        end
        win:waddstr '\n'
    end
end

-- A server notice: what the parser made of it
local function snotice_summary(ctx, win, msg)
    line(ctx, win, 'sent', stamped({{'server notice'}}, msg))
    local note = snote.parse(ctx.net, msg)
    line(ctx, win, 'name', {{note and note.name or '?', draw.magenta}})
    for k, v in sorted.pairs(note or {}) do
        if k ~= 'name' then line(ctx, win, k, {{scrub(tostring(v))}}) end
    end
end

-- The first line of a numeric's summary: its name and number, whom it
-- is to and when; red for an error
local function reply_header(ctx, win, msg)
    local name = ircd.numeric_name(ctx.net, msg.command)
    local failed = name and name:sub(1, 4) == 'ERR_'
    local reply = (name or 'numeric') .. string.format(' (%03d)', msg.command)
    if msg[1] then reply = reply .. ' to ' .. scrub(msg[1]) end
    line(ctx, win, failed and 'error' or 'reply', stamped({{reply, failed and draw.red or nil}}, msg))
end

-- An error reply without fields of its own: its arguments, and the text
-- that says what went wrong, which errors end with
local function error_summary(ctx, win, msg)
    reply_header(ctx, win, msg)
    args_line(ctx, win, msg, 2, #msg - 1)
    if #msg > 1 then formatted(ctx, win, 'text', msg[#msg]) end
end

-- A reply's argument, by the kind its field gives it
-- (ui/details/replies/solanum.lua)
local function reply_field(ctx, win, label, kind, value)
    local n = tonumber(value)
    if kind == 'text' then
        formatted(ctx, win, label, value)
    elseif kind == 'time' and n then
        line(ctx, win, label, set_by(nil, nil, n))
    elseif kind == 'secs' and n then
        line(ctx, win, label, {{draw.duration(n)}})
    elseif kind == 'mins' and n then
        line(ctx, win, label, {n == 0 and {'permanent'} or {draw.duration(n * 60) .. ' left'}})
    elseif kind == 'line' then
        local name = replies.of(ctx.net).line_types[value]
        line(ctx, win, label, {{name or scrub(value), draw.bold}})
    elseif kind == 'reasons' then
        local public, private = value:match '^(.-) *| *(.*)$'
        formatted(ctx, win, label, public or value)
        if private and private ~= '' then formatted(ctx, win, 'oper why', private) end
    elseif kind == 'addr' then
        local addr = replies.address(value)
        line(ctx, win, label, {{addr and scrub(addr) or '(hidden)'}})
    elseif replies.names(label, kind) then
        line(ctx, win, label, {named(ctx.net, {{value}})})
    else
        line(ctx, win, label, {{scrub(value)}})
    end
end

-- A reply with fields (ui/details/replies/solanum.lua): each argument
-- after the target under its label, and any the fields don't name after
-- them
local function reply_summary(ctx, win, msg)
    reply_header(ctx, win, msg)
    local specs = replies.of(ctx.net).fields[msg.command]
    local rest = replies.each_field(specs, msg, function(label, kind, value)
        if value and value ~= '' then reply_field(ctx, win, label, kind, value) end
    end)
    args_line(ctx, win, msg, rest, #msg)
end

-- An auth block (STATS I, or TESTLINE matching no ban), as the network
-- reads it (ui/details/replies/read.lua)
summaries[numerics.RPL_STATSILINE] = function(ctx, win, msg)
    local b = read.auth_block(replies.of(ctx.net), msg)
    local flags = {}
    for _, flag in ipairs(b.flags) do table.insert(flags, {flag[2] .. ' (' .. flag[1] .. ')'}) end

    local block = {{scrub(b.user) .. '@' .. (b.hidden and '(hidden)' or scrub(b.host or '?')), draw.bold}}
    if b.class then table.insert(block, {'class ' .. scrub(b.class)}) end
    line(ctx, win, 'auth', stamped(block, msg))
    line(ctx, win, 'flags', flags)
    if b.spoof then
        line(ctx, win, 'spoof', {{scrub(b.spoof)}})
    elseif b.redirect then
        local port = b.redirect_port and ' port ' .. scrub(b.redirect_port) or ''
        line(ctx, win, 'redirect', {{scrub(b.redirect) .. port}})
    end
    if b.password then line(ctx, win, 'password', {{scrub(b.password)}}) end
    if b.description then reason(ctx, win, 'desc', b.description) end
end

-- A server link (STATS L)
summaries[numerics.RPL_STATSLINKINFO] = function(ctx, win, msg)
    local link = read.link(nil, msg)
    line(ctx, win, 'link', stamped({named(ctx.net, {{link.name or '?'}})}, msg))
    local function traffic(label, messages, kib)
        if messages then line(ctx, win, label, {{scrub(messages) .. ' messages'}, {scrub(kib or '?') .. ' KiB'}}) end
    end
    if link.sendq then line(ctx, win, 'sendq', {{scrub(link.sendq)}}) end
    traffic('sent', link.sent_msgs, link.sent_kib)
    traffic('received', link.recv_msgs, link.recv_kib)
    if link.open then
        line(ctx, win, 'open', {{draw.duration(link.open)}, {'idle ' .. draw.duration(link.idle)}})
    elseif link.times then
        line(ctx, win, 'times', {{scrub(link.times)}})
    end
    if link.caps then line(ctx, win, 'caps', {{scrub(link.caps)}}) end
end

-- The summary of a message, or nil
local function summary_of(net, msg)
    if snote.text(net, msg) then return snotice_summary end
    if summaries[msg.command] then return summaries[msg.command] end
    if replies.of(net).fields[msg.command] then return reply_summary end
    local name = ircd.numeric_name(net, msg.command)
    if name and name:sub(1, 4) == 'ERR_' then return error_summary end
end

-- The message level ==================================================

local function message_level(ctx, win, msg, show_raw)
    local net = ctx.net
    if next(msg.tags) then
        fields.label(win, 'tags')
        -- each tag on its row, in the value column
        for k, v in sorted.pairs(msg.tags) do
            draw.cyan(win)
            win:wmove(ncurses.getyx(win), fields.width + 2)
            win:waddstr(show_raw and rawstr(k) or scrub(k))
            if v == '' or v == true then
                win:waddstr '\n'
            else
                draw.normal(win)
                win:waddstr ': '
                win:waddstr(show_raw and rawstr(v) or scrub(v), '\n')
            end
        end
    end

    if msg.source then
        fields.label(win, 'source')
        win:waddstr(scrub(msg.source), '\n')
    end

    for _, row in ipairs {{'delivery', delivery_text(msg)}, {'receipt', receipt_text(ctx.line)}} do
        if row[2] then
            fields.label(win, row[1])
            if row[3] then row[3](win) end
            win:waddstr(row[2], '\n')
            draw.normal(win)
        end
    end

    fields.label(win, 'command')
    local cmd_color = command_color(net, msg.command)
    if cmd_color then cmd_color(win) end
    draw.bold(win)
    win:waddstr(scrub(tostring(msg.command)))
    draw.bold_(win)
    if not show_raw then
        local name = ircd.numeric_name(net, msg.command)
        if name then
            win:waddstr(' - ', name)
        end
    end
    win:waddstr '\n'

    for i, v in ipairs(msg) do
        fields.label(win, tostring(i))
        if show_raw then
            draw.wrap_text(win, rawstr(v), ctx.cols, fields.width + 2)
        else
            fields.text(ctx, win, v)
        end
        win:waddstr '\n'
    end
end

-- The pane ===========================================================

local levels <const> = {'summary', 'message', 'raw'}

--- The level the detail shows: the one picked, else the summary when
--- there is one.
---@param detail hub.Detail
---@return 'summary'|'message'|'raw'
function M.level(detail)
    return detail.level or (summary_of(detail.net, detail.data) and 'summary' or 'message')
end

function M.render(ctx, win)
    local detail = ctx.vs
    local msg = detail.data
    local shown = M.level(detail)
    local summary = summary_of(ctx.net, msg)

    -- the levels as one control, a segment each, the shown one lit
    local segments = {}
    for _, level in ipairs(levels) do
        if level ~= 'summary' or summary then
            table.insert(segments, {label = level, on = level == shown,
                                    action = function() detail.level = level end})
        end
    end
    ctx.add_segments(win, segments)
    win:waddstr '  '

    -- the jumps, which leave the levels as they are
    local net = ctx.net
    local buffer, held
    if net then buffer, held = chat.holder(net, msg, talk.target(net)) end
    ---@cast ctx hub.MessageContext
    detail.line = held or detail.line
    ctx.line = detail.line
    if buffer then
        local name = buffer.name
        ctx.add_button(win, '→buffer', function()
            control.set_current_net(net)
            talk.set_target(net, name)
            control.set_view 'buffer'
            control.view_state 'buffer'.reveal = msg
        end, true)
        win:waddstr ' '
    end
    local rec = net and HUB.state.nets[net]
    if rec and OrderedMap.find(rec.console, function(other) return other == msg end) then
        ctx.add_button(win, '→console', function()
            control.set_current_net(net)
            control.set_view 'console'
            control.view_state 'console'.reveal = msg
        end, true)
        win:waddstr ' '
    end
    local parent = parent_of(net, msg)
    if parent then
        ctx.add_button(win, '→parent', function()
            control.open_detail('message', net, parent)
        end, true)
        win:waddstr ' '
    end
    if shown == 'raw' then
        fields.fit(ctx, win, clicks.chip_width 'copy')
        -- lit once clicked, as nothing says what the terminal did
        ctx.add_chip(win, 'copy', function()
            tty.copy(rawstr(send.wire(msg)))
            detail.copied = true
        end, detail.copied and 'ok' or nil)
    end
    win:waddstr '\n'
    local decision = held and held.hide
    if decision then
        ---@cast buffer -nil
        draw.yellow(win)
        win:waddstr(string.format('%s in %s by %s\n', decision.hidden and 'hidden' or 'shown', scrub(buffer.name),
            decision.rule == 'built-in' and 'the built-in rule for joins, parts, quits and identity changes'
            or string.format('networks.%s.hide.%d', scrub(net), decision.rule)))
        draw.normal(win)
    end
    win:waddstr '\n'

    if shown == 'summary' and summary then
        sender(ctx, win, msg)
        summary(ctx, win, msg)
    else
        message_level(ctx, win, msg, shown == 'raw')
    end
end

return M
