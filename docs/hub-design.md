# hub design

`hub` is snowcone's Lua application: the solanum server-notice console with
its ban workflow, and a chat client, on any number of IRC networks at once,
in one process. This document describes how it is built and the rules that
keep it that way. It is for anyone changing hub, human or agent.

It holds the architecture and its rules. How a module does its part is in
the comment at the top of that module; this document names the module.

Related files:

- `docs/EVENTS.md`: every event topic and its payload.
- `hub/NOTES.md`: decisions and their reasons, and mistakes not to repeat.
- `docs/CONFIG.md`: the configuration file, for the people who write it.
- `docs/PLUGINS.md`: writing plugins.

## 1. Principles

These hold everywhere. A change that breaks one needs a decision recorded in
`hub/NOTES.md` first.

1. **Strict layers.** A module may require its own layer or lower ones,
   never higher (section 2). Tests enforce it.
2. **No globals.** `HUB` is the only global hub creates. Modules run in an
   environment that raises on any other assignment.
3. **State is data.** Everything that must survive a reload lives in
   `HUB.state` as plain tables: no closures, coroutines or method-bearing
   metatables. Native handles live in `HUB.resources`.
4. **Native callbacks are trampolines.** A callback handed to C++ carries a
   route name and plain values, and finds its code in the current
   generation when it runs.
5. **Reload never drops anything.** SIGUSR1 or `/reload` swap in new code and
   configuration and keep connections, scrollback, stores, the line being
   typed and the screen position. A reload that fails leaves the old code
   running.
6. **Rolling buffers, not scrolling.** Every view of a stream draws new lines
   over the oldest ones, above a moving divider, so lines stay put while
   they are read or clicked. Scrolling back pins the view.
7. **Features never draw.** Features update data and emit events; the UI
   decides what to show, beep or flash. Notify's backends are the one
   exception: a desktop notification is not drawing, and the bell and
   iTerm2 ones write their escape through `runtime/tty.lua`, which holds
   it while a child process has the terminal.
8. **Failures stay where they happen, and are reported in one place.** An
   error in a route, subscriber, handler, plugin or command goes through
   `log.error` to the status view with its origin, and the rest of the
   client carries on. Nothing keeps its own copy of an error to show.
9. **Everything below the UI runs headless.** The protocol and features run
   in snowcone without a UI, with a fake transport, so they are tested without
   a terminal or a network.
10. **Clean breaks over compatibility.** A change to the configuration format
    or the plugin API leaves no shims or aliases behind.

## 2. Layers

```
  7  app        generations, activation, quitting
  6  ui         terminal, views, the detail pane, input, key maps
  5  commands   running a command line; the client's own commands
  4  features   per-network features (snotice, topology, oper, admin, chat),
                queries, notify, and the plugin host
  3  net        connections, the protocol model and its handlers,
                registration, sending, server software differences,
                reading server notices
  2  runtime    generations' machinery: loader, state, events, routes,
                tasks, native handles, configuration, secrets, log, terminal;
                spell checking and the GeoIP databases
  1  lib        pure helpers with no state and no hub dependencies
     native     snowcone.*, ncurses, myopenssl, mybase64, mytoml, ...
```

- `lib` requires nothing else from hub and doesn't touch `HUB`.
- Only `ui` touches `ncurses`. Only `net` calls `snowcone.connect`. Only
  `runtime` calls `newtimer`, `dnslookup`, `execute`, `setmodule`,
  `catch_signals`, `stop_input`, `start_input`, `set_title`,
  `write_private`, `replace_file`, `start_httpd`, `myhunspell.open` and
  `mygeoip.open_db`; other layers use its wrappers, so every handle is
  tracked. Spell checking (`runtime/spell.lua`) and the GeoIP databases
  (`runtime/geoip.lua`) are services over such handles, in runtime with
  them: the commands and the UI both check spelling, and features look
  addresses up.
- A lower layer reaches upward only through a route name
  (`dispatch.route 'app.quit'`) or an event. Each route named below its
  layer is listed in the structure test, so a new one is a choice.
- A layer's part of `HUB.state` is its own to change; higher layers read
  it, such as `state.nets`. `state.ui` is `ui`'s alone. What a lower layer
  needs from the UI arrives as an argument, such as a command's `ctx`, or
  lives in the lower layer, such as terminal focus in `runtime/tty.lua`.
- A feature's directory and state are private to it. A feature requires
  another's modules, or reads its state, only when it needs that feature
  (`feature_requires`, section 6); notify, which follows chat's buffers,
  is the one other use. What any feature may use is `features/queries/`,
  which uses no feature, and the helpers at `features/*.lua`, which read
  no feature's state but topology's servers, while it runs, for Tab.
- `ui` has tiers, each requiring only its own or lower: drawing primitives,
  the theme, tables and the editor; `control` (view selection, input modes)
  and `talk` (the shown buffers); views, detail kinds, the status bar and
  the command line; the key map and its listing; `ui/init.lua`.

`tests/hub/test-structure.lua` checks every rule in this section.

## 3. Runtime

### Generations and the loader

`hub/init.lua` is a stub that loads `runtime/loader.lua` fresh and calls
`loader.reload`. (The client reports an error in the main file by leaving
curses mode, so nothing that can fail lives there.) Each reload builds a
**generation**: a fresh module cache in which `require 'hub.x.y'` resolves to
`x/y.lua` or `x/y/init.lua`; other names go to the real `require`, so
Penlight and native libraries load once.

