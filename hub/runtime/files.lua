-- The user's files: Tab's candidates for a path typed in a command, and
-- files hub writes.

local path   <const> = require 'pl.path'
local config <const> = require 'hub.runtime.config'

local M = {}

--- Tab's candidates for a path typed in a command, which config.user_path
--- resolves: the entries of its directory starting with what follows its
--- last /, with what comes before kept as typed, and a directory's
--- ending in / to go on into. Entries starting with a dot are offered
--- only for a seed whose last part does; names with a space, never, as
--- a word Tab completes has none, nor names that aren't UTF-8, which the
--- line can't hold. A lone ~ is the home directory, ~/.
---@param seed string
---@return string[]
function M.complete_path(seed)
    if seed == '~' then return {'~/'} end
    local head, base = seed:match '^(.*/)([^/]*)$'
    if not head then head, base = '', seed end
    local t = {}
    -- no directory to list, or no HOME to find it from, offers nothing
    local ok, dir = pcall(config.user_path, head == '' and '.' or head)
    if not ok then return t end
    local iter, state
    ok, iter, state = pcall(path.dir, dir)
    if not ok then return t end
    local dots = base:sub(1, 1) == '.'
    for name in iter, state do
        if name ~= '.' and name ~= '..' and name:sub(1, #base) == base
            and (dots or name:sub(1, 1) ~= '.') and not name:find ' ' and utf8.len(name) then
            local isdir = path.isdir(path.join(dir, name))
            table.insert(t, head .. name .. (isdir and '/' or ''))
        end
    end
    table.sort(t)
    return t
end

--- A complete function for a command of one argument that is a path.
---@type hub.Complete
function M.complete_file(_, before, seed)
    if before:find '%S' then return {} end
    return M.complete_path(seed)
end

--- Create a file only its owner can read, for private keys. An existing
--- file is an error, so a key is never overwritten.
---@param filename string
---@param content string
---@return true|nil
---@return string|nil error
function M.write_private(filename, content)
    return snowcone.write_private(filename, content)
end

--- Make a file hold content, all or nothing: a crash or a full disk
--- leaves the old file or the new, never part of one. A symlink is
--- followed and stays a symlink, and the file keeps its mode; a private
--- one is 0600, new or not. A file that isn't writable is refused, as a
--- write in place would be.
---@param filename string
---@param content string
---@param private boolean|nil
---@return true|nil
---@return string|nil error
function M.replace(filename, content, private)
    return snowcone.replace_file(filename, content, private)
end

return M
