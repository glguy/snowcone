-- Native handles.
--
-- Handles are held here so they stay reachable, since a collected timer
-- never fires, and so shutdown can close everything. The table lives in
-- HUB.resources, outside HUB.state, because handles are not data. A task
-- holds its own lookup or child (runtime/task.lua).

local log       <const> = require 'hub.runtime.log'
local traceback <const> = require 'hub.lib.traceback'

local M = {}

local function items()
    local r = HUB.resources
    if r.items == nil then
        r.items = {}
        r.next_id = 0
    end
    return r.items
end

-- Close an entry's handle. An error is logged and not raised, even in
-- strict mode, so the handles after it still close.
local function finalize(entry)
    local finalizer = entry.finalizer
    if finalizer then
        local ok, err = xpcall(function() entry.handle[finalizer](entry.handle) end, traceback)
        if not ok then
            log.error(string.format('closing %s (%s)', entry.kind, entry.owner), err)
        end
    end
end

--- Hold a native handle. After close_all it is closed at once instead, and
--- M.get doesn't know its id: an open handle would keep the process running.
---@param kind string 'timer', 'connection', 'httpd', ...
---@param owner string module or plugin that is responsible for it
---@param handle any
---@param finalizer string|nil method that closes it
---@return integer
function M.add(kind, owner, handle, finalizer)
    local t = items()
    local id = HUB.resources.next_id + 1
    HUB.resources.next_id = id
    local entry = {kind = kind, owner = owner, handle = handle, finalizer = finalizer}
    if HUB.resources.closed then
        finalize(entry)
    else
        t[id] = entry
    end
    return id
end

---@param id integer
---@return any # the handle, or nil if the id is unknown
function M.get(id)
    local entry = items()[id]
    return entry and entry.handle
end

--- Forget a handle without closing it, after it finished on its own.
---@param id integer
---@return any # the handle, or nil if the id is unknown
function M.remove(id)
    local t = items()
    local entry = t[id]
    t[id] = nil
    return entry and entry.handle
end

--- Close a handle and forget it. Unknown ids are ignored.
function M.close(id)
    local t = items()
    local entry = t[id]
    if entry then
        t[id] = nil
        finalize(entry)
    end
end

--- Close every handle that an owner holds.
function M.close_owner(owner)
    local t = items()
    for id, entry in pairs(t) do
        if entry.owner == owner then
            t[id] = nil
            finalize(entry)
        end
    end
end

--- Close every handle, and any added from now on, for shutdown.
function M.close_all()
    local t = items()
    HUB.resources.closed = true
    for id, entry in pairs(t) do
        t[id] = nil
        finalize(entry)
    end
end

--- Iterate over held handles: id, {kind, owner, handle, finalizer}
function M.each()
    return pairs(items())
end

return M
