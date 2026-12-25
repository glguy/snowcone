-- Labeled fields for document views (/client, /session): a green heading
-- per section, a blue right-aligned label per row, and blue keys for the
-- further values of a row. Lists show their first row and fold the rest
-- behind a button.

local addircstr <const> = require 'hub.ui.irc_formatting'
local clicks    <const> = require 'hub.ui.clicks'
local clock     <const> = require 'hub.runtime.clock'
local draw      <const> = require 'hub.ui.draw'
local irc_model <const> = require 'hub.net.irc'
local plural    <const> = require 'hub.lib.plural'

local M = {}

-- Width of a row's label; values start two columns after it
M.width = 10
local indent <const> = string.rep(' ', M.width + 2)

-- A word, or a {key, value} pair shown as key=value
local function word_width(word)
    if type(word) == 'table' then
        return draw.width(word[1]) + 1 + draw.width(word[2])
    end
    return draw.width(word)
end

--- Start a section, after a blank line unless it is the first. With
--- `action`, its first `cells` cells click to it (a nick before its
--- user@host). Returns its row, for a document view to keep
--- (ctx.keep_heading).
---@param win ncurses.Window
---@param text string
---@param action fun()|nil
---@param cells integer|nil
---@return integer row
function M.heading(win, text, action, cells)
    local y, x = ncurses.getyx(win)
    if y > 0 or x > 0 then
        win:waddstr '\n'
    end
    draw.green(win)
    draw.bold(win)
    local row, at = ncurses.getyx(win)
    win:waddstr(text, '\n')
    if action then clicks.add(row, at, at + (cells or draw.width(text)), action) end
    draw.normal(win)
    return row
end

--- Start a row: its label right-aligned in a column `width` wide
--- (M.width by default), then ": ", leaving the color normal for its
--- value.
---@param win ncurses.Window
---@param text string
---@param width integer|nil
function M.label(win, text, width)
    draw.blue(win)
    win:waddstr(string.format('%' .. (width or M.width) .. 's: ', text))
    draw.normal(win)
end

--- Name a further value of the row; the first value needs no key.
function M.key(win, text)
    local _, x = ncurses.getyx(win)
    draw.blue(win)
    win:waddstr(x > M.width + 2 and '  ' or '', text, ' ')
    draw.normal(win)
end

-- When a message came, epoch seconds: its server-time tag, else its
-- arrival; nil for history without a tag
local function epoch(msg)
    if msg.tags and msg.tags.time then return irc_model.message_time(msg) end
    if msg.timestamp then return os.time() - math.floor(clock.now() - msg.timestamp) end
end

--- When a message came, with how long ago it was, or the message's own
--- time of day.
---@param win ncurses.Window
---@param msg hub.Message
function M.when(win, msg)
    local t = epoch(msg)
    if not t then
        win:waddstr(msg.time or '?')
        return
    end
    local age = os.time() - t
    win:waddstr(draw.date(age < 86400 and '%H:%M:%S' or '%Y-%m-%d %H:%M:%S', t))
    M.key(win, 'ago')
    win:waddstr(draw.duration(age))
end

--- When a chat buffer's line came, as M.when: its history has no arrival.
---@param win ncurses.Window
---@param line hub.ChatLine
function M.when_line(win, line)
    ---@diagnostic disable-next-line: missing-fields M.when reads only these
    M.when(win, {tags = line.msg.tags, timestamp = line.timestamp, time = line.time})
end

--- The rows of a buffer's pane that say when who it is with last spoke,
--- and how much of it is unseen, since when.
---@param win ncurses.Window
---@param last hub.ChatLine|nil
---@param buffer hub.ChatBuffer|nil
function M.activity(win, last, buffer)
    if last then
        M.label(win, 'last')
        M.when_line(win, last)
        win:waddstr '\n'
    end
    if buffer and buffer.activity > 0 then
        M.label(win, 'unseen')
        if buffer.mention then draw.magenta(win) else draw.yellow(win) end
        win:waddstr(plural(buffer.activity, 'message'))
        draw.normal(win)
        if buffer.first_unseen then
            M.key(win, 'from')
            M.when_line(win, buffer.first_unseen)
        end
        if buffer.mention then
            draw.magenta(win)
            win:waddstr '  mention'
            draw.normal(win)
        end
        win:waddstr '\n'
    end
end

