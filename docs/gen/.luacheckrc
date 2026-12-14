-- The handbook's generators run in the client, with its native modules,
-- and boot snowcone, which sets HUB. The screenshots stop the clock for
-- snowcone by replacing its monotonic clock, os.time and os.date, and
-- give it a home of their own with os.getenv. A scene's protocol line reads
-- better whole than wrapped.
return {
std = "lua54",
max_line_length = false,
globals = {"HUB"},
read_globals = {"snowcone", "ncurses", "tty_height", "tty_width", "myhunspell"},
files = {
    ["screens.lua"] = {globals = {"os.time", "os.date", "os.getenv", "snowcone.monotime"}},
},
}
