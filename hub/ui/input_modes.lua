-- What each input mode is, in one place: everything that treats modes
-- differently asks here (control.input_mode), but for what Enter does,
-- which is with the keys (ui/keymap.lua).

---@class hub.InputMode
---@field color string the status bar's while it is on, as ncurses.COLOR_<color>
---@field history string|nil the history its lines go into and are recalled
--- from; without one, there is none
---@field lines boolean|nil the text can hold several lines
---@field formatting boolean|nil the text can hold IRC formatting
---@field sends string|nil the line goes to the shown buffer, as this
--- command: a talk mode
---@field typing boolean|nil the buffer is told that we are typing

-- Commands keep a history apart from the lines said in buffers, so a
-- recalled command is never said in a buffer, nor a recalled line run as a
-- command.
---@type table<string, hub.InputMode>
return {
    command = {color = 'BLUE', history = 'command', lines = true, formatting = true},
    talk = {color = 'GREEN', history = 'chat', lines = true, formatting = true,
        sends = 'PRIVMSG', typing = true},
    quiet = {color = 'GREEN', history = 'chat', lines = true, formatting = true,
        sends = 'PRIVMSG'},
    action = {color = 'MAGENTA', history = 'chat', lines = true, formatting = true,
        sends = 'PRIVMSG', typing = true},
    notice = {color = 'YELLOW', history = 'chat', lines = true, formatting = true,
        sends = 'NOTICE'},
    filter = {color = 'CYAN'},
    password = {color = 'RED'},
}
