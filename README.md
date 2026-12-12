# Snowcone - solanum server notice console and chat client

Snowcone is a small core C++ project that provides the facilities
necessary for a highly configurable and robust IRC functionality.
Its behavior is programmable via the Lua scripting language. Its Lua
application, hub, makes snowcone the premiere solanum server notice
console as well as a relaxed chat client, on any number of networks.

To use snowcone, create a configuration file as described below
and run hub:

```sh
# runs the installed hub; from a build tree, give the path to
# hub/init.lua first: snowcone path/to/hub/init.lua
$ snowcone
```

## Dependencies

These are the baseline dependencies

```sh
# Debian build dependencies
apt install cmake pkg-config liblua5.4-dev libidn-dev libssl-dev libncurses-dev libgeoip-dev lua-mmdb lua-penlight lua-rex-pcre2-dev
# Optional for spell checking
apt install libhunspell-dev hunspell-en-us
# Optional for testing
apt install libgmock-dev libgtest-dev libvterm-dev lua-check

# Homebrew
brew install cmake pkg-config lua luarocks libidn ncurses openssl pcre2
# Optional for spell checking; Homebrew has no dictionaries, so get an
# en_US.aff and en_US.dic from https://github.com/LibreOffice/dictionaries
# or wordlist.aspell.net and point [spell] at them (docs/CONFIG.md)
brew install hunspell
# Optional for testing
brew install googletest libvterm luacheck
# Lua run-time dependencies
luarocks install penlight mmdblua lrexlib-pcre2

# On ARM mac you'll need to specify where pcre2 is installed
luarocks install lrexlib-pcre2 PCRE2_DIR=/opt/homebrew/opt/pcre2
```

Snowcone can also make use of doxygen and luacheck.

## Building and running

```sh
cmake --preset arm-mac
cmake --build --preset arm-mac --target install
out/install/arm-mac/bin/snowcone
```

## Hub - dashboard and chat on many networks

`snowcone` runs hub, a server notice dashboard and chat client that
connects to any number of networks at once. It reads
`~/.config/snowcone/hub.toml` (or `--config=PATH`), and `key.path=value`
arguments override settings for one run (`snowcone --help`). Every
connection setting lives in a `[[networks]]` table. [docs/CONFIG.md](docs/CONFIG.md) describes every
setting.

```toml
[ui]
profile = 'all'            # view rotation: 'dashboard', 'chat' or 'all'

[mention]
patterns = ['%f[%w]mynick%f[^%w]']

[[networks]]
id = 'libera'
features = {admin = false}            # default: all on
servers_file = 'servers.toml'         # regions, aliases, kline reasons
reconnect = { min_delay = 1, max_delay = 300 }
rate_limit = { burst = 5, interval = 2 }  # optional; unlimited without it
snomask = '+BFZbcklnsx'               # set after opering
[networks.socket]
host = 'irc.libera.chat'
port = 6697
[[networks.layers]]
type = 'tls'
[networks.identity]
nick = 'mynick'
[networks.sasl]
automatic = ['PLAIN']
[[networks.sasl.credentials]]
mechanism = 'PLAIN'
username = 'mynick'
password = { command = 'pass', arguments = ['show', 'libera'] }
[[networks.watches]]
pattern = 'badbot'
color = 'red'
beep = true

[[networks]]
id = 'oftc'
features = {snotice = false, oper = false, admin = false, topology = false}
[networks.socket]
host = 'irc.oftc.net'
port = 6697
[[networks.layers]]
type = 'tls'
[networks.identity]
nick = 'mynick'
```

Secrets (passwords, keys) can be a string, `{ file = 'path' }`,
`{ command = 'program', arguments = [...] }` or `{ prompt = 'label' }`.

Some things to know:

- The status bar lists the networks in use, colored by state, with `+` or
  `!` for unseen chat and then your oper modes there (`o`, or the `a`,
  `h`, `p` of Solanum or the `a`, `S` of OFTC hybrid you have); click one, use M-1..9, or `/net <id>` to choose
  the current network, or shift-click one to dismiss its unseen chat
  without going there. A network without `autoconnect` stays off it until
  `/connect`, and `/shelve` disconnects one and takes it off again,
  discarding its buffers; `/disconnect` keeps them.
  `/networks` shows them all. In the buffer view, `←` before the buffer's
  name goes back to the previous buffer, as M-s does, and after it come
  the buffers with unseen messages: click one to go there, or shift-click
  it to dismiss its unseen messages and stay where you are.
- Commands that act on a network can name one after the command:
  `/quote@oftc WHOIS someone`. `/quote` sends tags as typed:
  `/quote @+draft/react=👍;+draft/reply=abc TAGMSG #chan`.
- Every scrolling list is a rolling buffer: new lines replace the oldest
  above the divider, so nothing moves under the mouse.
- In a chat buffer, a magenta ▸ marks a message that mentions you, and a
  yellow ▸ marks the one that made the buffer unseen, telling the new
  messages from chat history before them. It is taken when you switch to
  the buffer or come back to it from another view or window.
- `/filter` filters the current view by pattern; the connection views
  also take a query with `/prefilter` (below).
- `/reload` and SIGUSR1 load new code and configuration and keep
  connections, scrollback and the line being typed; changed connection
  settings wait for `/reconnect`. `/reload FILE` switches to another
  configuration file, which later reloads keep reading.
