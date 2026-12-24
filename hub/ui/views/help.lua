-- Command list, by group: the views as a row of names to click, then
-- the client's commands, the connection's, queries, and each feature's
-- and plugin's, in the order their modules list them, each with its usage
-- and help, and net for one that acts on a network. Each group's heading
-- stays on the top row while its commands scroll.
--
-- Clicking a command shows it in full in the detail pane, as /help NAME
-- does (ui/details/command.lua).
--
-- C-s searches names, usage, help and manuals as you type; a command
-- found only by its manual shows the line that matched under it. M-g
-- shows the commands of every feature, not just the current network's.
--
-- View state: scroll, filter, all (every feature's commands).

local cmdline   <const> = require 'hub.ui.cmdline'
local control   <const> = require 'hub.ui.control'
local completion <const> = require 'hub.lib.complete'
local draw      <const> = require 'hub.ui.draw'
local fail      <const> = require 'hub.lib.fail'
local fields    <const> = require 'hub.ui.fields'
local matching  <const> = require 'hub.lib.matching'
local scrub     <const> = require 'hub.lib.scrub'

-- Groups in the order shown, with their headings; any other group (a
-- plugin's, or a feature without one here) follows, by name
local group_order <const> = {
    {'client', 'Client'},
    {'connection', 'Connection'},
    {'queries', 'Queries'},
    {'chat', 'Chat'},
    {'snotice', 'Server notices'},
    {'oper', 'Operator'},
    {'admin', 'Server admin'},
    {'topology', 'Topology'},
    {'keys', 'Services keys'},
}

-- The widest name and usage before the help starts a row of its own
local max_width <const> = 36

local function title_of(group)
    for _, g in ipairs(group_order) do
        if g[1] == group then return g[2] end
    end
    return (group:gsub('^%l', string.upper))
end

-- What the search matches first, all of it shown in the list: the name,
-- usage and help, and the group
local function haystack(cmd)
    return table.concat({cmd.name, cmd.usage or '', cmd.help or '', title_of(cmd.group or '')}, ' ')
end

-- The first line of a command's manual that the pattern matches, or nil.
-- Its related commands don't count: they have manuals of their own.
---@param manual hub.CommandManual|nil
---@param pattern string
---@return string|nil
local function manual_match(manual, pattern)
    if not manual then return nil end
    for _, paragraph in ipairs(manual.text or {}) do
        if matching.safematch(paragraph, pattern) then return paragraph end
    end
    local function in_rows(rows)
        for _, row in ipairs(rows) do
            local line = row[1] .. ' ' .. row[2]
            if matching.safematch(line, pattern) then return line end
        end
    end
    local found = in_rows(manual.examples or {})
    for _, section in ipairs(manual.sections or {}) do
        found = found or matching.safematch(section.title, pattern) and section.title or in_rows(section)
    end
    return found or nil
end

-- The commands to show, by group, each group in order; and the lines of
-- their manuals that matched, by command, for those found by nothing else
local function gather(ctx, pattern)
    local by_group, matched = {}, {}
    for _, cmd in pairs(HUB.current.commands) do
        local shown = ctx.vs.all or cmdline.available(cmd)
        if shown and pattern and not matching.safematch(haystack(cmd), pattern) then
            matched[cmd] = manual_match(cmd.manual, pattern)
            shown = matched[cmd] ~= nil
        end
        if shown then
            local group = cmd.group or 'other'
            local list = by_group[group]
            if not list then
                list = {}
                by_group[group] = list
            end
            table.insert(list, cmd)
        end
    end
    for _, list in pairs(by_group) do
        table.sort(list, function(a, b) return a.order < b.order end)
    end
    return by_group, matched
end

-- The views as a row of names that show them, by name, wrapping under an
-- indent
local function views_row(ctx, win, views)
    table.sort(views, function(a, b) return a.name < b.name end)
    ctx.keep_heading(win, fields.heading(win, 'Views'))
    win:waddstr '  '
    for i, cmd in ipairs(views) do
        local text = '/' .. cmd.name
        local _, x = ncurses.getyx(win)
        -- a name ends before the last column
        if i > 1 and x + 1 + #text >= ctx.cols then
            win:waddstr '\n  '
        elseif i > 1 then
            win:waddstr ' '
        end
        draw.bold(win)
        ctx.add_button(win, text, function() cmdline.execute(cmd.name) end, true)
        draw.normal(win)
    end
    win:waddstr '\n'
end

-- A command's row, and under it the line of its manual that matched, if
-- that is what found it
local function command_row(ctx, win, cmd, width, matched)
    local left = '/' .. cmd.name .. (cmd.usage and ' ' .. cmd.usage or '')
    win:waddstr '  '
    draw.bold(win)
    ctx.add_button(win, '/' .. cmd.name, function() control.open_detail('command', nil, {name = cmd.name}) end, true)
    draw.normal(win)
    if cmd.usage then
        draw.blue(win)
        win:waddstr(' ', scrub(cmd.usage))
        draw.normal(win)
    end
    -- a long usage puts the help on the next row
    local len = draw.width(left)
    if len > width then
        win:waddstr('\n', string.rep(' ', width + 2))
    else
        win:waddstr(string.rep(' ', width - len))
    end
    if cmd.scope == 'net' then
        draw.cyan(win)
        win:waddstr ' net '
        draw.normal(win)
    else
        win:waddstr '     '
    end
    fields.wrap(win, scrub(cmd.help or ''), width + 7, ctx.cols)
    if matched then
        draw.muted(win)
        win:waddstr(string.rep(' ', width + 7))
        fields.wrap(win, '… ' .. scrub(matched), width + 9, ctx.cols)
        draw.normal(win)
    end
end

local commands = {
    {
        name = 'help',
        spec = '$g?',
        usage = '[command]',
        help = 'List every command, or show one in full',
        group = 'views',
        fn = function(_, name)
            if not name then return control.set_view 'help' end
            name = name:match '^/(.+)$' or name
            if not HUB.current.commands[name] then fail.raise('no such command: ' .. name) end
            control.open_detail('command', nil, {name = name})
        end,
        complete = completion.one_of(function()
            local names = {}
            for name, cmd in pairs(HUB.current.commands) do
                if cmdline.available(cmd) then table.insert(names, name) end
            end
            return names
        end),
        exists = function(_, _, word)
            return HUB.current.commands[word:match '^/(.+)$' or word] ~= nil
        end,
    },
}

return {
    id = 'help',
    command = false, -- its own, which takes a command to show
    commands = commands,
    title = 'help',
    scope = 'global',
    document = true,
    filter = true,

    keys = {
        {key = 'M-g', help = 'the commands of every feature, or just this network\'s', run = function(ctx)
            ctx.vs.all = not ctx.vs.all
        end},
    },

    modes = function(ctx)
        return {ctx.vs.all and 'all' or nil}
    end,

    render = function(ctx, win)
        draw.muted(win)
        win:waddstr '  C-s: search; M-g: all features; /name@net: on another network; click one for more\n'
        draw.normal(win)

        local pattern = control.filter(ctx.id)
        local by_group, matched = gather(ctx, pattern)

        local any_views = by_group.views ~= nil
        if any_views then
            views_row(ctx, win, by_group.views)
            by_group.views = nil
        end

        -- one column for every group's names and usages
        local width = 0
        for _, list in pairs(by_group) do
            for _, cmd in ipairs(list) do
                local left = '/' .. cmd.name .. (cmd.usage and ' ' .. cmd.usage or '')
                local len = draw.width(left)
                if len <= max_width and len > width then width = len end
            end
        end

        -- the known groups in their order, then the rest by name
        local order, known = {}, {}
        for _, g in ipairs(group_order) do
            known[g[1]] = true
            if by_group[g[1]] then table.insert(order, g[1]) end
        end
        local others = {}
        for group in pairs(by_group) do
            if not known[group] then table.insert(others, group) end
        end
        table.sort(others)
        for _, group in ipairs(others) do table.insert(order, group) end

        for _, group in ipairs(order) do
            ctx.keep_heading(win, fields.heading(win, title_of(group)))
            for _, cmd in ipairs(by_group[group]) do
                command_row(ctx, win, cmd, width, matched[cmd])
            end
        end

        if #order == 0 and not any_views then
            draw.muted(win)
            win:waddstr '\nNo command matches\n'
            draw.normal(win)
        end
    end,
}
