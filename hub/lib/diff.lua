-- The lines that differ between two lists of lines, as a diff shows them:
-- the fewest removed and added, by Myers' algorithm, with each run of
-- changes giving what went before what came in its place.

local M = {}

-- The fewest lines removed from a[lo..n] and added from b[lo..m] that
-- turn one into the other: each {mark, line} in order, mark ' ' for a
-- line kept. Nil past max of them, as the search costs time and memory
-- with the square of how many there are.
local function shortest_edit(a, b, lo, n, m, max)
    local na, nb = n - lo + 1, m - lo + 1
    local trace = {}
    local V = {[1] = 0}
    local found
    for d = 0, math.min(max, na + nb) do
        local Vd = {}
        for k = -d, d, 2 do
            local x
            if k == -d or (k ~= d and V[k - 1] < V[k + 1]) then
                x = V[k + 1] -- down: a line of b added
            else
                x = V[k - 1] + 1 -- right: a line of a removed
            end
            local y = x - k
            while x < na and y < nb and a[lo + x] == b[lo + y] do x, y = x + 1, y + 1 end
            Vd[k] = x
            if x >= na and y >= nb then found = d break end
        end
        trace[d] = Vd
        V = Vd
        if found then break end
    end
    if not found then return nil end

    -- back from the end, along the path that got there
    local out = {}
    local x, y = na, nb
    for d = found, 1, -1 do
        local prev = trace[d - 1]
        local k = x - y
        local pk
        if k == -d or (k ~= d and prev[k - 1] < prev[k + 1]) then pk = k + 1 else pk = k - 1 end
        local px = prev[pk]
        local py = px - pk
        while x > px and y > py do
            out[#out + 1] = {' ', a[lo + x - 1]}
            x, y = x - 1, y - 1
        end
        if pk == k + 1 then
            out[#out + 1] = {'+', b[lo + y - 1]}
        else
            out[#out + 1] = {'-', a[lo + x - 1]}
        end
        x, y = px, py
    end
    while x > 0 do
        out[#out + 1] = {' ', a[lo + x - 1]}
        x = x - 1
    end
    -- reversed into order
    for i = 1, #out // 2 do out[i], out[#out + 1 - i] = out[#out + 1 - i], out[i] end
    return out
end

--- Every line of a and b, each {mark, line}: ' ' for one in both, '-'
--- for one only in a, '+' for one only in b, in the order of each. The
--- '-' and '+' are the fewest that turn a into b, and in each run of them
--- the '-' come first. Past max_changes of them (default 500) the part
--- between the lines alike at both ends is given whole, as removed and
--- then added.
---@param a string[]
---@param b string[]
---@param max_changes integer|nil
---@return {[1]: ' '|'-'|'+', [2]: string}[]
function M.lines(a, b, max_changes)
    -- the lines alike at the start and the end are alike: the search is
    -- only for what is between
    local first = 0
    while first < #a and first < #b and a[first + 1] == b[first + 1] do first = first + 1 end
    local last = 0
    while last < #a - first and last < #b - first and a[#a - last] == b[#b - last] do last = last + 1 end
    local n, m = #a - last, #b - last

    local all = {}
    for k = 1, first do all[k] = {' ', a[k]} end
    local between = shortest_edit(a, b, first + 1, n, m, max_changes or 500)
    if between then
        local k = 1
        while k <= #between do
            if between[k][1] == ' ' then
                all[#all + 1] = between[k]
                k = k + 1
            else
                local run_end = k
                while run_end + 1 <= #between and between[run_end + 1][1] ~= ' ' do run_end = run_end + 1 end
                for _, mark in ipairs {'-', '+'} do
                    for r = k, run_end do
                        if between[r][1] == mark then all[#all + 1] = between[r] end
                    end
                end
                k = run_end + 1
            end
        end
    else
        for k = first + 1, n do all[#all + 1] = {'-', a[k]} end
        for k = first + 1, m do all[#all + 1] = {'+', b[k]} end
    end
    for k = #a - last + 1, #a do all[#all + 1] = {' ', a[k]} end
    return all
end

return M
