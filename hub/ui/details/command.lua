-- A command in full in the detail pane, as /help NAME and a click in
-- /help show it: its usage, whether it acts on a network and the feature
-- it needs, its help, and its manual if it has one (hub.CommandManual,
-- app.lua), whose "see also" leads to other commands.
--
-- Detail data: {name}, so a reload shows the command as it is now.

local control <const> = require 'hub.ui.control'
local draw    <const> = require 'hub.ui.draw'
local fields  <const> = require 'hub.ui.fields'
local scrub   <const> = require 'hub.lib.scrub'

local M = {kind = 'command'}

-- The widest term before its text starts a row of its own
local max_term <const> = 26

function M.title(detail)
    return '/' .. scrub(detail.data.name)
end

-- Terms and what each means, the meanings in a column
local function terms(ctx, win, rows)
    local width = 0
    for _, row in ipairs(rows) do
        local w = draw.width(row[1])
        if w <= max_term and w > width then width = w end
    end
    local column = width + 4
    for _, row in ipairs(rows) do
        win:waddstr '  '
        draw.blue(win)
        win:waddstr(scrub(row[1]))
        draw.normal(win)
        local w = draw.width(row[1])
        if w > width then
            win:waddstr('\n', string.rep(' ', column))
        else
            win:waddstr(string.rep(' ', column - 2 - w))
        end
        fields.wrap(win, scrub(row[2]), column, ctx.cols)
    end
end

function M.render(ctx, win)
    local name = ctx.vs.data.name
    local cmd = HUB.current.commands[name]
    if not cmd then
        draw.muted(win)
        win:waddstr('no command ', scrub(name), '\n')
        draw.normal(win)
        return
    end

    draw.bold(win)
    win:waddstr('/', scrub(cmd.name))
    draw.normal(win)
    if cmd.usage then
        draw.blue(win)
        win:waddstr(' ', scrub(cmd.usage))
        draw.normal(win)
    end
    win:waddstr '\n'

    local notes = {}
    if cmd.scope == 'net' then
        table.insert(notes, 'on the current network, or another: /' .. scrub(cmd.name) .. '@network')
    end
    if cmd.feature then table.insert(notes, 'needs the ' .. cmd.feature .. ' feature') end
    if notes[1] then
        draw.muted(win)
        fields.wrap(win, table.concat(notes, '; '), 0, ctx.cols)
        draw.normal(win)
    end

    win:waddstr '\n'
    local help = cmd.help or ''
    fields.wrap(win, scrub(help:find '[.!?]$' and help or help .. '.'), 0, ctx.cols)

    ---@type hub.CommandManual
    local manual = cmd.manual or {}
    for _, paragraph in ipairs(manual.text or {}) do
        win:waddstr '\n'
        fields.wrap(win, scrub(paragraph), 0, ctx.cols)
    end
    -- before the options, as the pane may show only the top
    if manual.examples then
        fields.heading(win, 'Examples')
        terms(ctx, win, manual.examples)
    end
    for _, section in ipairs(manual.sections or {}) do
        fields.heading(win, scrub(section.title))
        terms(ctx, win, section)
    end
    if manual.see then
        fields.heading(win, 'See also')
        win:waddstr '  '
        for i, other in ipairs(manual.see) do
            local text = '/' .. scrub(other)
            local _, x = ncurses.getyx(win)
            -- a name ends before the last column
            if i > 1 and x + 2 + #text >= ctx.cols then
                win:waddstr '\n  '
            elseif i > 1 then
                win:waddstr '  '
            end
            draw.bold(win)
            ctx.add_button(win, text, function() control.follow_detail('command', nil, {name = other}) end, true)
            draw.normal(win)
        end
        win:waddstr '\n'
    end
end

return M
