-- The terminal: lending it to a child process, whether it has focus, its
-- window title, and escapes written to it outside the screen (a bell).
-- While a child has the terminal, nothing of ours reaches it: the title
-- waits for the next frame, and an escape is held until the terminal is
-- back.
--
-- One child at a time has the terminal. Two would both read it, so their
-- prompts and keystrokes would mix, and one restoring the echo the other
-- turned off would show what was typed for the other. Tasks that want it
-- queue in the order they asked; each, given it, keeps the UI suspended
-- through the handoff.
--
-- All live in HUB so a reload doesn't lose track of them: the task
-- holding the terminal and those queued for it, focus as the UI last
-- heard it, the title last written, and the escapes held.

local dispatch <const> = require 'hub.runtime.dispatch'

local M = {}

--- Take the terminal for a task, or queue the task for it.
---@param id integer task id
---@return boolean # true when the task has the terminal now
function M.acquire(id)
    if HUB.tty_holder == nil then
        HUB.tty_holder = id
        snowcone.stop_input()
        return true
    end
    HUB.tty_queue = HUB.tty_queue or {}
    table.insert(HUB.tty_queue, id)
    return false
end

--- Give up the terminal, or a place in the queue. The terminal passes to
--- the next task queued, with the UI still suspended; with none queued
--- the UI takes it back.
---@param id integer task id
---@return integer|nil # the task that has the terminal now, which the
--- caller must wake; nil when it didn't change hands
function M.release(id)
    local queue = HUB.tty_queue or {}
    if HUB.tty_holder ~= id then
        for i, queued in ipairs(queue) do
            if queued == id then
                table.remove(queue, i)
                break
            end
        end
        return nil
    end
    local next_id = table.remove(queue, 1)
    HUB.tty_holder = next_id
    if next_id == nil then
        snowcone.start_input()
        local held = HUB.tty_held
        HUB.tty_held = nil
        for _, escape in ipairs(held or {}) do M.write_escape(escape) end
        -- the child may have set a title of its own
        M.forget_title()
        dispatch.dirty()
    end
    return next_id
end

---@return boolean # true while a child process has the terminal
function M.suspended()
    return HUB.tty_holder ~= nil
end

--- Record the terminal gaining or losing focus, as the UI hears it.
---@param on boolean
function M.set_focus(on)
    HUB.tty_unfocused = not on or nil
end

---@return boolean # true unless the terminal has said it lost focus;
--- always true without a UI
function M.focused()
    return not HUB.tty_unfocused
end

--- Write an escape sequence to the terminal now, or once a child process
--- has given it back.
---@param escape string the whole sequence, any text in it scrubbed
--- (hub.lib.scrub)
function M.write_escape(escape)
    if HUB.tty_holder ~= nil then
        HUB.tty_held = HUB.tty_held or {}
        table.insert(HUB.tty_held, escape)
        return
    end
    io.stdout:write(escape)
    io.stdout:flush()
end

--- Put text on the clipboard, by the terminal (OSC 52). A terminal that
--- doesn't do that, or isn't allowed to, ignores it, and none says whether
--- it did.
---@param text string any bytes
function M.copy(text)
    M.write_escape('\x1b]52;c;' .. mybase64.to_base64(text) .. '\x07')
end

--- Set the window title and icon name (OSC 0), unless it is the one last
--- written. The native side saves the titles it found and restores them at
--- exit.
---@param title string scrubbed of control characters (hub.lib.scrub),
--- C1 included
function M.set_title(title)
    if HUB.tty_title == title then return end
    HUB.tty_title = title
    snowcone.set_title(title)
end

--- Forget the title last written, so the next set_title writes it even
--- if it is the same: for when something else may have changed it.
function M.forget_title()
    HUB.tty_title = nil
end

return M
