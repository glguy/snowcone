-- Line editor with history, undo and a kill ring.
--
-- The editor is a plain record in HUB.state.ui.input, so the line being
-- typed and the history survive a reload.
--
-- The text can hold line breaks: lines waiting to be sent, one per
-- Enter, first line first (M.next_line). The cursor's line is the one
-- drawn as it will be seen; before_cursor and at_cursor are its two
-- sides.
--
-- A formatting code and its parameters are one unit to edit: deleting any
-- of it deletes it all, and it is neither a word nor the end of one. The
-- cursor still moves through it a character at a time, to type another
-- number.
--
-- History: the editor keeps several histories by name and uses one at a
-- time (M.use_history), so lines entered for one purpose are never
-- recalled for another; the kill ring is shared by all. A recalled line is
-- edited in place of the history line, which never changes, and an
-- incremental search (M.search_start) shows the lines it finds recalled.

local formatting    <const> = require 'hub.lib.formatting'
local OrderedMap    <const> = require 'hub.lib.OrderedMap'
local tablex        <const> = require 'pl.tablex'

local M = {}

-- Lines kept in each history, changes kept for undo and kills kept for
-- yanking; the oldest are dropped first
local history_limit <const> = 1000
local undo_limit    <const> = 100
local kill_limit    <const> = 60

local render

local newline <const> = 0x0a

-- The text of code points t[i..j], j defaulting to the end. In pieces, as
-- table.unpack can't give a million values at once.
local function chars(t, i, j)
    j = j or #t
    if j - i < 4096 then
        return utf8.char(table.unpack(t, i, j))
    end
    local parts = {}
    for k = i, j, 4096 do
        table.insert(parts, utf8.char(table.unpack(t, k, math.min(k + 4095, j))))
    end
    return table.concat(parts)
end

-- The code points of a formatting code's parameters: hex digits and commas
local function is_parameter(c)
    return 0x30 <= c and c <= 0x39 or 0x41 <= c and c <= 0x46 or 0x61 <= c and c <= 0x66 or c == 0x2c
end

