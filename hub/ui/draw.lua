-- Drawing helpers: attribute and color setters and the rotating log
-- display.

local OrderedMap <const> = require 'hub.lib.OrderedMap'
local clock      <const> = require 'hub.runtime.clock'
local scrub      <const> = require 'hub.lib.scrub'
local theme      <const> = require 'hub.ui.theme'

local M = {}

do
    local attrset  <const> = ncurses.attrset
    local attron   <const> = ncurses.attron
    local attroff  <const> = ncurses.attroff
    local colorset <const> = ncurses.colorset

    local WA_NORMAL    <const> = ncurses.WA_NORMAL
    local WA_BOLD      <const> = ncurses.WA_BOLD
    local WA_DIM       <const> = ncurses.WA_DIM
    local WA_ITALIC    <const> = ncurses.WA_ITALIC
    local WA_REVERSE   <const> = ncurses.WA_REVERSE
    local WA_UNDERLINE <const> = ncurses.WA_UNDERLINE

    -- A window's base colors, {fore, back}: what normal resets to and the
    -- background the color setters keep, so text drawn on a band of color
    -- (the status bar's) stays on it
    local bases <const> = setmetatable({}, {__mode = 'k'})

    --- Set the base colors of a window; nil fore is the terminal's
    --- foreground, and nil back the terminal's colors for both.
    ---@param w ncurses.Window
    ---@param fore integer|nil
    ---@param back integer|nil
    function M.set_base(w, fore, back)
        bases[w] = back and {fore or -1, back} or nil
    end

    --- A window's base colors, or nil for the terminal's.
    ---@return integer|nil fore
    ---@return integer|nil back
    function M.base(w)
        local b = w and bases[w]
        if b then return b[1], b[2] end
    end

    function M.normal(w)
        attrset(WA_NORMAL, 0, w)
        local b = w and bases[w]
        if b then colorset(b[1], b[2], w) end
    end
    function M.bold(w)          attron(WA_BOLD, w)         end
    function M.bold_(w)         attroff(WA_BOLD, w)        end
    function M.dim(w)           attron(WA_DIM, w)          end
    function M.dim_(w)          attroff(WA_DIM, w)         end
    function M.italic(w)        attron(WA_ITALIC, w)       end
    function M.italic_(w)       attroff(WA_ITALIC, w)      end
    function M.reversevideo(w)  attron(WA_REVERSE, w)      end
    function M.reversevideo_(w) attroff(WA_REVERSE, w)     end
    function M.underline(w)     attron(WA_UNDERLINE, w)    end
    function M.underline_(w)    attroff(WA_UNDERLINE, w)   end

    for _, name in ipairs {'red', 'green', 'blue', 'cyan', 'black', 'magenta', 'yellow', 'white'} do
        local color <const> = ncurses['COLOR_' .. name:upper()]
        M[name] = function(w)
            local b = w and bases[w]
            colorset(color, b and b[2], w)
        end
    end

    --- Text that is there but not to be read first (an empty cell, a
    --- separator): a soft gray on the modern theme, black on the classic.
    function M.muted(w)
        local b = w and bases[w]
        colorset(theme.text 'muted' or ncurses.COLOR_BLACK, b and b[2], w)
    end
end

local divider_string <const> =
--  00:00:00
           "········································································\z
    1···············································································\z
    2···············································································\z
    3···············································································\z
    4···············································································\z
    5···············································································\z
    6·····································································"

local scrolled_divider_string <const> =
--  00:00:00
           "··↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·\z
    1·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·\z
    2·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·\z
    3·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·\z
    4·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·\z
    5·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·\z
    6·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·↓·"

--- A message source as its column shows it: a user's nick without user
--- and host, a server's name up to its first dot; and what ended it, '!'
--- for a user, '.' for a server, '' when nothing did.
---@param source string
---@return string name
---@return string separator
function M.source_name(source)
    return source:match '^([^.!]*)([.!]?)'
end

--- The source column of one of our own messages, and its color setter:
--- '>>>', or marked while the rate limit holds its line back, or once the
--- line was dropped unsent (msg.delivery, net/send.lua); with the receipt
--- of its line in a buffer (hub.ChatLine), yellow while the server hasn't
--- confirmed it, and marked when it refused it or never said.
---@param msg hub.Message
---@param receipt string|nil
function M.outbound(msg, receipt)
    local state = msg.delivery and msg.delivery.state
    if state == 'queued' then
        return 'queued >>>', M.yellow
    elseif state == 'dropped' then
        return 'unsent >>>', M.red
    end
    if receipt == 'awaiting' then
        return '>>>', M.yellow
    elseif receipt == 'rejected' then
        return 'refused >>>', M.red
    elseif receipt == 'unknown' then
        return 'unconfirmed >>>', M.yellow
    end
    return '>>>', M.red
end

-- Times a server sends are only text: anything past a few centuries
-- isn't a time
local max_seconds <const> = 1e10

--- A length of time in a few characters: 45s, 12m, 3h 20m, 2d 4h; ?
--- for what isn't a sane length.
function M.duration(seconds)
    seconds = tonumber(seconds)
    if not seconds or seconds ~= seconds or math.abs(seconds) > max_seconds then return '?' end
    seconds = math.floor(seconds)
    if seconds < 120 then return seconds .. 's' end
    if seconds < 7200 then return seconds // 60 .. 'm' end
    if seconds < 172800 then return string.format('%dh %dm', seconds // 3600, seconds % 3600 // 60) end
    return string.format('%dd %dh', seconds // 86400, seconds % 86400 // 3600)
end

--- A time (epoch seconds, as a number or text) formatted by os.date, or ?
--- for what isn't a sane time.
---@param fmt string
---@param t any
---@return string
function M.date(fmt, t)
    t = math.tointeger(tonumber(t))
    if not t or math.abs(t) > max_seconds then return '?' end
    local ok, text = pcall(os.date, fmt, t)
    return ok and text --[[@as string]] or '?'
end

-- The characters of text, one string each: a byte and the continuation
-- bytes after it, so pieces of a text split at ASCII count as the whole
-- does, valid UTF-8 or not
local function characters(text)
    local list = {}
    for c in text:gmatch '[%z\1-\x7f\xc0-\xff]?[\x80-\xbf]*' do
        if c ~= '' then table.insert(list, c) end
    end
    return list
end

--- Where text drawn from column `x` wraps at spaces to continue at column
--- `indent` of the next row, so each row ends before column `cols`: a
--- list of breaks {from, to, newline} by character, in order. Characters
--- from..to (spaces, maybe none) aren't drawn, and with newline the
--- character after them starts the next row. A word too long for a row is
--- broken where it must be.
---@param text string
---@param x integer
---@param cols integer
---@param indent integer
---@return {from: integer, to: integer, newline: boolean}[]
function M.wrap_breaks(text, x, cols, indent)
    -- writing the last column moves the cursor to the next row, so a row
    -- ends a column before it
    local room = cols - 1
    local breaks, pos = {}, 0
    local chars = characters(text)
    local widths = {}
    for k, c in ipairs(chars) do widths[k] = c < '\x80' and 1 or M.width(c) end
    local i = 1
    while i <= #chars do
        local gap, len, cells = 0, 0, 0 -- a word's characters and cells
        while chars[i + gap] == ' ' do gap = gap + 1 end
        while chars[i + gap + len] and chars[i + gap + len] ~= ' ' do
            cells = cells + widths[i + gap + len]
            len = len + 1
        end
        if len > 0 and x > indent and x + gap + cells > room then
            table.insert(breaks, {from = pos + 1, to = pos + gap, newline = true})
            x = indent
        else
            -- spaces past the end of the row aren't drawn
            local drawn = math.min(gap, math.max(0, room - x))
            if drawn < gap then
                table.insert(breaks, {from = pos + drawn + 1, to = pos + gap, newline = false})
            end
            x = x + drawn
        end
        pos = pos + gap
        i = i + gap + len
        -- a word longer than a whole row
        while cells > 0 and x + cells > room and room > indent do
            local fits = 0
            while x + widths[pos + fits + 1] <= room do
                fits = fits + 1
                x, cells = x + widths[pos + fits], cells - widths[pos + fits]
            end
            if fits == 0 and x <= indent then break end -- too wide for any row
            pos, len, x = pos + fits, len - fits, indent
            local last = breaks[#breaks]
            if fits == 0 and last and last.to == pos then
                last.newline = true -- after spaces that filled the row
            else
                table.insert(breaks, {from = pos + 1, to = pos, newline = true})
            end
        end
        pos, x = pos + len, x + cells
    end
    return breaks
end

--- A function that draws text at the cursor in pieces, as one text
--- broken at `breaks` (wrap_breaks) would be, continuing rows at column
--- `indent`.
---@param win ncurses.Window
---@param breaks {from: integer, to: integer, newline: boolean}[]
---@param indent integer
---@return fun(text: string)
function M.wrapper(win, breaks, indent)
    local seen, next_break = 0, 1
    return function(text)
        local run = {}
        for _, c in ipairs(characters(text)) do
            seen = seen + 1
            local b = breaks[next_break]
            if b and seen == b.to + 1 and b.newline then
                win:waddstr(table.concat(run))
                run = {}
                win:waddstr '\n'
                win:wmove(ncurses.getyx(win), indent)
            end
            while b and seen > b.to do
                next_break = next_break + 1
                b = breaks[next_break]
            end
            if not (b and seen >= b.from and seen <= b.to) then
                table.insert(run, c)
            end
        end
        win:waddstr(table.concat(run))
    end
end

--- Draw text at the cursor, wrapping at spaces to continue at column
--- `indent` of the next row, so each row ends before column `cols`, as
--- wrap_breaks has it. Text is already scrubbed.
---@param win ncurses.Window
---@param text string
---@param cols integer
---@param indent integer
function M.wrap_text(win, text, cols, indent)
    local _, x = ncurses.getyx(win)
    M.wrapper(win, M.wrap_breaks(text, x, cols, indent), indent)(text)
end

--- Draw an HH:MM:SS time whose digits brighten for the first seconds.
---@param win ncurses.Window
---@param timestamp number clock.now() when the entry arrived
---@param time string HH:MM:SS
function M.fade_time(win, timestamp, time)
    local age = math.max(0, math.floor(clock.now() - timestamp))
    if age < 8 then
        M.white(win)
        win:waddstr(string.sub(time, 1, 8 - age))
        M.cyan(win)
        win:waddstr(string.sub(time, 9 - age, 8))
    else
        M.cyan(win)
        win:waddstr(time)
    end
end

local day_seconds <const> = 86400

--- What the time column shows for an entry of an earlier day, in the
--- eight cells of an HH:MM:SS: `Th 14:03` in the last week, `Dec 03` in
--- the last year, else `Dec 2025`. Days are UTC's, as the times are. Nil
--- for today's, and for one ahead of our clock.
---@param epoch integer when the entry happened, epoch seconds
---@param now integer epoch seconds
---@return string|nil
function M.day_time(epoch, now)
    local days = now // day_seconds - epoch // day_seconds
    if days <= 0 then return nil end
    local text
    if days < 7 then
        text = M.date('!%a', epoch):sub(1, 2) .. M.date('! %H:%M', epoch)
    else
        text = M.date(days < 365 and '!%b %d' or '!%b %Y', epoch)
    end
    return M.cell(text, 8)
end

-- An entry's time: an earlier day's (day_time) muted, or dim on the
-- classic theme, whose muted is too dark to read; else as fade_time
-- does. An entry kept from before it had an epoch shows ?.
local function entry_time(win, entry, now)
    local earlier = entry.epoch and M.day_time(entry.epoch, now)
    if not earlier then
        M.fade_time(win, entry.timestamp or 0, M.cell(M.date('!%H:%M:%S', entry.epoch), 8))
        return
    end
    if theme.modern() then
        M.muted(win)
    else
        M.cyan(win)
        M.dim(win)
    end
    win:waddstr(earlier)
end

-- The entries to place, newest first, from entry number newest back:
-- `skip` matching ones passed over, then as many as rows leave room for
-- beside the divider. Also the number of matching entries up to newest.
local function collect(source, newest, skip, rows, predicate)
    local placed = {}
    local matching = 0
    for entry in OrderedMap.each(source, source.n - newest) do
        if not predicate or predicate(entry) then
            matching = matching + 1
            if skip > 0 then
                skip = skip - 1
            elseif #placed + 1 < rows then -- saves a row for divider
                placed[#placed + 1] = entry
            elseif not predicate then
                -- the rest are counted without testing each
                matching = newest - OrderedMap.first(source) + 1
                break
            end
        end
    end
    return placed, matching
end

--- What a frame drew of a rolling log at its newest entries (roll).
---@class hub.Rotation
---@field rows integer
---@field divider integer the divider's row, from 0
---@field seen integer the number of the newest entry then
---@field placed table[] the entries drawn, newest first

-- Whether this frame's entries, newest first, carry on from the last
-- frame's: after `fresh` new ones, the last frame's entries that still
-- fit. A last frame that drew none has nothing to carry on from.
local function continues(placed, last, fresh, rows)
    if #last == 0 then return false end
    for i = 1, math.min(#last, rows - 1 - fresh) do
        if placed[fresh + i] ~= last[i] then return false end
    end
    return true
end

-- The divider's row, from 0, for a log at its newest entries. The view
-- keeps a record by map (vs.rolling, weak-keyed) of what the last frame
-- drew. The divider moves down a row for each shown entry since, so the
-- screen changes a line at a time, new entries writing over the oldest.
-- Otherwise it realigns: the oldest shown entry on the first row and the
-- newest just above the divider, so new entries finish the screen and
-- then write over it from the top. That is when vs.realign asks (C-l,
-- ui/keymap.lua, and leaving the scrollback), for a log first drawn, when
-- the rows change, when a screen's worth or more arrived, and when the
-- entries shown don't carry on from the last frame's: a filter changed,
-- the map was emptied, or the last frame drew none.
local function roll(vs, source, rows, placed, predicate)
    local records = vs.rolling
    if not records then
        records = setmetatable({}, {__mode = 'k'})
        vs.rolling = records
    end
    local last = records[source]
    local divider
    if last and last.rows == rows and not vs.realign then
        -- the shown entries since, as far as a screen's worth
        local fresh = 0
        for k = math.max(last.seen + 1, OrderedMap.first(source)), source.n do
            if fresh >= rows - 1 then break end
            if not predicate or predicate(OrderedMap.get(source, k)) then
                fresh = fresh + 1
            end
        end
        if fresh < rows - 1 and continues(placed, last.placed, fresh, rows) then
            divider = (last.divider + fresh) % rows
        end
    end
    divider = divider or #placed % rows
    records[source] = {rows = rows, divider = divider, seen = source.n, placed = placed}
    return divider
end

-- Lay out a rolling window of entries around a divider that rotates as new
-- entries arrive. While scrolled back, vs.pin holds the number of the
-- newest entry from when scrolling started, so the viewport stays put as
-- entries arrive; the scroll counts the shown (matching) entries back from
-- it. The pin is the view's, not the map's, so two views of one map don't
-- fight over it. When too few shown entries are left behind the pin to
-- fill the screen (entries dropped off the old end, a narrower filter,
-- more rows), it shows the oldest page, pinned afresh.
-- Returns the window and the number of matching entries up to the pin,
-- for the scroll limit.
--
-- At the newest entries the divider's row comes from roll. Scrolled
-- back, it is on the last row, so leaving the scrollback realigns: the
-- step down to the newest entries moves the screen up a line rather than
-- back to wherever the divider stood before.
local function rotating_window(vs, source, rows, predicate)
    local newest, skip = source.n, 0
    if vs.scroll > 0 then
        -- a map emptied since (OrderedMap.reset) numbers from 1 again
        newest = math.min(vs.pin or source.n, source.n)
        skip = vs.scroll
    end
    local placed, matching = collect(source, newest, skip, rows, predicate)
    if skip > 0 and matching - skip < rows - 1 then
        -- too few left behind the pin to fill the screen
        newest = source.n
        local _, all = collect(source, newest, 0, rows, predicate)
        skip = math.max(0, all - (rows - 1))
        placed, matching = collect(source, newest, skip, rows, predicate)
    end
    vs.scroll = skip
    if skip > 0 then
        vs.pin = newest
    else
        if vs.pin then vs.realign = true end
        vs.pin = nil
    end

    local window = {}
    if rows > 0 then
        local divider
        if skip > 0 then
            divider = rows - 1
        else
            divider = roll(vs, source, rows, placed, predicate)
        end
        for n, entry in ipairs(placed) do
            window[(divider - n) % rows + 1] = entry
        end
        window[divider % rows + 1] = 'divider'
    end
    vs.realign = nil
    return window, matching
end

--- Mark row y of a view of a log, just drawn up to the cursor, with › in
--- the last column the screen shows when it goes on past it. The pad is
--- wider than the screen, so only the cell under the mark is lost, until
--- the next frame. vs.cut then tells that there is more to the right.
--- draw_rotation marks its own; a view does the rows it draws around it.
---@param win ncurses.Window
---@param vs hub.ViewState
---@param y integer
---@param blanks integer|nil spaces the row ends in, which are nothing more
function M.mark_cut(win, vs, y, blanks)
    local edge = (vs.hscroll or 0) + tty_width
    local _, width = ncurses.getmaxyx(win)
    if edge >= width then return end -- nothing past the edge
    local end_y, end_x = ncurses.getyx(win)
    -- a row wider than the pad ends on a later one
    if end_y == y and end_x - (blanks or 0) <= edge then return end
    vs.cut = true
    win:wmove(y, edge - 1)
    M.normal(win)
    -- as the divider: muted, or yellow on the classic theme, whose muted
    -- is too dark to notice
    if theme.modern() then M.muted(win) else M.yellow(win) end
    win:waddstr '›'
    M.normal(win)
end

--- Draw entries of an OrderedMap as a rotating log, a row cut at the
--- screen's edge marked › there. It records the page
--- size and the scroll limit in vs for the paging keys (ui/keymap.lua).
---@param win ncurses.Window
---@param vs hub.ViewState scroll is read, and pin maintained here
---@param start integer first row
---@param rows integer
---@param data hub.OrderedMap entries with epoch, when they happened in
--- epoch seconds, and timestamp
---@param show_entry (fun(entry: table): boolean)|nil selects entries
---@param draw_entry fun(win: ncurses.Window, entry: table) draws after the time
---@param draw_divider fun(win: ncurses.Window)|nil draws over the divider's
--- ruler, from after the time as draw_entry does, in the ruler's color,
--- and ends in a space
function M.draw_rotation(win, vs, start, rows, data, show_entry, draw_entry, draw_divider)
    -- one row is the divider; a page keeps one entry in view
    vs.page = math.max(1, rows - 2)
    vs.cut = vs.cut or false -- a heading may be cut already
    local window, matching = rotating_window(vs, data, rows, show_entry)
    vs.max_scroll = math.max(0, matching - (rows - 1))
    local now = os.time()
    local last -- when the row above was
    for i = 1, rows do
        local entry = window[i]
        local y = start + i - 1
        win:wmove(y, 0)
        if entry == 'divider' then
            -- the time in yellow, to find; the ruler after it muted on
            -- the modern theme
            last = now
            local time = os.date('!%H:%M:%S', now) --[[@as string]]
            M.yellow(win)
            win:waddstr(time)
            if theme.modern() then M.muted(win) end
            win:waddstr(vs.scroll == 0 and divider_string or scrolled_divider_string)
            if draw_divider then
                win:wmove(y, #time)
                draw_divider(win)
                M.mark_cut(win, vs, y, 1)
            end
        elseif entry then
            M.normal(win)
            local at = entry.epoch
            if at and at == last then
                win:waddstr '        '
            else
                last = at
                entry_time(win, entry, now)
            end
            M.normal(win)
            draw_entry(win, entry)
            M.mark_cut(win, vs, y)
        end
    end
end

--- The cells text takes: two for a wide character (CJK, most emoji), none
--- for a combining mark or a joiner. Text is already scrubbed.
---@param text string
---@return integer
function M.width(text)
    return (ncurses.width(text))
end

--- The start of text that fits in n cells, with nothing to show it is cut.
---@param text string
---@param n integer
---@return string
function M.clip(text, n)
    local _, stop = ncurses.width(text, n)
    return text:sub(1, stop)
end

--- Text cut to n cells, ending in … when cut; a cell short of n when a
--- wide character would straddle the cut. No cells, no text.
---@param text string
---@param n integer
---@return string
function M.cut(text, n)
    if n <= 0 then return '' end
    if M.clip(text, n) == text then return text end
    return M.clip(text, n - 1) .. '…'
end

--- Text as a column's cell: cut to n cells, as cut does, and padded with
--- spaces to fill them, on the left when `right`. What %-n.ns and %n.ns
--- would give if they counted cells, not bytes: a byte count splits a
--- character scrub drew (␛) or a nick's, and pads it short.
---@param text string
---@param n integer
---@param right boolean|nil
---@return string
function M.cell(text, n, right)
    text = M.cut(text, n)
    local fill = string.rep(' ', n - M.width(text))
    return right and fill .. text or text .. fill
end

--- Spaces from the cursor to n cells after column x: the rest of a cell
--- whose text began at x and was drawn in pieces, or as a button.
---@param win ncurses.Window
---@param x integer
---@param n integer
function M.pad_from(win, x, n)
    local _, x2 = ncurses.getyx(win)
    win:waddstr(string.rep(' ', math.max(0, n - (x2 - x))))
end

--- A piece of text in one style: plain text, drawn as what is around it,
--- or text with its color, a setter such as M.yellow, and attributes.
---@alias hub.Piece string|{[1]: string, color: (fun(win: ncurses.Window))|nil,
--- bold: boolean|nil, underline: boolean|nil, reverse: boolean|nil}

--- The text of pieces.
---@param pieces hub.Piece[]
---@return string
function M.pieces_text(pieces)
    local texts = {}
    for i, piece in ipairs(pieces) do texts[i] = type(piece) == 'string' and piece or piece[1] end
    return table.concat(texts)
end

--- Draw pieces, scrubbed, each in its style and normal after it.
---@param win ncurses.Window
---@param pieces hub.Piece[]
function M.draw_pieces(win, pieces)
    for _, piece in ipairs(pieces) do
        if type(piece) == 'string' then
            win:waddstr(scrub(piece))
        else
            if piece.color then piece.color(win) end
            if piece.bold then M.bold(win) end
            if piece.underline then M.underline(win) end
            if piece.reverse then M.reversevideo(win) end
            win:waddstr(scrub(piece[1]))
            M.normal(win)
        end
    end
end

--- Draw what follows as a table's headers: bold in the heading color on
--- the modern theme, blue on the classic.
---@param win ncurses.Window
function M.heading(win)
    local color = theme.text 'heading'
    if color then
        ncurses.colorset(color, select(2, M.base(win)), win)
        M.bold(win)
    else
        M.blue(win)
    end
end

--- Scroll a rotating log so an entry is in the middle of its rows when it
--- can be. Nothing when the map no longer holds it.
---@param vs hub.ViewState
---@param rows integer as draw_rotation gets them
---@param data hub.OrderedMap
---@param show_entry (fun(entry: table): boolean)|nil as draw_rotation gets it
---@param target fun(entry: table): boolean finds the entry
---@return boolean found
function M.scroll_to(vs, rows, data, show_entry, target)
    -- the scroll counts the shown entries newer than the newest on screen
    local newer, shown, found = 0, 0, false
    for entry in OrderedMap.each(data) do
        if not found and target(entry) then found = true end
        if not show_entry or show_entry(entry) then
            shown = shown + 1
            if not found then newer = newer + 1 end
        end
    end
    if not found then return false end
    local s = newer - (rows - 2) // 2
    vs.scroll = math.max(0, math.min(s, shown - (rows - 1)))
    -- pinned as of now, so landing on the newest realigns as scrolling
    -- down to them does
    vs.pin = data.n
    return true
end

--- Scroll a rotating log to an entry as scroll_to does, unless these rows
--- show it as the log is scrolled now.
---@param vs hub.ViewState
---@param rows integer as draw_rotation gets them
---@param data hub.OrderedMap
---@param show_entry (fun(entry: table): boolean)|nil as draw_rotation gets it
---@param target table the entry
function M.keep_in_sight(vs, rows, data, show_entry, target)
    local scrolled = vs.scroll > 0
    local newest = scrolled and math.min(vs.pin or data.n, data.n) or data.n
    for _, entry in ipairs((collect(data, newest, scrolled and vs.scroll or 0, rows, show_entry))) do
        if entry == target then return end
    end
    M.scroll_to(vs, rows, data, show_entry, function(entry) return entry == target end)
end

return M