--- Write a sentence's words from the cursor, and end the row, wrapping
--- under column `column`; a word ends before the last column, which would
--- move the cursor to the next row. The text is scrubbed already.
---@param win ncurses.Window
---@param text string
---@param column integer
---@param cols integer
function M.wrap(win, text, column, cols)
    local first = true
    for word in text:gmatch '[^ ]+' do
        local _, x = ncurses.getyx(win)
        local len = draw.width(word)
        if not first and x + 1 + len >= cols then
            win:waddstr('\n', string.rep(' ', column))
        elseif not first then
            win:waddstr ' '
        end
        win:waddstr(word)
        first = false
    end
    win:waddstr '\n'
end

--- Write text with its formatting (a topic, a realname, a reason) at the
--- cursor, wrapping at spaces under the value column, or under column
--- `column` for labels of another width.
---@param ctx hub.ViewContext
---@param win ncurses.Window
---@param text string
---@param column integer|nil
function M.text(ctx, win, text, column)
    addircstr(win, text, nil, {cols = ctx.cols, indent = column or M.width + 2})
end

--- Before something `cells` wide that follows a value on its row (a
--- chip), a space, or the next row under the value column when the space
--- and it would not fit before the row's last column. Writing the last
--- column moves the cursor to the next row's first, so a space written
--- there would leave what follows outside the value column.
---@param ctx hub.ViewContext
---@param win ncurses.Window
---@param cells integer
function M.fit(ctx, win, cells)
    local _, x = ncurses.getyx(win)
    if x > M.width + 2 and x + 1 + cells >= ctx.cols then
        win:waddstr('\n', indent)
    else
        win:waddstr ' '
    end
end

--- Write words, wrapping under the value column. Unless expanded, only
--- the first row shows, ending in a button that expands the rest; the
--- view state remembers which lists are open in vs.expanded[id].
---@param ctx hub.ViewContext
---@param win ncurses.Window
---@param id string names the list in the view state
---@param list any[] words, or {key, value} pairs drawn with a muted '='
--- between; already scrubbed
---@param color_of fun(win: ncurses.Window, text: string, i: integer)|nil sets
--- the color, or other attributes, of the i-th word, or of both halves of a
--- pair from its key
---@param action_of? fun(i: integer): (fun()|nil) what clicking the i-th
--- word does, if anything
function M.words(ctx, win, id, list, color_of, action_of)
    if #list == 0 then
        win:waddstr '-\n'
        return
    end

    local vs = ctx.vs
    local expanded = vs.expanded and vs.expanded[id]
    local function toggle()
        vs.expanded = vs.expanded or {}
        vs.expanded[id] = not expanded or nil
    end

    local _, x = ncurses.getyx(win)
    local total = x
    for _, word in ipairs(list) do total = total + word_width(word) + 1 end
    local folds = total >= ctx.cols
    -- room for the widest button
    local reserve = folds and not expanded and clicks.chip_width(string.format('+%d more', #list)) or 0

    -- a word and its space must end before the last column: writing the
    -- last column moves the cursor to the start of the next row
    for i, word in ipairs(list) do
        _, x = ncurses.getyx(win)
        if x + word_width(word) + 1 + reserve >= ctx.cols then
            if not expanded then
                ctx.add_chip(win, string.format('+%d more', #list - i + 1), toggle)
                break
            end
            win:waddstr('\n', indent)
        end
        local text = type(word) == 'table' and word[1] or word
        local y, x1 = ncurses.getyx(win)
        draw.normal(win)
        if color_of then color_of(win, text, i) end
        win:waddstr(text)
        if type(word) == 'table' then
            draw.muted(win)
            win:waddstr '='
            draw.normal(win)
            if color_of then color_of(win, text, i) end
            win:waddstr(word[2])
        end
        local action = action_of and action_of(i)
        local y2, x2 = ncurses.getyx(win)
        -- a word too wide for its row wraps inside itself: no click then
        if action and y2 == y then ctx.add_click(y, x1, x2, action) end
        draw.normal(win)
        win:waddstr ' '
    end
    if folds and expanded then
        _, x = ncurses.getyx(win)
        if x + clicks.chip_width 'less' + 1 > ctx.cols then
            win:waddstr('\n', indent)
        end
        ctx.add_chip(win, 'less', toggle)
    end
    win:waddstr '\n'
end

return M
