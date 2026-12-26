-- Raw IRC traffic of the current network.
--
-- Click a sender to inspect the message in the detail pane
-- (ui/details/message.lua), as in a buffer. Server notices and
-- PING/PONG/AWAY are hidden, as a buffer hides what its hide rules do:
-- M-h shows them, and the mode reads `show` meanwhile.
--
-- View state: scroll, hscroll, filter, show_snow, reveal (a message to
-- scroll to on the next frame; ui/details/message.lua's →console), keep
-- (a message clicked, scrolled to on the next frame only if the pane it
-- opened leaves it no row).

local addircstr     <const> = require 'hub.ui.irc_formatting'
local byte_cut      <const> = require 'hub.lib.byte_cut'
local command_color <const> = require 'hub.ui.command_color'
local control       <const> = require 'hub.ui.control'
local draw          <const> = require 'hub.ui.draw'
local matching      <const> = require 'hub.lib.matching'
local scrub         <const> = require 'hub.lib.scrub'
local snote         <const> = require 'hub.net.snote'

-- The source column, a button that inspects the message; blank, but
-- still a button, for a message without a source
local function source_button(ctx, win, msg, inspect, plain)
    local source = msg.source
    if source == '>>>' then
        local color
        source, color = draw.outbound(msg)
        color(win)
    elseif source then
        local kind
        source, kind = draw.source_name(source)
        if kind == '!' then
            draw.cyan(win)
        else
            draw.yellow(win)
        end
    end
    ctx.add_button(win, ' ' .. draw.cell(scrub(source or ''), 16, true), inspect, plain)
    draw.normal(win)
    win:waddstr ' '
end

local function render_msg(ctx, win, net, msg)
    local function inspect()
        control.open_detail('message', net, msg)
        ctx.vs.keep = msg
    end
    -- the inspected message shows its sender as a button would
    local detail = control.detail()
    local plain = not (detail and detail.data == msg)

    source_button(ctx, win, msg, inspect, plain)

    local snote_text = snote.text(net, msg)
    if snote_text ~= nil then
        draw.magenta(win)
        draw.bold(win)
        win:waddstr 'SNOW '
        draw.bold_(win)
        draw.cyan(win)
        win:waddstr ':'
        draw.normal(win)
        addircstr(win, byte_cut(snote_text, 400))
        return
    end

    local color = command_color(net, msg.command)
    if color then color(win) end
    draw.bold(win)
    win:waddstr(scrub(string.format('%4.4s', msg.command)))
    draw.normal(win)

    local n = #msg
    for i, arg in ipairs(msg) do
        if i == n and (arg == '' or arg:sub(1, 1) == ':' or arg:find ' ') then
            draw.cyan(win)
            win:waddstr ' :'
            draw.normal(win)
            addircstr(win, byte_cut(arg, 400))
        else
            addircstr(win, ' ' .. arg)
        end
    end
end

local squelch_commands <const> = {
    PONG = true,
    PING = true,
    AWAY = true,
}

-- What the console hides unless M-h shows it: notices to *, and server notices however their
-- server sends them (OFTC hybrid's go to our nick)
local function snow(net, msg)
    return msg.command == 'NOTICE' and msg[1] == '*'
        or snote.text(net, msg) ~= nil
        or squelch_commands[msg.command] ~= nil
end

local function haystack(msg)
    local parts = {tostring(msg.command), table.concat(msg, ' ')}
    if msg.source then
        table.insert(parts, 1, msg.source)
    end
    return table.concat(parts, ' ')
end

local function console_of(ctx)
    local rec = ctx.net and HUB.state.nets[ctx.net]
    return rec and rec.console
end

local keys = {
    {key = 'M-h', help = 'show server notices, PING, PONG and AWAY', run = function(ctx)
        ctx.vs.show_snow = not ctx.vs.show_snow or nil
    end},
}

return {
    id = 'console',
    title = 'console',
    scope = 'net',
    filter = true,

    modes = function(ctx)
        local vs = ctx.vs
        local modes = {}
        if vs.show_snow then table.insert(modes, 'show') end
        return modes
    end,

    render = function(ctx, win)
        local data = console_of(ctx)
        if not data then
            win:waddstr 'No network selected\n'
            return
        end

        -- a message to bring into view clears what could hide it
        local reveal = ctx.vs.reveal
        if reveal then
            control.set_filter(ctx.id, nil)
            if snow(ctx.net, reveal) then ctx.vs.show_snow = true end
        end

        local pattern = control.filter(ctx.id)
        local show
        if pattern then
            show = function(msg) return matching.safematch(haystack(msg), pattern) end
        elseif not ctx.vs.show_snow then
            show = function(msg) return not snow(ctx.net, msg) end
        end
        if reveal then
            ctx.vs.reveal = nil
            draw.scroll_to(ctx.vs, ctx.rows, data, show, function(msg) return msg == reveal end)
        end
        local keep = ctx.vs.keep
        ctx.vs.keep = nil
        if keep then draw.keep_in_sight(ctx.vs, ctx.rows, data, show, keep) end

        draw.draw_rotation(win, ctx.vs, 0, ctx.rows, data, show, function(w, msg)
            render_msg(ctx, w, ctx.net, msg)
        end)
    end,

    keys = keys,
}