`app.build` loads the configuration (section 4) and every module into the
new generation. Only when all of it succeeded does it become `HUB.current`;
`app.activate` then applies the configuration, starts the plugins
(section 7) and runs each module's `activate`. Any error before the swap
leaves the old generation current; a plugin that fails to start is only
logged.

### Module exports

`app.lua` lists the modules of a generation. A module may export:

| Export | Purpose |
| --- | --- |
| `init_state(S)` | Create its part of `HUB.state` if missing. Runs on every load, so it is idempotent and only adds. |
| `routes` | `[name] = function`, targets for trampolines and late calls. |
| `subscribe(sub)` | `sub.on(topic, fn)` on the generation's bus. |
| `commands` | Command records (below). |
| `views` | View records (section 8). |
| `check_config(cfg)` | Check and complete its part of a loaded configuration (section 4); raising fails the load. |
| `activate(first)` | Runs once the generation is current. |

Duplicate routes, commands or views fail the build.

A command is `{name, spec, usage, fn, help, scope, feature, group}`:
`spec` is for the parser and `usage` (`nick [count]`) for people;
`fn(ctx, ...)` gets a `hub.CommandContext`, which has `net` and whatever
ran the line adds (from the UI, the shown buffer as `target` and the
cliconn view's `filter`); `group` (default: the feature) places it in
`/help`. Optional fields serve the input line: `complete` gives Tab's
candidates for an argument (`lib/complete.lua` makes the usual ones,
`runtime/files.lua` a path's and `features/common.lua` a server's),
`shape` how a rest-of-line argument shows, and `exists` whether a word
names something there is. `app.lua`'s `add_command` describes each.
`commands/run.lua` runs a line for a given origin, so commands run
headless.

### The HUB root

`HUB` survives reloads. Its fields are declared, with their owners, as
`hub.Root` in `runtime/loader.lua`, and `HUB.state`'s as `hub.State` in
`runtime/state.lua`. The parts that shape the design:

| Field | Contents |
| --- | --- |
| `state` | All persistent data, each layer's part made by its `init_state`: `nets` (section 5), `features[name][net]`, `ui`, `config` (the active configuration), `config_edit`, the log, the consoles. |
| `resources` | Native handles by id: `{kind, owner, handle, finalizer}`. |
| `tasks` | Live tasks by id. |
| `current` | The generation: routes, bus, commands, views, configuration, module cache. Replaced by each reload. |
| `boot` | First-load options: ui, tick, strict, test transport, command line. |

The other fields are one module's bookkeeping: drawing, the terminal, task
ids, the plugins started, reload results, error counts, quitting and
shutting down. Each is used only in its owner's layer, which the
structure test checks for every field; other layers ask the owner
(`task.alive`, `resources.each`, `log.errors`, `dispatch.is_shut_down`,
`loader.last_reload`). `resources` and `tasks` are runtime's in the same
way.

### Routes, dispatch and drawing

Every native callback enters through `dispatch.enter(route, ...)`: the route
runs under `xpcall`, an error is logged as one line whose detail holds its
traceback (and re-raised only in the tests' strict mode), and the screen is
drawn if something called `dispatch.dirty()`. A callback that knows more is
coming calls `dispatch.defer_draw()`; the connection does that for every
line but the last of a read, so a burst of messages draws once. Reads draw
at most once every 100 ms (`runtime/pace.lua`): the last line of a read
that comes sooner holds its draw on a timer. Keys and timers draw at once.
The 1 Hz tick redraws every second, for the clocks and fading.

### Events

`bus.emit(topic, ev)` delivers synchronously, in subscription order, each
subscriber under `xpcall`, then wakes tasks waiting on the event. Topics are
`area.event`; events about a network carry `net`. `docs/EVENTS.md` lists
every topic, and a test checks that every literal topic emitted is listed.

### Resources, timers and tasks

- `resources.add(kind, owner, handle, finalizer)` keeps a handle reachable
  (a collected timer never fires) and closable. Shutdown closes them all.
- `timer.start(owner, ms, route, ...)` is a one-shot timer firing into a
  route; repeat by starting another. `httpd.start(owner, host, service,
  route, ...)` is an HTTP listener answering through a route the same way.
- `task.spawn(name, {net, owner}, fn, ...)` runs a coroutine that can
  `wait_irc(commands, timeout)`, `wait_reply`, `wait_event`, `sleep`,
  `dnslookup`, `execute` and `prompt`, and calls `t:send`, `t:log`,
  `t:emit`, `t:api`, `t:spawn` (a task of its own) and `t:cancel`.
  `t:request(commands, timeout, cmd, ...)` sends a command and iterates
  over its replies: the labeled reply when the network has
  `labeled-response`, else `wait_irc` steps.
- `task.alive(id)`, `task.find(name, net)` and `task.list()` say which
  tasks are live.
- A task scoped to a network is canceled when its connection ends; a task
  canceled while it runs ends at its next wait, and canceling emits
  `task.canceled`, which takes its prompt away.
- A task keeps running the code it started with across a reload; the
  contract between a suspended task and the current task module is the
  short list of record fields and resume values at the top of
  `runtime/task.lua`. Keep it stable.

### Time

- `clock.now()` is for durations (monotonic through `snowcone.monotime`).
  Compare by difference with `>=`. Times of day come from `os.date`.
- A message has two times: `timestamp`, our `clock.now()` at receipt, for
  everything we compute (fading, liveness, which connection it came on),
  and `time`, the `HH:MM:SS` it shows: the server's time tag when there is
  one, otherwise ours. The server's time is only displayed and sent back
  to it; it is never ordered or compared.

### Secrets

A secret is a string, `{file}`, `{command, arguments}` or `{prompt}`. It is
resolved inside a task when needed and never stored in state; the connect
task resolves registration's and automatic SASL's in the
`resolving_secrets` phase and keeps them until it ends. Files hub writes
for them, such as new private keys, are created with
`files.write_private`: readable only by the user, never over an existing
file.

### Log

`log.add(category, ...)` and `log.add_net(net, category, ...)` feed the
status view and the status bar. `log.add_detail` logs a line that reopens
a detail (section 8).

## 4. Configuration

### Principles

1. **One file, the user's.** The configuration is a TOML file the user
   writes. hub reads it and changes it only when asked to save (below).
   What changes while hub runs, such as a watch added with `/addwatch` or
   the nick given to `/nick`, is state, and reaches the file only when
   saved.
2. **Checked whole before anything changes.** A file is validated against
   `runtime/config_schema.lua`, then by each module's `check_config` for
   what only it knows (chat's hide rules, notify's backends), and applied
   only once all of it passes. A file that fails leaves the running
   configuration in place and says why.
3. **Only what works loads.** Unknown names (features, backends,
   profiles, ircds) are refused rather than ignored, and a feature without
   the features it needs (`feature_requires`, section 6) is an error, so
   every configuration that loads is one that works.
4. **The schema is the one description.** It holds every setting's type,
   default and one-line purpose. `docs/CONFIG.md` explains them for
   people, and tests keep the two agreeing on purposes and defaults.
5. **Applied at once, unless that would cut a connection.** A reload
   applies every change it can to the running client; what can only take
   effect on a new connection waits for one, and says so.
6. **Secrets stay where they are configured.** The configuration holds a
   secret's form, never its value (section 3).

### Loading

The file is the one last given to `/reload FILE`, else `--config=PATH`,
else `hub.toml` in the snowcone config directory, with `KEY.PATH=value`
overrides from the command line. A network's servers file is read with it,
and a bad one fails the load. `runtime/config.lua` loads it into plain
data, `HUB.state.config` once applied.

### Editing the file

`/set KEY.PATH value` and `/unset KEY.PATH` stage changes to the file in
`HUB.state.config_edit` (`runtime/config_edit.lua`), named as command-line
overrides name settings. Each is checked against the schema as it is
staged; the whole only when saved, so a setting that needs another can be
made in steps. `/config` shows the file with the changes applied in the
detail pane (`ui/details/config.lua`), where they can also be made by
clicking, and saves or discards them.

Everything that follows a KEY.PATH down the schema goes one key at a time
through `config_nav.descend`: loading overrides (`config.resolve`),
staging, Tab and the pane, so they agree on what is under what, a
setting with several forms going by the form its value takes. Where a
change can go is `config_edit.target`, which staging enforces and Tab
offers. Entries of a list are named as `lib/schema.lua`'s `entry_key`
says, in paths and in the load's errors alike.

Changes hold for the file and the text they were staged on: if the file
changes outside hub, or `/reload FILE` switches to another, they are
refused until discarded, since an entry's number could then mean another
entry.

Every write to the file goes through `config.save`, which replays an edit
on the file's parsed layout, checks the result as a reload would load it,
writes only one that passes (`snowcone.replace_file`: a new file renamed
over the old, so it is never left part written), and reloads. The layout (`lib/toml_layout.lua`
and `mytoml`) keeps the order, forms and comments the user wrote.
`/config save` and `/savewatches` are its callers.

### Reloading

A reload loads the new configuration as above, then applies it per
network:

| Change | Effect |
| --- | --- |
| New network | Added, and connected if `autoconnect`. |
| Removed network | QUIT, closed, record and feature state dropped. |
| `socket`, `layers`, `websocket`, `identity`, `registration`, `sasl` | Kept for the live connection, marked `restart_pending`; `/reconnect` applies them. |
| Anything else | Applies at once. |

## 5. Networks

`state.nets[id]` is one record per configured network; any number may be
connected at once. `net/manager.lua` owns the records and their
connections.

### Connections

- **Phases:** `idle`, `resolving_secrets`, `connecting`, `registering`,
  `connected`, `closing`; `target` is `connected`, `idle` or `removed`.
- **Attempts:** every connection attempt increments `attempt`, and its
  callbacks are bound to `(id, attempt)`. Events from an attempt that
  already ended are dropped.
- **Endings:** every ending has a kind (`hub.CloseReason`: `local`,
  `config`, `banned`, `timeout`, `stream`, `server`; a refused connection
  is `stream`) that decides what comes next, kept in `rec.closed` until a
  connection registers, so the views say why a network is down. A
  server's ERROR text becomes the reason.
- **Reconnecting:** exponential backoff with jitter within the network's
  `reconnect` range, reset after a session that lasted a minute.
  Configuration errors (bad secrets, no host, a nick or password the
  server can't take) stop retrying (`manager.give_up`). A ban (465)
  retries after the longest delay; the rest retry with backoff.
- **Liveness:** a PING once a minute (and after 30 s of silence) measures
  lag; 60 s of silence closes the connection, as does a connection not
  made in 60 s. All timeouts belong to Lua; the C++ side has none.
- **Shelved:** a network set aside, `shelved` on its record, is left out
  of the status bar (and its M-digit) unless it is current. It starts
  so without `autoconnect`; `manager.shelve` (`/shelve`) disconnects it
  and sets it, emitting `net.shelved` so the UI moves off it, and any
  `manager.connect` clears it. It lasts only as long as the process.
  Shelving is for a network you are done with: once it is idle its
  state is discarded (`net.discarded`): console, intent, backoff, the
  last close reason, buffers and every feature's state, so connecting
  again is like connecting from a fresh start. `/disconnect` keeps them
  for the next connection.

### Registration and intent

- **Registration** (`net/registration.lua`): `CAP LS 302`, PASS, NICK and
  USER go out together; SASL runs over the configured credentials in
  order until one succeeds; the welcome and the end of MOTD finish it. A
  nick that is taken or held gets a temporary one; a nick refused as
  erroneous, or a password refused (464), is a configuration error.
- **Intent** (`rec.intent`, `net/intent.lua`): what any connection should
  become, kept across connections and changed only by what we do: the
  wanted nick, the channels we are in with their keys, and our away
  message. Registration replays it after the end of MOTD: AWAY, then JOIN
  for those channels and then the configured `join` buffers. Our PART or
  KICK, or closing a channel's buffer, takes a channel out.
- **Nick recovery** (`net/reclaim.lua`; `net/nick.lua` says which nick is
  wanted): the configured nick, or the last given to `/nick` until the
  configured one changes. While we are registered on another nick, a task
  exists to take the wanted one back, and only then. Behind a bouncer, its
  other clients' nick changes are theirs and aren't undone.
- **MONITOR** (`net/monitor.lua`): the one sender of MONITOR. A nick is on
  the server's list while something has a reason to watch it (chat's
  private buffers, the nick being reclaimed), and leaves with its last
  reason, so those that watch don't know of one another.

### The protocol model

- **The model** (`rec.irc`, `net/irc.lua`): nick, modes, capabilities,
  ISUPPORT, channels and members, monitor list, batches, soju bouncer
  networks. Handlers (`net/handlers.lua`) update only the model and emit
  events; everything user-facing is a feature.
- **Case:** keys fold with the network's CASEMAPPING, and so does "is this
  our nick". Names kept to compare later, like the nick to reclaim, are
  kept as given and folded when compared; features' stores keyed by name
  refold when the server announces its CASEMAPPING (chat keeps the last
  one between connections).
- **Batches** are handled line by line as they arrive and emitted whole
  when they close. Replays (chat history) are the exception: they never
  change the connection's state and reach only the chat buffers, placed
  before what arrived on the current connection, in the server's order.
- **Server software:** a network's `ircd` (Solanum or OFTC hybrid) is read
  with `net/ircd.lua`. Each difference (numerics, notice formats,
  snomasks, MAP lines, WHOIS replies, CHALLENGE) is a table keyed by
  `ircd.of(net)`, or a branch, next to the code that uses it, in whichever
  layer that is; a new ircd is a new key in those tables.
- **Server notices** are recognized and parsed by `net/snote`. The
  connection records on each message, on every network and before tasks
  and features see it, whether it is one (`msg.snote`); what to do with
  them is the snotice feature's.
- **Operator status** fires `irc.oper` when we become an operator, from
  RPL_YOUREOPER or a user mode `o` (a bouncer session that is already
  opered); a user mode `-o` clears `irc.oper`.

### Sending

- `send.send(net, cmd, ...)` checks arguments, masks `{content, secret}`
  arguments in logs, and records every line, in or out, in the network's
  console.
- **Rate limit:** a network's `rate_limit` paces outgoing lines with a
  token bucket kept as a single time (`lib/ratelimit.lua`). A line that
  can't go yet waits in `rec.sendq`, in order, and a timer drains it. It
  is recorded and reported when queued, with `msg.delivery` showing
  whether its line has gone; the queue is dropped with the connection.
  `send.send_first` (PONG) goes ahead of the queue; `send.send_last`
  (QUIT) drops it and goes at once; the lag PING waits until it would go
  at once.

## 6. Features

A feature is enabled per network (`features` in its configuration; all by
default) and keeps per-network state in `state.features[name][net]`, created
on first use and dropped on `net.discarded`, when the network is shelved
or removed. Feature commands carry `feature`
and only run, and only show, for networks that have it.

A feature that needs another on the same network to do its job says so in
`config_schema.feature_requires`, and configuration refuses a network that
enables it alone. A feature that only does more with another (snotice gives
every server a load row when topology maps them) doesn't require it; it
works either way, checking `manager.enabled` where it must. Add a
requirement when a feature's results would be unreachable or wrong without
the other, or when it is meant only for those who have it, not to save a
check.

| Feature | Requires | What it does |
| --- | --- | --- |
| snotice | | From server notices, keeps recent connections, exits, bans, new channels, per-second load trackers, address-range counts and watches; emits `snote` and `snote.<name>`, and `notify.alert` on a watch's hit, which the UI answers with the watch's beep or flash. |
| topology | snotice | Populations from MAP, links and upstream from LINKS, versions, uptimes, user shedding, DNS rotations. Asks for MAP and LINKS at registration, on becoming an operator and on netsplits and netjoins. |
| oper | snotice | Libera ban masks; staging a K-Line with a TESTMASK count, or an unkline, undline, unxline or unresv; sending it only on confirmation; operator commands, among them the bans as typed (unkline, D-Lines, X-Lines, RESVs) and wallops. |
| admin | oper | Running the servers: Solanum's modules, CONNECT, SQUIT, REHASH, DIE, RESTART, and Solanum's GRANT, DEHELPER and SHEDDING. For operators with these privileges. On OFTC hybrid, hub refuses those it lacks. |
| chat | | Buffers per network and target, routing (private messages from nicks without a buffer to the inbox until one opens; WALLOPS and broadcasts to the sender's buffer; our own lines never mentions or unseen), mentions, hide rules, typing notices, chat history, MONITOR for private buffers, paced CTCP replies, quiets, bans and kicks with Libera channel ban masks. |

These are always loaded, not per network:

| Module | What it does |
| --- | --- |
| queries | WHO, WHOIS, WHOWAS, STATS, TRACE, ETRACE, MASKTRACE, CHANTRACE, LIST and the other listings on every network, each shown in the detail pane, among them ACCEPT's list, which `/accept` shows again after each change it makes; and the lookups features make for themselves: a user for a ban, TESTMASK counts, the organization of an address. |
| notify | While the terminal is unfocused, a desktop or terminal notification of a mention, one per buffer until it is seen. |
| plugins | Not a feature but the plugin host, at this layer so that plugins see what features see: loads plugins into each generation (section 7). |

Features send only queries on their own (MAP, LINKS, TESTMASK, CHATHISTORY,
MONITOR, WHO, WHOIS, WHOWAS, CTCP replies) and typing notices. Anything
with an effect (bans, joins, messages, server administration) goes out only
from a user action.

## 7. Plugins

A plugin is a Lua file in the plugins directory, listed in
`[plugins] modules`, that returns `function(api)`. The api is documented in
`docs/PLUGINS.md` and at the top of `features/plugins/init.lua`: events,
commands, views, persistent `api.state`, sending, logging, tasks, timers and
HTTP listeners.

Plugins start once their generation is current, into that generation, so
they reload with the client; a newer generation closes their resources and
tasks before starting its own plugins, and their callbacks fire only into
their own generation. A plugin's errors, from any of its callbacks
(handlers, commands, views, timers, tasks, HTTP handlers), go through
`log.error` with its name. Its views and detail kinds fail like built-in
ones (section 8), reported under their `origin`, which names it.

## 8. User interface

### Views

A view is a record:

| Field | Purpose |
| --- | --- |
| `id`, `title` | Its name and heading. |
| `scope` | `net` for a view of the current network. |
| `render(ctx, win)` | Draws it. |
| `keys` | Optional key map, a list of bindings ([Input](#input)). |
| `keypress(ctx, key)` | Optional, for keys a list can't name; asked after `keys`, true when it took the key. |
| `status(ctx, win)` | Optional status bar fragments: data, such as loads. |
| `modes(ctx)` | Optional tags of what alters it from its default, each a string or `{tag, value}`. |
| `terminal_title(ctx)` | Optional; what it shows, for the terminal's title. Default: `title`. |
| `reset(vs)` | Optional; clears what else it keeps when its scroll and filter are cleared. |
| `names()` | Optional; the nicks it shows, which Tab offers too, with the channels' names and the talk target's, while connected. |
| `document` | Drawn whole into a pad and paged, rather than a stream. A row it marks with `ctx.keep_heading(win, row)` (the cursor's without `row`), a table's heading or a section's from `fields.heading`, which returns its row, is kept on the top row while the rows under it scroll, as a detail kind's `pinned` row. |
| `wide` | A document whose rows don't wrap: drawn across the pad's width and scrolled sideways with ← and →, its kept heading too, as a wide detail kind. |
| `command` | False for no command of its name; every other built-in view gets one. A plugin's view gets none, and opens with `api.show_view`. |
| `feature` | The feature it belongs to. |

A view module returns a view or a list of them, and may bring `commands`
and a `subscribe(sub)` for the events it follows; `ui/init.lua` lists the
modules once. Views read feature state and call feature functions; they
don't send IRC or change stores themselves.

- **Networks:** one network is current; net-scoped views and commands use
  it, and a command names another after its name (`/quote@network`).
  Choosing another network unscrolls the net-scoped views.
- **Features:** a view with a `feature` behaves as if absent on a network
  without it: it leaves the rotation, its command is refused like any
  feature command, and the UI moves off it when the current network or a
  reload takes the feature away.
- **Profiles:** `[ui] profile` (`dashboard`, `chat` or `all`) chooses the
  view rotation. The schema's list and `ui/control.lua`'s rotations are
  kept in step by a test.
- **Scopes:** three pages show three scopes of state: `/client` the
  client, `/session` a network across its connections, `/networks` the
  overview. `/client` shows counts, never sizes.
- **Streams** draw with `draw.draw_rotation` (principle 6), which records
  the page size and scroll limit, so every stream scrolls the same way. A
  scrolled view pins the number of the newest entry and counts its scroll
  in the entries it shows, so new entries don't move it. When too few
  shown entries are left behind the pin to fill the screen, it shows the
  oldest page instead.
- **Filters:** every view, and a detail kind with `filter`, takes a
  pattern filter: PCRE2 when rex_pcre2 is installed, Lua patterns
  otherwise. The connection views also take a structured query
  (`/prefilter`).

### The detail pane

One pane for the client shows one thing in full above the view.
`state.ui.detail` is `{kind, net, data}`, and doubles as the kind's view
state, so it holds the scroll and the kind's own fields; `detail_back` is
the stack ←BACK returns through. `ui/details/init.lua` lists the kinds and
draws the pane's frame around them.

A kind is a record:

| Field | Purpose |
| --- | --- |
| `kind` | Its name. |
| `render(ctx, win)` | Draws the content, wrapped like a document. |
| `rows(ctx)` | In place of `render`, for content that can be long: returns the count of rows and `draw(win, i)`, which draws row `i` at the cursor, and optionally `pinned(i)`, which gives a function drawing the row to keep above row `i` once scrolled (a table's header), or nil. Only the rows shown are drawn. |
| `title(detail)`, `modes(detail)` | Optional, for the rule. |
| `keys`, `keypress(ctx, key)` | Optional, as a view's; they come before the view's. |
| `filter` | It takes the filter while shown, and reads it with `control.filter(ctx.id)`. |
| `wide` | Its rows don't wrap; it scrolls sideways across the pad's width. |
| `events` | Optional map from a topic to `fn(ev)` returning the detail's `net` and `data`; the pane opens the kind on that event. |
| `awaits(detail, kind, net, data)` | Optional: whether a detail of another kind opening by its event follows this one, shown, so ← comes back (the nick pane's [whois] reply). |
| `subscribe(sub)` | Optional: subscribes to more events, as the nick pane follows a nick's changes. |

Everything a kind draws from a server, a plugin or a file is scrubbed, or
drawn with `irc_formatting`.

**A view or the pane.** A view is a place: what a network or the client
has all the time, kept up to date whether or not anyone is looking (a
stream, a store's counts, a page about a scope). There is one of each, per
network when it is net-scoped; the user goes there by its command or the
rotation and comes back to it as they left it. The pane shows a thing, one
the user asked for, over the view they were in, which stays in sight below
it. A thing is one of:

- **An answer** to something sent: a WHO, a WHOIS, a listing, a /quote's
  reply. It is what the server said then, logged as one line in /status
  that reopens it, until [DISCARD] drops it.
- **One item in full**, from a view or an answer: a message, an error, a
  channel. It may be live, but it is about that one item.
- **A tool** for the line being typed, the view under it or the client:
  the buffers to jump to and the formatting palette, which close once
  used, and the configuration file with its staged changes.
- **Something private**, opened with `dispatch.open_detail` and held only
  by the pane (below).

To choose:

- What exists before anyone asks is a view; what comes of asking (a
  command sent, a click on an item) is a thing in the pane.
- What there is one of, per network or for the client, is a view; what
  there can be many of, one each time it is asked for, goes in the pane,
  and the log holds the rest.
- A view's command only shows it. A command that asks the server
  something shows the answer in the pane; it doesn't fill a view.
- Something the user works with alongside a view (a reply to read while
  typing, a message beside its buffer) goes in the pane, so the view stays
  in sight.
- The pane never holds the only copy of a stream: what keeps coming is a
  view's.

**Events or `dispatch.open_detail`.** A feature never opens the pane. It
logs one line with the detail (`log.add_detail`), which reopens it, and
emits an event the UI answers by opening it when the user asked for the
thing. Plugins hear these events. Anything private opens with
`dispatch.open_detail` instead, which no subscriber hears, and is held only
by the pane: never logged, never in an event, gone once the pane shows
something else.

Code below the UI opens things only through `dispatch.show_view` and
`dispatch.open_detail`. They do nothing without a UI and raise an error for
an unknown view or kind. A plugin has them as `api.show_view` and
`api.open_detail`, and adds kinds of its own with `api.detail`, into
`details.kinds`, which is the generation's, so they end with it. A plugin's
kinds don't open on `events`, which are read when the generation is built;
a plugin subscribes and calls `api.open_detail` instead.

### Drawing

`ctx` is what a view or detail kind draws with: `vs`, its persistent state
(scroll, filter, its own fields); `net`, the current network (the detail's
for a kind); `id`; the size (`rows`, `cols`); and the mouse regions,
rebuilt every frame (`ui/clicks.lua`). A status function also gets
`ctx.fragment(win)`, which starts each fragment it adds.

**Controls** show what they do by how they look; `ui/clicks.lua` describes
each:

- A button that sets a mode or runs an action is a chip (`add_chip`), on a
  color of its role (neutral, accent, ok, warn or danger).
- The choices of one setting are one control (`add_segments`), with the
  one in effect lit.
- A button that goes somewhere else is plain with an arrow
  (`add_button`): `→console`, `←BACK`.
- What folds rows under it is a disclosure (`add_disclosure`), ▸ or ▾.
- A control that can't act now is disabled: drawn muted in its place,
  taking no click, so a view's controls keep their places and stay to be
  found. Only those that belong to content (DISCARD, a staged K-Line, an
  entry's [x]) come and go.

**Cells.** A column's text is cut and padded by characters: `draw.cell`,
or `draw.pad_from` after text drawn in pieces or as a button. A byte
count, as `%-16.16s` gives, splits a character `scrub` drew (`␛`) or a
nick's, and pads it short.

**Failures.** A view or kind that fails to draw (`render`, `status`,
`modes`, `title`) is disabled until the next reload, and reported once to
the status view. A stand-in takes its record's place in `current.views` or
`details.kinds`, drawing a line that says it failed, so nothing else needs
to know and a reload brings the real one back. Input is only reported, a
`keypress` or a click: it doesn't fail again by itself, and can fail for a
reason that passes. Strict mode raises, so a test can't miss a failure.

**Status bar.** Fragments are divided by one separator,
`statusbar.separator`, a glyph chosen by `[ui] separators`
(`ui/theme.lua`). With `[ui] theme` modern, on 256 colors or more, the bar
is a band of one background from end to end, and a fragment without a
color of its own is on it: the band is the bar window's base color
(`draw.set_base`), which the color setters and IRC formatting keep as the
background. A view's `status` shows data; its `modes` shows only what
alters it from its default. The bar adds the scroll position and the
filter every view has, in the same fragment as the modes, shown only when
one is on.

**Terminal title.** After each frame, `ui/termtitle.lua` sets the
terminal's window title, and its icon name, which some terminals show on
the tab: `!` or `+` for unseen chat on any network, as the status bar marks
them, then `snowcone`, the current network and what the view shows (its
`terminal_title`, else its title). The marker comes first so a tab that
cuts the title short keeps it. `runtime/tty.lua` writes it only when it
changes, and again after a child process or a stop (^Z) has had the
terminal; while a child has it, the title waits. The native side saves the
titles it found when it takes the terminal and restores them when it gives
the terminal back.

### Input

The input modes are command, filter (live, per view or for the detail
pane), talk, and password. A prompt from a task has its own editor, so a
half-typed command survives and secrets stay out of history.

History is kept per input mode (`control.input_histories`): commands have
one and the talk modes share another, so Up never brings a command back
to be said, nor a chat line to be run; filter and password modes have
none. Enter adds the line it acts on. Down on the line being typed keeps
it, all its lines, as the newest in history without sending it, and
empties the line. A recalled line is changed in place of the history
line, which never changes. C-r searches the mode's history back as the
query is typed, as readline's does: a query without capitals matches
either case, each line found is shown recalled, Enter takes it to change
or send, Esc goes back to the line as it was, and any other key takes it
and acts.

Talk and command modes take several lines, from a paste or M-Enter:
Enter sends the first, and the rest wait, counted beside the mode, which
stays on until none are left. Empty lines are never sent, and a paste
drops blank ones. Only the cursor's line is drawn with its formatting;
the others show as typed, each line break a reversed `␤`. C-a and C-e
move within the cursor's line and then on to the next one over; C-u and
C-k kill what they move over. Talk settings (a STATUSMSG prefix, a
whisper, a reply) last until the last line goes. A yank into a filter or
password line turns line breaks into spaces.

**Keys.** A key goes to the input mode (a character into the line, then
`keymap.input`), the detail pane's kind, the view, and last
`keymap.global`; the first to take it ends its way. Each of these is a key
map (`lib/bindings.lua`): a list of bindings `{key, help, run}`, `key` one
key name or a list of them, `label` optional for how a listing shows a
range, and `when(ctx)` optional, to pass the key on while it returns
false. A binding without `run` only describes, with its `label` and
`help`, the keys a view's or kind's `keypress` takes, for those no list
can name (the jump pane's labels). A key is bound once per map; a map is
checked when a plugin adds it, and the built-in ones by a test. `?`, or
M-? while typing, lists the maps that act now in the detail pane
(`ui/key_listing.lua`), which takes no keys, so all of them still
work.

A line in talk mode that is too long for the server to relay whole shows a
`|` where it would be cut, and beside the mode the bytes the first line,
the one Enter sends, is over. Enter leaves it in the input line, unsent:
nothing splits a line. The limit
counts what the server adds, `:nick!user@host`: our user@host as a message
of ours last showed it, or the longest allowed until one has.

## 9. Native API

hub relies on these parts of the `snowcone` table (see `client/`):

| Function | Contract |
| --- | --- |
| `connect(host, port, layers, cb)` | Handle with `send` and `close`; `cb` gets `PROGRESS` (`start`, text; `done`, text, info) for each layer, `CON`, then `MSG` (message, flush), then `END`. Bad layers raise. Dropping the handle doesn't end the session. |
| `newtimer()` | `start(ms, fn)`, `cancel()`; a collected timer never fires. |
| `dnslookup(name, fn)` | `fn(err)` or `fn(nil, addr...)`. Returns a handle whose `cancel()` keeps `fn` from running; dropping the handle doesn't cancel. |
| `execute(cmd, args, fn, opts?)` | `fn(code, stdout, stderr)` or `fn(nil, err)`. Options: `input` (without it the child has the terminal), `group` (own process group, needs `input`), `max_output` (per stream, 16 MiB default; past it the child is killed). Returns a handle whose `cancel()` kills the child (or its group) and keeps `fn` from running; dropping the handle doesn't cancel. |
| `time()`, `monotime()` | Wall clock (seconds, nanoseconds); monotonic seconds. |
| `setmodule(fn)` | The single entry for keyboard, paste, mouse, focus, resize, signals and print. A key arrives as `on_key(name)`: one character is itself (`'a'`, `'é'`), any other key a name with its modifiers first, `M-C-S-` (`'enter'`, `'C-a'`, `'M-backspace'`, `'C-up'`, `'f1'`, `'S-f1'`; [PLUGINS.md](PLUGINS.md) lists them). The terminal gaining or losing focus arrives as `on_focus(focused)`. A bracketed paste arrives whole as `on_paste(text)`, raw (escape sequences intact); one over 64 KiB is discarded and arrives as `on_paste(nil, size)`. A left click arrives as `on_mouse(y, x, shifted)` and a turn of the wheel as `on_wheel(y, x, delta)`, 1 up and -1 down. |
| `start_ui()` | Takes over the terminal (ncurses, bracketed paste, keyboard input, signal handling, the window title and icon name, saved to restore at exit) and defines `ncurses`, `tty_width` and `tty_height`. Without it a program has no terminal and `print` writes to stdout; tests never call it. One-way; does nothing on a reload. hub's `init.lua` calls it when run as the program. |
| `catch_signals(on)` | SIGINT, SIGTERM and SIGHUP arrive as `on_signal(name)`; otherwise the terminal is restored and the default action taken. `shutdown()` restores the terminal and the defaults for good, so a ^C then ends a process that fails to exit. ^Z (SIGTSTP) is handled natively: the terminal is restored, the process group stops, and SIGCONT redraws through `on_resize`. |
| `write_private(path, content)` | Creates a file only its owner can read and write; an existing file is left alone and is an error. Returns true, or nil and a message. |
| `replace_file(path, content)` | Makes a file hold content, all or nothing: a synced new file in the same directory, renamed over the old. A symlink is followed and stays. An existing file must be writable, so a read-only one stays as it is; its mode, and its owner and group where allowed, carry over. Returns true, or nil and a message. |
| `set_title(text)` | Sets the terminal's window title and icon name (OSC 0) while the client has the terminal; nothing without a UI or while a child has it. |
| `start_httpd`, `parse_irc`, `parse_irc_tags`, `irccase`, `pton`, `shutdown`, `raise`, `isalnum`, `stop_input`, `start_input` | As documented in `client/`. |

Optional libraries (`mystringprep`, `mygeoip`, `mmdb`, `rex_pcre2`) are detected,
never assumed.

## 10. Testing

All tests run in snowcone without a UI, from CTest, with `luacheck` over
`hub/`. The Lua Language Server checks the types (below).

- `tests/hub/lib.lua`: assertions, `T.boot`/`T.reload` (headless, strict,
  with an empty configuration unless given one), asynchronous cases with
  `T.sleep`, and a watchdog that fails a run when a case doesn't finish in
  time, naming it.
  Every case runs, and the run fails at the end if any did; each starts
  from a fresh HUB, the previous case's tasks canceled and resources
  closed. `T.cleanup` undoes what a case changed, pass or fail.
  `T.wait_until` waits on a condition for what a test doesn't control (a
  child process, a lookup); a test never sleeps for a fixed time to let
  something happen.
- One path boots and registers a network: `T.network` makes its
  configuration (every feature off), `T.boot_networks` boots it on the
  fake transport, and `T.register` registers it, returning what the
  client sent. `T.boot_registered` does all three for one network, test,
  with every feature on unless given; a test file's own `boot` wraps it,
  adding only what that file needs. Registration is scripted by hand only
  where it is what's tested. `T.stop_clock` stops `clock.now` and returns
  a function that moves it on. `netlib.lua` and `viewlib.lua` hold the
  helpers the network and UI tests share.
- `T.command(text, net, target)` runs a command line headless, through
  `commands/run.lua`, on a named network and buffer.
- `fake_transport.lua` stands in for `snowcone.connect`; tests play the
  server line by line.
- `fake_ncurses.lua` lets the whole UI load and draw, so `test-views.lua`
  renders every view after replaying real traffic, and the UI's tests
  drive keys through the native entry point. It has exactly the real
  module's names and raises an error for any other; `tests-terminal`
  checks the two match.
- `tests-terminal` runs the client on a pseudo-terminal, keeping the screen
  with libvterm: it types bytes and checks the key, paste, mouse and resize
  callbacks the scripts in `tests/terminal/` report, calls every ncurses
  binding, checks what is drawn (attributes, colors, wide characters,
  redraws on resize, stop_input), runs hub itself through its command
  line, and checks the terminal is restored however the client ends. It is
  built only when libvterm is found.
- Golden replay: `fixtures/snotes-live.log` (captured from a live network,
  anonymized by `tests/hub/tools/anonymize-snotes.lua`) and
  `snotes-synthetic.log`, replayed through the snotice feature and checked
  against `*.expected.lua`, which `tests/hub/tools/expect-snotes.lua`
  writes from the reference parser in `tests/hub/tools/parse_snote.lua`.
  Fixtures never contain personal data.
- `test-structure.lua` enforces layering, native API ownership and the
  event catalog; `test-config.lua` keeps the schema and `docs/CONFIG.md`
  agreeing.
- Two tools measure the tests themselves. `tests/hub/tools/coverage.sh`
  runs them all under luacov and lists each module's line coverage, worst
  first. `tests/hub/tools/mutate.lua FILE...` comments out each line of the
  modules named, in turn, and lists those no test notices: what they do is
  unchecked, or unobservable. Coverage counts what runs; the mutation
  score, what is checked.

### Type checks

`scripts/luals-check.sh` runs the Lua Language Server's checks over the
whole repository, which it takes as the workspace (a directory checked
alone loses `hub/types.lua` and the modules it requires), and exits nonzero
when it finds anything; the repository checks clean. It uses `$LUALS`, else
`lua-language-server` on `PATH`, else the newest VS Code Lua extension's
server. `.luarc.json` at the root is the configuration for it and for an
editor: Lua 5.4, modules found from the root (`hub.net.irc` is
`hub/net/irc.lua`), `out/` left out, and `T.require` read as `require`, so
a test's modules have their types.

- `hub/types.lua` declares the native globals (`snowcone`, `ncurses`, the
  `my*` libraries) for the checks; nothing loads it. A native function or
  field the Lua code uses is declared there.
- Annotations follow the code: a warning is answered with an annotation
  (`---@type`, `---@cast`, a narrower `---@param`) or a
  `---@diagnostic disable-next-line` naming the check, never by reshaping
  code for the checker.
- A test file whose cases index what they expect to be there starts with
  `---@diagnostic disable: need-check-nil`, as a nil fails the test anyway.
  Tests replacing a module's function, such as `clock.now`, mark the line
  `duplicate-set-field`.

## 11. Direction

Work that the design leaves room for:

- **Bouncer networks as hub networks:** soju BOUNCER BIND, with a network
  record pointing at its parent connection.
- **A table-driven notice parser,** checked against the golden fixtures.
- **Paging back through chat history** with CHATHISTORY BEFORE when a
  buffer is scrolled to its start.
- **State across restarts** (buffers, watches) by saving `HUB.state`
  parts on quit. Plugins already have it, by hand: `api.save` and
  `api.load`.
