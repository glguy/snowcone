-- The keys that act where you are, in the detail pane (? or M-?): the
-- keys of the pane it replaced, of the view, the global ones, and those
-- of typing, first while an input mode is on, as keys are tried
-- (ui/init.lua); each map in its order (lib/bindings.lua). It takes no keys
-- itself, so the keys it lists keep working while it is shown. ←BACK
-- returns to the pane it replaced, whose keys come first. C-s filters
-- the keys and what they do. Each map's heading stays on the top row
-- while its keys scroll.
--
-- A detail kind that reads the key maps of ui/keymap.lua, which needs
-- the other kinds, so it sits beside keymap, above them, and ui/init.lua
-- adds it to them.
--
-- Detail data: replaced, the kind the pane showed when it opened.

local control  <const> = require 'hub.ui.control'
local details  <const> = require 'hub.ui.details'
local draw     <const> = require 'hub.ui.draw'
local fields   <const> = require 'hub.ui.fields'
local keymap   <const> = require 'hub.ui.keymap'
local matching <const> = require 'hub.lib.matching'
local scrub    <const> = require 'hub.lib.scrub'

local M = {kind = 'bindings', filter = true}

-- The widest keys before the help starts a row of its own
local max_width <const> = 16

function M.title()
    return 'keys'
end

-- How a listing shows a binding's keys
local function keys_text(binding)
    if binding.label then return binding.label end
    local key = binding.key
    if type(key) == 'table' then return table.concat(key, ', ') end
    return key
end

-- The sections to show, {heading, rows}, each row {keys, help}; a map
-- that is missing, or has no row the filter keeps, is left out
local function sections(ctx)
    local list = {}
    local function add(heading, map)
        if not map then return end
        local pattern = control.filter(ctx.id)
        local rows = {}
        for _, binding in ipairs(map) do
            local text = keys_text(binding)
            if not pattern or matching.safematch(text .. ' ' .. binding.help, pattern) then
                table.insert(rows, {scrub(text), scrub(binding.help)})
            end
        end
        if rows[1] then table.insert(list, {heading, rows}) end
    end

    local typing = HUB.state.ui.input.mode ~= nil
    if typing then
        add('While typing', keymap.input)
        add('While searching history', keymap.search)
    end
    local replaced = ctx.vs.data.replaced
    local kind = replaced and details.kinds[replaced]
    if kind then
        add(string.format('The %s pane, back with ←', scrub(replaced)), kind.keys)
    end
    local view = control.current_view()
    add(string.format('The %s view', scrub(view.title or view.id)), view.keys)
    add('Everywhere', keymap.global)
    if not typing then
        add('While typing', keymap.input)
        add('While searching history', keymap.search)
    end
    return list
end

-- Words from the cursor, wrapping under column `indent`; a word ends
-- before the last column, which would move the cursor to the next row
local function wrap(win, text, indent, cols)
    local first = true
    for word in text:gmatch '%S+' do
        local _, x = ncurses.getyx(win)
        local len = draw.width(word)
        if not first and x + 1 + len >= cols then
            win:waddstr('\n', string.rep(' ', indent))
        elseif not first then
            win:waddstr ' '
        end
        win:waddstr(word)
        first = false
    end
    win:waddstr '\n'
end

function M.render(ctx, win)
    local list = sections(ctx)
    if not list[1] then
        win:waddstr 'No keys match the filter.\n'
        return
    end

    local column = 0
    for _, section in ipairs(list) do
        for _, row in ipairs(section[2]) do
            local w = draw.width(row[1])
            if w <= max_width then column = math.max(column, w) end
        end
    end

    for _, section in ipairs(list) do
        ctx.keep_heading(win, fields.heading(win, section[1]))
        for _, row in ipairs(section[2]) do
            win:waddstr '  '
            draw.bold(win)
            win:waddstr(row[1])
            draw.normal(win)
            -- long keys put the help on the next row
            local w = draw.width(row[1])
            if w > column then
                win:waddstr('\n', string.rep(' ', column + 4))
            else
                win:waddstr(string.rep(' ', column - w + 2))
            end
            wrap(win, row[2], column + 4, ctx.cols)
        end
    end
end

return M