- Page Up/Down, the arrows, and Home/End (all the way) scroll every
  list the same way; scrolling back pins it. Esc clears a view's scroll
  and filter. C-l redraws and lays the list out afresh from the top,
  newest at the bottom, so new lines finish the screen and then start
  again from the top.
- C-n/C-p and the function keys move through the views of
  `[ui] profile`; the function keys renumber when the current network
  changes, since views of features it lacks are left out. A network's
  view can be shown by name: `/cliconn@oftc`.
- The status bar's yellow tags say what alters the view from its default:
  its modes, scroll position and filter.
- The detail pane at the top shows one thing in full: click a log line
  marked ▸, a message in a buffer or the console, or a channel, nick or server name, or
  use `/who`, `/whois`, `/whowas`, `/stats`, `/trace`, `/etrace`,
  `/masktrace`, `/chantrace`, `/motd`, `/info`, `/version`, `/admin`, `/time`, `/serverhelp`, `/lusers`, `/privs`, `/scan`, `/modlist`, `/accept`, `/chaninfo`, `/nickinfo`, `/serverinfo`, `/quote` or `/eval`. It is as tall as its
  content, up to half the screen. The band under it has ✕ to close it
  at the left, ← to go back after a click inside it, its title, and at
  the right DISCARD, which
  also drops it from the log lines that hold it (with `[ui] theme =
  'classic'`, a rule with [CLOSE], ←BACK and [DISCARD]).
- While the pane is open, Esc closes it first (outside input modes), the
  paging keys and the wheel over it scroll it, and Left and Right scroll
  a wide one (`/quote` replies, `/eval` values, the WHO, STATS, trace,
  MOTD, INFO, HELP, LUSERS, PRIVS, SCAN and MODLIST tables, whose headers stay at the top as their rows scroll). C-s and `/filter` filter the channel, `/quote`, WHO,
  WHOWAS, STATS, trace, MOTD, INFO, HELP, LUSERS, PRIVS, SCAN, MODLIST and ACCEPT panes instead of the view. A `/quote` reply's
  `table` (of `table|raw`) shows it as those tables, a column per field, and `raw` goes
  back. Click a column's header in any of these tables to sort by it, again
  to reverse, and once more for the order received.
- `/accept` shows the nicks that may message you past +g, as the server
  last sent them, each with [x] to take it off; `/accept nick` and
  `/accept -nick` add and remove them, then show the list.
- M-p opens the formatting palette.
- `?` lists the keys that act where you are, in the detail pane: those of
  the pane it covers (←BACK returns to it), the view's, the global ones
  and typing's. While typing, where `?` is text, M-? does. The keys keep
  working while it is open, and C-s filters it.

Plugins are Lua files in `~/.config/snowcone/plugins/`, listed in
`[plugins] modules`. A plugin returns a function that receives an api.

```lua
-- ~/.config/snowcone/plugins/hello.lua
return function(api)
    api.state.count = api.state.count or 0     -- kept across reloads

    api.on('snote.connect', function(ev)        -- any event; see docs/EVENTS.md
        api.state.count = api.state.count + 1
    end)

    api.command('hello', '$g', function(ctx, who)
        api.send(ctx.net, 'PRIVMSG', who, 'hello!')
    end, 'Say hello', 'nick')                   -- help, and usage for /help

    api.view('hello', {
        render = function(ctx, win)
            win:waddstr(api.state.count .. ' connections seen\n')
        end,
    })
end
```

[docs/PLUGINS.md](docs/PLUGINS.md) covers the rest of the api: tasks,
timers, HTTP listeners, saved data and what happens on a reload. A plugin's
errors go to `/status` under its name; `/plugins` lists loaded plugins and
says which failed.

## Pre-filter

The connection views can be filtered with the `/prefilter <disjunct>` command.

Example: `/prefilter nick "glguy" and (host |\.com$|I or account "*")`

An address range matches the addresses in it, as TESTMASK and MASKTRACE
count them: `/prefilter ip 192.0.2.0/24 and not account "*"`. A range's
→cliconn in the netcount view sets one.

`ban` is the ban that disconnected a user, as the bans view keys it:
`/prefilter ban 'kline *@192.0.2.9'`. A ban's →cliexit in the detail
pane sets one.

To reset the filter use an empty `/prefilter`

```
disjunct := conjunct ('or' disjunct)*

conjunct := atom ('and' conjunct)*

atom     := '(' disjunct ')'
          | 'not' atom
          | field pattern
          | 'ip' address '/' prefix     # e.g. 192.0.2.0/24 or 2001:db8::/32

field    := 'account'                   # e.g. "acct", unknown is "*"
          | 'asn'                       # e.g. "1234"
          | 'class'                     # e.g. "users"
          | 'gecos'                     # e.g. "realname"
          | 'host'                      # e.g. "example.com"
          | 'ip'                        # e.g. "192.0.2.0"
          | 'mask'                      # e.g. "nick!user@host"
          | 'nick'                      # e.g. "nick"
          | 'org'                       # e.g. "SOME-CORP"
          | 'reason'                    # e.g. "Client Quit"
          | 'server'                    # e.g. "gold.libera.chat"
          | 'user'                      # e.g. "user", unknown is "?"

pattern  := '|' regular-expression '|'  # pcre regexp, without |; use or
          | '|' regular-expression '|I' # caseless pcre regexp
          | '"' literal string '"'      # exact match; \ escapes the next
          | "'" literal string "'"      # exact match; \ escapes the next

```
