-- A number of things in words: plural(n, 'user') is '1 user' or
-- '2 users', and plural(n, 'entry', 'entries') names a plural that
-- isn't the singular with an s.

---@param n integer
---@param one string
---@param many string|nil
---@return string
return function(n, one, many)
    return string.format('%d %s', n, n == 1 and one or many or one .. 's')
end
