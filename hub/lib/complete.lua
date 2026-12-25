-- Tab's candidates for a command's arguments: picking names that start
-- with what is typed, and the complete functions (hub.Complete, in
-- commands/run.lua) that commands use most.

local M = {}

--- Tab's candidates among names: those starting with seed, in any case,
--- sorted.
---@param names string[]
---@param seed string
---@return string[]
function M.starting(names, seed)
    local t = {}
    seed = seed:lower()
    for _, name in ipairs(names) do
        if name:sub(1, #seed):lower() == seed then table.insert(t, name) end
    end
    table.sort(t)
    return t
end

--- How many words come before the one being completed.
---@param before string the arguments before it
---@return integer
function M.words_before(before)
    return select(2, before:gsub('[^ ]+', ''))
end

--- A complete function for a command of one argument: the names
--- names(ctx) gives that start with it, and none past it.
---@param names fun(ctx: hub.CommandContext): string[]
---@return hub.Complete
function M.one_of(names)
    return function(ctx, before, seed)
        if before:find '%S' then return {} end
        return M.starting(names(ctx), seed)
    end
end

--- A complete function for a command whose arguments have no candidates.
---@return string[]
function M.nothing()
    return {}
end

--- A complete function for a command whose first argument the default
--- completes, such as a nick: the default for it, then the names
--- starting with the second, if names are given, and none past them.
---@param names string[]|nil
---@return hub.Complete
function M.default_first(names)
    return function(_, before, seed)
        local n = M.words_before(before)
        if n == 0 then return nil end
        if n == 1 and names then return M.starting(names, seed) end
        return {}
    end
end

return M