-- The first and last indexes in code points b of the formatting code that
-- b[i] is part of, or nil when it is part of none
local function code_at(b, i)
    if not b[i] then return nil end
    -- only the nearest control character back from i can have it, as
    -- parameters hold none
    local lo = i
    while b[lo] and i - lo < formatting.longest and is_parameter(b[lo]) do lo = lo - 1 end
    if not b[lo] or b[lo] >= 0x20 then return nil end
    -- read in ASCII, so that bytes count code points
    local ascii = {}
    for k = lo, math.min(lo + formatting.longest - 1, #b) do
        table.insert(ascii, string.char(b[k] < 0x80 and b[k] or 0x7f))
    end
    local after = formatting.code(table.concat(ascii), 1)
    if after and i < lo + after - 1 then return lo, lo + after - 2 end
end

-- What is edited as one at b[i]: the formatting code there, or b[i] alone
local function unit_at(b, i)
    local lo, hi = code_at(b, i)
    return lo or i, hi or i
end

-- The code points of text; a byte that isn't valid UTF-8 becomes U+FFFD
local function codepoints(text)
    local t, i = {}, 1
    while i <= #text do
        local n, bad = utf8.len(text, i)
        local stop = n and #text or bad - 1
        for _, c in utf8.codes(text:sub(i, stop)) do
            table.insert(t, c)
        end
        if n then break end
        table.insert(t, 0xFFFD)
        i = bad + 1
    end
    return t
end

---@return hub.Editor # a new, empty editor record, using a history
--- called 'default' until told otherwise
function M.new()
    ---@class hub.Editor
    ---@field buffer integer[] code points of the line
    ---@field cursor integer index into buffer
    ---@field histories table<string, hub.OrderedMap> each history by name
    ---@field history hub.OrderedMap the history in use (M.use_history):
    --- lines entered, numbered from 1
    ---@field edits table<integer, integer[]> edits to recalled lines of the
    --- history in use, by number; the line being typed is number
    --- last(history) + 1. Cleared with the line.
    ---@field undo hub.OrderedMap {buffer, cursor} before each change
    ---@field kills hub.OrderedMap killed text, as code points
    ---@field lines_before string rendered text of the lines before the
    --- cursor's, each with its line break, for the status bar
    ---@field before_cursor string the cursor's line, up to the cursor
    ---@field at_cursor string the cursor's line, from the cursor
    ---@field lines_after string the lines after the cursor's, each after
    --- its line break
    ---@field at integer|nil the number of the history line shown, while recalling
    ---@field search hub.EditorSearch|nil the history search going on
    ---@field last_search string|nil the query of the last history search
    ---@field state 'insert'|'erase'|'kill'|'tab'|'spell'|'yank'|nil the last
    --- change: typing, deleting a character, ...; nil for an edit
    ---@field tablist any[]|nil completions, when state is tab, or spellings
    --- when it is spell: strings from mklist, turned into code point arrays
    --- in place
    ---@field tabix integer|nil the completion shown
    ---@field yanked {at: integer, n: integer, k: integer, one_line: boolean|nil}|nil
    --- the text the last yank put in, its number in kills, and whether its
    --- line breaks went in as spaces, when state is yank
    local self = {}
    self.buffer = {}
    self.cursor = 1
    self.undo = OrderedMap.new(undo_limit)
    self.kills = OrderedMap.new(kill_limit)
    self.histories = {}
    M.use_history(self, 'default')
    render(self)
    return self
end

-- Remember the line before a change. A change that continues the last
-- one, when the state is already kind, joins it: a run of typing undoes
-- at once, and so does a run of completions.
---@param self hub.Editor
local function save(self, kind)
    if kind and self.state == kind then return end
    OrderedMap.insert(self.undo, nil, {buffer = tablex.copy(self.buffer), cursor = self.cursor})
end

---@param self hub.Editor
function M.undo(self)
    local last = OrderedMap.pop(self.undo)
    if last then
        self.buffer = last.buffer
        M.move(self, last.cursor)
    end
end

---@param self hub.Editor
function M.content(self)
    return chars(self.buffer, 1)
end

---@param self hub.Editor
function M.size(self)
    return #self.buffer
end

---@param self hub.Editor
function M.is_empty(self)
    return not self.buffer[1]
end

---@param self hub.Editor
function M.move(self, x, state)
    self.cursor = x
    self.state = state
    render(self)
end

-- Where the cursor's line starts and ends: the index of its first code
-- point, and of the line break after it, or one past the end
---@param self hub.Editor
local function line_bounds(self)
    local b, lo, hi = self.buffer, self.cursor, self.cursor
    while 1 < lo and b[lo - 1] ~= newline do lo = lo - 1 end
    while hi <= #b and b[hi] ~= newline do hi = hi + 1 end
    return lo, hi
end

-- Where C-a goes, and C-u kills back to: the start of the cursor's
-- line, or of the line before when already there
---@param self hub.Editor
local function line_beg(self)
    local b, lo = self.buffer, self.cursor
    if 1 < lo and b[lo - 1] == newline then lo = lo - 1 end
    while 1 < lo and b[lo - 1] ~= newline do lo = lo - 1 end
    return lo
end

-- Where C-e goes, and C-k kills up to: the end of the cursor's line, or
-- of the line after when already there
---@param self hub.Editor
local function line_end(self)
    local b, hi = self.buffer, self.cursor
    if b[hi] == newline then hi = hi + 1 end
    while hi <= #b and b[hi] ~= newline do hi = hi + 1 end
    return hi
end

---@param self hub.Editor
function render(self)
    local b = self.buffer
    local lo, hi = line_bounds(self)
    self.lines_before = chars(b, 1, lo - 1)
    self.before_cursor = chars(b, lo, self.cursor - 1)
    self.at_cursor = chars(b, self.cursor, hi - 1)
    self.lines_after = chars(b, hi)
end

-- The index of the first line break, or one past the end
local function first_break(buffer)
    return tablex.find(buffer, newline) or #buffer + 1
end

-- Neither a space, a tab nor a line break. Words end at these rather than
-- punctuation for C-w, as readline's do.
local function not_space(c)
    return c ~= 0x20 and c ~= 0x09 and c ~= newline
end

--- Empty the line, its undo and any recalling or search.
---@param self hub.Editor
function M.reset(self)
    self.buffer = {}
    self.undo = OrderedMap.new(undo_limit)
    self.edits = {}
    self.at = nil
    self.search = nil
    M.move(self, 1)
end

--- Reset, and empty the kill ring too: nothing typed is kept.
---@param self hub.Editor
function M.forget(self)
    M.reset(self)
    OrderedMap.reset(self.kills)
end

-- History ============================================================
--
-- Each history numbers its lines from 1, oldest first; the line being
-- typed is number last + 1, so moving through history is moving along the
-- numbers. Moving away from a line keeps what it shows in edits, and
-- coming back finds it as it was left.

--- Use the history called name, empty the first time. Changing history
--- ends recalling and any search: the line shown stays, now as the line
--- being typed, and edits to the other history's lines are dropped.
---@param self hub.Editor
---@param name string
function M.use_history(self, name)
    local history = self.histories[name]
    if not history then
        history = OrderedMap.new(history_limit)
        self.histories[name] = history
    end
    if history == self.history then return end
    self.history = history
    self.at = nil
    self.edits = {}
    self.search = nil
end

-- Two lines hold the same characters in the same order. Order matters:
-- otherwise an anagram of the last line would be dropped from history.
local function same_line(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

-- Add line to history as its newest, unless it is that already
---@param self hub.Editor
local function remember_line(self, line)
    local history = self.history
    local newest = OrderedMap.get(history, OrderedMap.last(history))
    if not (newest and same_line(newest, line)) then
        OrderedMap.insert(history, nil, line)
    end
end

-- The number of the line being typed
---@param self hub.Editor
local function typing_number(self)
    return OrderedMap.last(self.history) + 1
end

-- The number of the line shown: the one recalled, or the line being typed
---@param self hub.Editor
local function here(self)
    return self.at or typing_number(self)
end

-- Show line k, keeping the line shown in edits. Each line starts its own
-- undo; the old one is replaced rather than emptied, so a search can give
-- it back when abandoned.
---@param self hub.Editor
local function go_to(self, k)
    local from, line = here(self), OrderedMap.get(self.history, k)
    if k == from or not (line or k == typing_number(self)) then return end
    self.edits[from] = self.buffer
    self.buffer = self.edits[k] or tablex.copy(line or {})
    self.at = line and k or nil
    self.undo = OrderedMap.new(undo_limit)
    M.move(self, first_break(self.buffer))
end

---@param self hub.Editor
function M.older_history(self)
    go_to(self, here(self) - 1)
end

---@param self hub.Editor
function M.newer_history(self)
    if self.at then go_to(self, self.at + 1) end
end

---@param self hub.Editor
function M.oldest_history(self)
    go_to(self, OrderedMap.first(self.history))
end

-- back to the line being typed before recalling
---@param self hub.Editor
function M.newest_history(self)
    go_to(self, typing_number(self))
end

--- Keep the line being typed for later: all of it, line breaks too, goes
--- into history as the newest line, and the editor empties. Nothing while
--- recalling, or with nothing typed but spaces and line breaks.
---@param self hub.Editor
function M.keep_line(self)
    if self.at or not tablex.find_if(self.buffer, not_space) then return end
    remember_line(self, self.buffer)
    M.reset(self)
end

--- The line shown holds something typed: the line being typed, unless
--- empty, or a recalled line changed from its history.
---@param self hub.Editor
function M.typed(self)
    if not self.at then return not M.is_empty(self) end
    local line = OrderedMap.get(self.history, self.at)
    return not (line and same_line(line, self.buffer))
end

-- History search =====================================================
--
-- An incremental search back through the history in use, as readline's
-- C-r: each line found is shown as Up would show it, edits and all, with
-- the cursor after the match, so taking it leaves it recalled there, and
-- abandoning the search goes back to the line shown before, its undo too.

---@class hub.EditorSearch
---@field query string what is searched for
---@field failed boolean|nil no line has the query, or none further
---@field len integer code points in the match the cursor follows: the last
--- query found, which a failed query leaves in place; 0 before any
---@field from integer the line shown when the search began, as go_to numbers it
---@field cursor integer the cursor then
---@field undo hub.OrderedMap the undo then
---@field steps {query: string, failed: boolean|nil, len: integer, k: integer, cursor: integer}[]
--- where the search was before each step, for backspace

-- What line k shows when recalled: the line shown now, an edit left on
-- it, or the history line
---@param self hub.Editor
local function shown(self, k)
    if k == here(self) then return self.buffer end
    return self.edits[k] or OrderedMap.get(self.history, k)
end

-- Where query starts in the code points t, or nil. A query without capitals
-- matches either case; only ASCII letters have cases here.
local function find(t, query)
    local text = chars(t, 1)
    if not query:find '[A-Z]' then text = text:gsub('[A-Z]+', string.lower) end
    local at = text:find(query, 1, true)
    return at and utf8.len(text, 1, at - 1) + 1
end

-- The first history line from k toward dir (-1 older, 1 newer), k
-- included, that has the query and isn't the same as `skip`: its number and
-- where the query starts
local function seek(self, k, dir, query, skip)
    local first, last = OrderedMap.first(self.history), OrderedMap.last(self.history)
    while first <= k and k <= last do
        local t = shown(self, k)
        local at = find(t, query)
        if at and not (skip and same_line(t, skip)) then return k, at end
        k = k + dir
    end
end

-- Show line k, found with the query starting at `at`, the cursor after it
---@param self hub.Editor
---@param s hub.EditorSearch
local function show_found(self, s, k, at, query)
    s.len = utf8.len(query) --[[@as integer]] -- valid: the line has it
    go_to(self, k)
    M.move(self, at + s.len)
end

-- Remember where the search is, for backspace
---@param self hub.Editor
---@param s hub.EditorSearch
local function step(self, s)
    table.insert(s.steps, {query = s.query, failed = s.failed, len = s.len, k = here(self), cursor = self.cursor})
end

--- Start searching back from the line shown, with an empty query.
---@param self hub.Editor
function M.search_start(self)
    self.search = {query = '', len = 0, from = here(self), cursor = self.cursor, undo = self.undo, steps = {}}
    -- typing after the search is a change of its own, not more of a run
    -- of typing before it
    self.state = nil
end

--- Add text to the query, and show the line found: the one shown, if it
--- still has the query, or an older one.
---@param self hub.Editor
---@param text string
function M.search_add(self, text)
    local s = self.search
    ---@cast s -nil called only while searching
    step(self, s)
    s.query = s.query .. text
    local k, at = seek(self, self.at or typing_number(self) - 1, -1, s.query)
    s.failed = not k
    if k then show_found(self, s, k, at, s.query) end
end

-- Show the next line with the query toward dir, passing lines the same as
-- the one shown. An empty query is the last search's.
---@param self hub.Editor
local function search_step(self, dir)
    local s = self.search
    ---@cast s -nil called only while searching
    local query = s.query ~= '' and s.query or self.last_search
    if not query then return end
    step(self, s)
    s.query = query
    local k, at = seek(self, here(self) + dir, dir, query, self.buffer)
    s.failed = not k
    if k then show_found(self, s, k, at, query) end
end

--- An older line with the query.
---@param self hub.Editor
function M.search_older(self)
    search_step(self, -1)
end

--- A newer line with the query.
---@param self hub.Editor
function M.search_newer(self)
    search_step(self, 1)
end

--- Back to where the search was before its last step.
---@param self hub.Editor
function M.search_back(self)
    local s = self.search
    ---@cast s -nil called only while searching
    local last = table.remove(s.steps)
    if not last then return end
    s.query, s.failed, s.len = last.query, last.failed, last.len
    go_to(self, last.k)
    M.move(self, last.cursor)
end

-- End the search, remembering its query for the next
local function end_search(self)
    local query = self.search.query
    if query ~= '' then self.last_search = query end
    self.search = nil
end

--- Take the line found, to edit as a recalled line.
---@param self hub.Editor
function M.search_accept(self)
    end_search(self)
end

--- Abandon the search: back to the line shown before, as it was.
---@param self hub.Editor
function M.search_cancel(self)
    local s = self.search
    ---@cast s -nil called only while searching
    end_search(self)
    go_to(self, s.from)
    self.undo = s.undo
    M.move(self, s.cursor)
end

-- Lines waiting ======================================================

--- The first line, which Enter sends.
---@param self hub.Editor
---@return string
function M.first_line(self)
    return chars(self.buffer, 1, first_break(self.buffer) - 1)
end

--- How many lines wait after the first, not counting empty ones.
---@param self hub.Editor
---@return integer
function M.waiting(self)
    local b, n = self.buffer, 0
    for i, c in ipairs(b) do
        if c == newline and b[i + 1] and b[i + 1] ~= newline then n = n + 1 end
    end
    return n
end

--- Take the first line out, into history when `remember`, as the line
--- entered, and the empty lines after it: the rest stays, with a fresh
--- undo, the cursor at the end of the new first line.
---@param self hub.Editor
---@param remember boolean
function M.next_line(self, remember)
    local b = self.buffer
    local n = first_break(b)
    if remember then
        remember_line(self, table.move(b, 1, n - 1, 1, {}))
    end
    while b[n + 1] == newline do n = n + 1 end
    local rest = table.move(b, n + 1, #b, 1, {})
    M.reset(self)
    self.buffer = rest
    M.move(self, first_break(rest))
end

-- Editing ============================================================

---@param self hub.Editor
function M.backspace(self)
    local i = self.cursor
    if 1 < i then
        save(self)
        local lo, hi = unit_at(self.buffer, i - 1)
        tablex.removevalues(self.buffer, lo, hi)
        M.move(self, lo, 'erase')
    end
end

---@param self hub.Editor
function M.delete(self)
    if self.cursor <= #self.buffer then
        save(self)
        local lo, hi = unit_at(self.buffer, self.cursor)
        tablex.removevalues(self.buffer, lo, hi)
        self.cursor = lo
    end
    self.state = 'erase'
    render(self)
end

-- Cut buffer[lo..hi] into the kill ring. Consecutive kills add to the
-- newest kill, before it when killing backward. Killing nothing leaves
-- the ring alone. A formatting code partly in the range goes whole.
---@param self hub.Editor
local function kill(self, lo, hi, backward)
    if lo <= hi then
        save(self)
        lo = unit_at(self.buffer, lo)
        hi = select(2, unit_at(self.buffer, hi))
        -- a plain list, as state is: tablex.sub makes a pl.List
        local t = table.move(self.buffer, lo, hi, 1, {})
        tablex.removevalues(self.buffer, lo, hi)
        local kills = self.kills
        local newest = OrderedMap.get(kills, OrderedMap.last(kills))
        if self.state == 'kill' and newest then
            tablex.insertvalues(newest, backward and 1 or #newest + 1, t)
        else
            OrderedMap.insert(kills, nil, t)
        end
        M.move(self, lo, 'kill')
    else
        -- nor is the next kill added to an older one
        M.move(self, lo)
    end
end

---@param self hub.Editor
function M.kill_to_beg(self)
    kill(self, line_beg(self), self.cursor - 1, true)
end

---@param self hub.Editor
function M.kill_to_end(self)
    kill(self, self.cursor, line_end(self) - 1, false)
end

---@param self hub.Editor
function M.kill_prev_word(self, p)
    kill(self, M.search_prev_word(self, p), self.cursor - 1, true)
end

---@param self hub.Editor
function M.kill_prev_spaced_word(self)
    M.kill_prev_word(self, not_space)
end

---@param self hub.Editor
function M.kill_next_word(self)
    kill(self, self.cursor, M.search_next_word(self) - 1, false)
end

---@param self hub.Editor
function M.add(self, code)
    save(self, 'insert')
    table.insert(self.buffer, self.cursor, code)
    M.move(self, self.cursor + 1, 'insert')
end

-- Insert text at the cursor as one change, leaving the cursor after it;
-- in place of the `replace` code points before the cursor, if given
---@param self hub.Editor
---@param text string
---@param replace integer|nil
function M.insert(self, text, replace)
    if text == '' then return end
    save(self)
    if replace and replace > 0 then
        replace = math.min(replace, self.cursor - 1)
        tablex.removevalues(self.buffer, self.cursor - replace, self.cursor - 1)
        self.cursor = self.cursor - replace
    end
    local at = self.cursor
    local codes = codepoints(text)
    tablex.insertvalues(self.buffer, at, codes)
    M.move(self, at + #codes)
end

-- The cursor, or the end of the formatting code it is inside
---@param self hub.Editor
local function after_code(self)
    local lo, hi = code_at(self.buffer, self.cursor)
    return lo and lo < self.cursor and hi + 1 or self.cursor
end

--- The cursor's line up to the cursor, with the whole of a formatting
--- code the cursor is inside: what sets the formatting there.
---@param self hub.Editor
---@return string
function M.formatted_before(self)
    return chars(self.buffer, line_bounds(self), after_code(self) - 1)
end

--- Change the run of formatting codes that ends at the cursor, maybe
--- empty, to what f gives for it, as one change, the cursor after it. A
--- cursor inside a code goes to the code's end first. f gets the cursor's
--- line up to the run, the run, and the line after it.
---@param self hub.Editor
---@param f fun(before: string, codes: string, after: string): string
function M.replace_codes(self, f)
    local b, i = self.buffer, after_code(self)
    local from = i
    local lo = code_at(b, from - 1)
    while lo do
        from = lo
        lo = code_at(b, from - 1)
    end
    local line_lo, line_hi = line_bounds(self)
    local old = chars(b, from, i - 1)
    local new = f(chars(b, line_lo, from - 1), old, chars(b, i, line_hi - 1))
    if new == old then
        M.move(self, i)
        return
    end
    save(self)
    if from < i then tablex.removevalues(b, from, i - 1) end
    local codes = codepoints(new)
    tablex.insertvalues(b, from, codes)
    M.move(self, from + #codes)
end

--- Insert text as M.insert does, leaving the cursor at the end of its
--- first line, the one that goes first.
---@param self hub.Editor
---@param text string
function M.insert_lines(self, text)
    local at = self.cursor
    M.insert(self, text)
    local n = tablex.find(self.buffer, newline, at)
    if n and n < self.cursor then M.move(self, n) end
end

-- Swap the characters before and after the cursor, or at an end of the
-- line the two there, leaving the cursor after them; a formatting code
-- counts as one
---@param self hub.Editor
function M.swap(self)
    local b = self.buffer
    local i = self.cursor
    local first, past = line_bounds(self)
    if first == past then return end
    if i >= past then i = past - 1 end
    i = unit_at(b, i)
    if i == first then i = select(2, unit_at(b, first)) + 1 end
    if i >= past then return end -- only one

    save(self)
    local lo = unit_at(b, i - 1)
    local _, hi = unit_at(b, i)
    local before = table.move(b, lo, i - 1, 1, {})
    tablex.removevalues(b, lo, i - 1)
    tablex.insertvalues(b, hi - #before + 1, before)
    M.move(self, hi + 1)
end

local hexdigits = {
    [48] = 0,
    [49] = 1,
    [50] = 2,
    [51] = 3,
    [52] = 4,
    [53] = 5,
    [54] = 6,
    [55] = 7,
    [56] = 8,
    [57] = 9,
    [65] = 10, [97] = 10,
    [66] = 11, [98] = 11,
    [67] = 12, [99] = 12,
    [68] = 13, [100] = 13,
    [69] = 14, [101] = 14,
    [70] = 15, [102] = 15,
}

-- Look for sequences of 'x' and then hex digits just before the cursor.
-- A line break is allowed, and separates lines as M-Enter does, except
-- with one_line, for a line that can't break. NUL is not, since text goes
-- through C strings.
---@param self hub.Editor
---@param one_line boolean|nil
function M.hexinput(self, one_line)
    local b = self.buffer
    local last = self.cursor - 1

    -- Support ^A style control characters
    if 1 < last
    and b[last - 1] == 0x5e -- '^'
    then
        local c = b[last]
        if 0x41 <= c and c <= 0x5f -- ^A-^Z ^[ ^\ ^] ^^ ^_
        and not (one_line and c - 0x40 == newline)
        then
            save(self)
            b[last - 1] = c - 0x40 -- replaces the '^' with control character
            table.remove(b, last)
            M.move(self, last)
            return
        end
    end

    -- Support x0123 style unicode values
    -- Find the value of i such than i points at: x[0-9a-fA-F]+
    if not hexdigits[b[last]] then return end -- no digits before the cursor
    local first = last
    while 1 < first do
        if b[first - 1] == 120 then -- check for 'x'

            -- Compute new value
            -- the value must be a character other than NUL
            local acc = 0
            for j = first, last do
                acc = 16 * acc + hexdigits[b[j]]
                if acc > 0x10ffff then return end
            end
            -- surrogates aren't characters, and make the line invalid UTF-8
            if acc == 0 or 0xD800 <= acc and acc <= 0xDFFF then return end
            if one_line and acc == newline then return end

            -- replace escape sequence with value
            save(self)
            tablex.removevalues(b, first, last)
            b[first - 1] = acc -- replaces the 'x'

            M.move(self, first)
            return -- done
        elseif hexdigits[b[first - 1]] then
            first = first - 1
        else
            return -- bad sequence
        end
    end
end

---@param self hub.Editor
function M.move_to_beg(self)
    M.move(self, line_beg(self))
end

---@param self hub.Editor
function M.move_to_end(self)
    M.move(self, line_end(self))
end

---@param self hub.Editor
function M.move_left(self)
    if self.cursor > 1 then
        M.move(self, self.cursor - 1)
    end
end

---@param self hub.Editor
function M.move_right(self)
    if self.cursor <= #self.buffer then
        M.move(self, self.cursor + 1)
    end
end

---@param self hub.Editor
function M.move_next_word(self)
    M.move(self, M.search_next_word(self))
end

---@param self hub.Editor
function M.move_prev_word(self)
    M.move(self, M.search_prev_word(self))
end

-- Letters and digits, counting every non-ASCII character as a letter
local function is_word(c)
    return c >= 0x80 or string.char(c):find '[0-9A-Za-z]' ~= nil
end

-- Whether b[i] is in a word as p tells them; by default formatting codes
-- aren't, whatever their digits
local function in_word(b, i, p)
    if p then return p(b[i]) end
    return is_word(b[i]) and not code_at(b, i)
end

-- The end of the word at or after a position (default: the cursor). A
-- formatting code inside a word doesn't end it.
---@param self hub.Editor
function M.search_next_word(self, at)
    local i = at or self.cursor
    local b = self.buffer
    local n = #b
    while i <= n and not in_word(b, i) do i = i + 1 end
    while i <= n do
        while i <= n and in_word(b, i) do i = i + 1 end
        local j = i
        local _, hi = code_at(b, j)
        while hi do
            j = hi + 1
            _, hi = code_at(b, j)
        end
        if j == i or j > n or not in_word(b, j) then break end
        i = j
    end
    return i
end

-- The start of the word before a position (default: the cursor), words
-- being what p tells, or as for M.search_next_word
---@param self hub.Editor
function M.search_prev_word(self, p, at)
    local i = at or self.cursor
    local b = self.buffer
    if 1 < i then
        i = i - 1
    end
    while 1 < i and not in_word(b, i, p) do
        i = i - 1
    end
    while 1 < i do
        while 1 < i and in_word(b, i - 1, p) do i = i - 1 end
        local j = i
        local lo = code_at(b, j - 1)
        while lo do
            j = lo
            lo = code_at(b, j - 1)
        end
        if j == i or j == 1 or not in_word(b, j - 1, p) then break end
        i = j
    end
    return i
end

-- Swap the words before and after the cursor, or at the end of the line
-- the last two, leaving the cursor after them
---@param self hub.Editor
function M.swap_words(self)
    local b = self.buffer
    -- the line alone, for the searches to stay in it
    local first, past = line_bounds(self)
    local line = {buffer = table.move(b, first, past - 1, 1, {}), cursor = self.cursor - first + 1}
    ---@cast line hub.Editor the searches read no more of one
    local s2 = M.search_prev_word(line, nil, M.search_next_word(line))
    local e2 = M.search_next_word(line, s2)
    local s1 = M.search_prev_word(line, nil, s2)
    local e1 = M.search_next_word(line, s1)
    if s2 < e1 then return end -- fewer than two words
    local before = first - 1
    s1, e1, s2, e2 = s1 + before, e1 + before, s2 + before, e2 + before

    save(self)
    -- a plain list, as state is: tablex.sub makes a pl.List
    local t = {}
    for _, span in ipairs {{1, s1 - 1}, {s2, e2 - 1}, {e1, s2 - 1}, {s1, e1 - 1}, {e2, #b}} do
        table.move(b, span[1], span[2], #t + 1, t)
    end
    self.buffer = t
    M.move(self, e2)
end

-- Case changes are ASCII only
local function upcase(c)
    if 0x61 <= c and c <= 0x7a then return c - 0x20 end
    return c
end

local function downcase(c)
    if 0x41 <= c and c <= 0x5a then return c + 0x20 end
    return c
end

-- Change the letters from the cursor to the end of the word and move
-- there. f gets each word character and whether it is the first.
---@param self hub.Editor
local function change_word(self, f)
    local b = self.buffer
    local j = M.search_next_word(self)
    local first, saved = true, false
    for i = self.cursor, j - 1 do
        if in_word(b, i) then
            local c = f(b[i], first)
            first = false
            if c ~= b[i] then
                if not saved then
                    save(self)
                    saved = true
                end
                b[i] = c
            end
        end
    end
    M.move(self, j)
end

---@param self hub.Editor
function M.upcase_word(self) change_word(self, upcase) end
---@param self hub.Editor
function M.downcase_word(self) change_word(self, downcase) end
---@param self hub.Editor
function M.capitalize_word(self)
    change_word(self, function(c, first)
        if first then return upcase(c) else return downcase(c) end
    end)
end

-- Insert kill k at the cursor, remembering where for paste_older; with
-- one_line, its line breaks as spaces
---@param self hub.Editor
local function yank(self, k, one_line)
    local t = OrderedMap.get(self.kills, k)
    if one_line then
        t = tablex.map(function(c) return c == newline and 0x20 or c end, t)
    end
    local at = self.cursor
    tablex.insertvalues(self.buffer, at, t)
    self.yanked = {at = at, n = #t, k = k, one_line = one_line}
    M.move(self, at + #t, 'yank')
end

--- Insert the newest kill; with one_line, for a line that can't break,
--- its line breaks as spaces.
---@param self hub.Editor
---@param one_line boolean|nil
function M.paste(self, one_line)
    if OrderedMap.size(self.kills) > 0 then
        save(self)
        yank(self, OrderedMap.last(self.kills), one_line)
    end
end

-- Right after a paste, replace what it put in with the next older kill,
-- going round to the newest after the oldest
---@param self hub.Editor
function M.paste_older(self)
    local y = self.yanked
    local kills = self.kills
    if self.state ~= 'yank' or OrderedMap.size(kills) < 2 then return end
    ---@cast y -nil yank sets yanked with the state
    save(self)
    tablex.removevalues(self.buffer, y.at, y.at + y.n - 1)
    self.cursor = y.at
    local k = y.k - 1
    if k < OrderedMap.first(kills) then k = OrderedMap.last(kills) end
    yank(self, k, y.one_line)
end

-- Put candidate tabix of tablist in place of buffer[i..cursor-1], the
-- cursor after it
---@param self hub.Editor
local function show_candidate(self, i, state)
    save(self, state)
    local buffer = self.buffer
    tablex.removevalues(buffer, i, self.cursor - 1)
    local new = self.tablist[self.tabix]
    tablex.insertvalues(buffer, i, new)
    M.move(self, i + #new, state)
end

---@param self hub.Editor
function M.tab(self, dir, mklist)
    local cur = self.cursor
    local i

    if self.state == 'tab' then
        local tabix = self.tabix
        local tablist = self.tablist
        ---@cast tabix -nil
        ---@cast tablist -nil a completion sets both with the state
        self.tabix = (tabix + dir - 1) % #tablist + 1
        i = cur - #tablist[tabix]
    else
        -- the spaceless run before the cursor: empty just after a space;
        -- what comes before it on the cursor's line is the prefix
        local b = self.buffer
        i = cur
        while 1 < i and b[i - 1] ~= 32 and b[i - 1] ~= newline do
            i = i - 1
        end
        local lo = i
        while 1 < lo and b[lo - 1] ~= newline do lo = lo - 1 end
        local prefix = chars(b, lo, i - 1)
        -- formatting codes in the run stay, and what follows them is
        -- completed
        for k = i, cur - 1 do
            if code_at(b, k) then i = k + 1 end
        end
        local seed = chars(b, i, cur - 1)
        -- kept only when there are candidates: a cycle of spellings
        -- shares these fields, and may be the one going on
        local tabix, tablist = mklist(prefix, seed)
        if tablist == nil then
            return
        end
        self.tabix, self.tablist = tabix, tablist
        for ix, str in ipairs(self.tablist) do
            self.tablist[ix] = codepoints(str)
        end
    end

    show_candidate(self, i, 'tab')
end

-- Replace a word of the cursor's line with each of a list of spellings in turn,
-- and then the word as it was; the cursor goes after it. A run of
-- replacements undoes at once, back to where the cursor was.
-- pick(line, at) chooses the word given the line and the cursor's byte
-- offset in it: it returns the word's first and last bytes and the
-- spellings, or nil to leave the line alone.
---@param self hub.Editor
---@param dir integer 1 for the next spelling, -1 for the one before
---@param pick fun(line: string, at: integer): integer|nil, integer|nil, string[]|nil
function M.replace_word(self, dir, pick)
    local i
    if self.state == 'spell' then
        local tabix = self.tabix
        local tablist = self.tablist
        ---@cast tabix -nil
        ---@cast tablist -nil a replacement sets both with the state
        self.tabix = (tabix + dir - 1) % #tablist + 1
        i = self.cursor - #tablist[tabix]
    else
        -- the cursor's line, which starts at code point start
        local line = self.before_cursor .. self.at_cursor
        local start = self.cursor - utf8.len(self.before_cursor)
        local lo, hi, list = pick(line, #self.before_cursor + 1)
        if not (lo and hi and list and list[1]) then return end
        -- byte offsets to code point indexes
        local first = start + utf8.len(line, 1, lo - 1)
        local last = start + utf8.len(line, 1, hi) - 1
        local spellings = {}
        for ix, str in ipairs(list) do
            spellings[ix] = codepoints(str)
        end
        table.insert(spellings, codepoints(line:sub(lo, hi)))
        save(self) -- with the cursor where it is, for undo
        self.state = 'spell'
        self.tablist = spellings
        self.tabix = dir == 1 and 1 or #spellings - 1
        self.cursor = last + 1
        i = first
    end
    show_candidate(self, i, 'spell')
end

return M
