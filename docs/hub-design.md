# hub design

`hub` is snowcone's Lua application: the solanum server-notice console with
its ban workflow, and a chat client, on any number of IRC networks at once,
in one process. This document describes how it is built and the rules that keep it
that way. It is for anyone changing hub, human or agent.

Related files:

- `docs/EVENTS.md` — every event topic and its payload.
- `hub/NOTES.md` — decisions and their reasons, and mistakes not to repeat.
- `docs/CONFIG.md` — the configuration file.
- `docs/PLUGINS.md` — writing plugins.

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
   iTerm2 ones write their escape to the terminal themselves.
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
  4  features   per-network features (snotice, topology, oper, chat),
                queries, notify, and the plugin host
  3  net        connections, the protocol model and its handlers,
                registration, sending, server software differences,
                reading server notices
  2  runtime    generations' machinery: loader, state, events, routes,
                tasks, native handles, configuration, secrets, log, terminal
  1  lib        pure helpers with no state and no hub dependencies
     native     snowcone.*, ncurses, myopenssl, mybase64, mytoml, ...
```

- `lib` requires nothing else from hub and doesn't touch `HUB`.
- Only `ui` touches `ncurses`. Only `net` calls `snowcone.connect`. Only
  `runtime` calls `newtimer`, `dnslookup`, `execute`, `setmodule`,
  `catch_signals`, `stop_input`, `start_input`, `set_title`,
  `write_private` and `myhunspell.open`; other
  layers use its wrappers, so every handle is tracked.
- A lower layer reaches upward only through a route name
  (`dispatch.route 'app.quit'`) or an event.
- A layer's part of `HUB.state` is its own to change; higher layers read
  it, such as `state.nets`. `state.ui` is `ui`'s alone.
  What a lower layer needs from the UI arrives as an argument, such as a
  command's `ctx`, or lives in the lower layer, such as terminal focus in
  `runtime/tty.lua`.
- A feature's directory is private to it. A feature requires another's
  modules only when it needs that feature (`feature_requires`, section 5);
  notify, which follows chat's buffers, is the one other use. What any
  feature may use is `features/queries/`, which uses no feature, and the
  helpers at `features/*.lua`.
- `ui` has tiers, each requiring only its own or lower: drawing primitives,
  the theme, tables and the editor; `control` (view selection, input modes) and
  `talk` (the shown buffers);
  views, detail kinds, the status bar and the command line; the key map;
  `ui/init.lua`.

`tests/hub/test-structure.lua` checks every rule in this section.

## 3. Runtime

### Generations and the loader

`hub/init.lua` is a stub that loads `runtime/loader.lua` fresh and calls
`loader.reload`. (The client reports an error in the main file by leaving
curses mode, so nothing that can fail lives there.) Each reload builds a
**generation**: a fresh module cache in which `require 'hub.x.y'` resolves to
`x/y.lua` or `x/y/init.lua`; other names go to the real `require`, so
Penlight and native libraries load once.

`app.build` loads configuration and every module into the new
generation. Only when all of it succeeded does it become `HUB.current`;
`app.activate` then applies configuration, starts the plugins (section 6)
and runs each module's `activate`. Any error before the swap leaves the
old generation current; a plugin that fails to start is only logged.

A module may export:

| Export | Purpose |
| --- | --- |
| `init_state(S)` | Create its part of `HUB.state` if missing. Runs on every load, so it is idempotent and only adds. |
| `routes` | `[name] = function`, targets for trampolines and late calls. |
| `subscribe(sub)` | `sub.on(topic, fn)` on the generation's bus. |
| `commands` | `{name, spec, usage, fn, help, scope, feature, group, complete, shape, exists}` entries: `spec` is for the parser, `usage` (`nick [count]`) for people; `fn(ctx, ...)` gets a `hub.CommandContext`, `net` plus what whoever ran the line adds (from the UI: `target`, the shown buffer, and `filter`, the cliconn view's); `group` (default: the feature) places it in `/help`; `complete(ctx, before, seed)`, optional, gives Tab's candidates for an argument, or nil for channels and nicks (`features/common.lua` makes the usual ones: `one_of`, `default_first`, `server_at`, `complete_nothing`), and a feature's command maker takes it after `fn`; `shape(ctx, rest, slot, before)`, optional, gives the words and placeholders of a spec's rest of the line as the input line shows them; `exists(ctx, i, word)`, optional, says whether a word names something there is. `commands/run.lua` runs a line for a given origin, so commands run headless. |
| `views` | View records (section 7). |
| `check_config(cfg)` | Check and complete its part of a loaded configuration, before anything changes; raising fails the load. For what only the module knows, such as chat's hide rules; the schema has the rest. |
| `activate(first)` | Runs once the generation is current. |

Duplicate routes, commands or views fail the build.

### The HUB root

| Field | Survives reload | Contents |
| --- | --- | --- |
| `state` | yes | All persistent data (below). |
| `resources` | yes | Native handles by id: `{kind, owner, handle, finalizer}`. |
| `tasks` | yes | Live tasks by id. |
| `current` | replaced | The generation: routes, bus, commands, views, config, module cache. |
| `config_file` | yes | The configuration file last given to `/reload`. |
| `boot` | yes | First-load options (ui, tick, strict, test transport...). |
| `generation` | yes | Count of successful loads. |
| `last_reload` | yes | Time and result of the last load, for `/client`. |
| `errors` | yes | Error counts, total and by origin, for `/client`. |
| `dirty`, `defer_draw` | yes | A draw is due; the current callback holds it back. |
| `drawn_at`, `draw_timer` | yes | When the screen was last drawn; the timer of a draw held back (`runtime/pace.lua`). |
| `entry_installed` | yes | The `setmodule` entry is in place. |
| `tty_suspended` | yes | How many children hold the terminal. |
| `tty_unfocused` | yes | The terminal said it lost focus (`runtime/tty.lua`). |
| `tty_title` | yes | The window title last written (`runtime/tty.lua`). |
| `task_next_id` | yes | Last task id given out. |
| `plugins_started` | yes | Plugin names to stop before the next generation starts its own. |
| `quitting`, `shut_down` | yes | Quitting has begun; shutdown has run. |

`HUB.state` holds `config` (the active configuration), `nets` (section 4),
`features[name][net]` (per-network feature state), `ui` (view states, input,
current network), `log`, `log_last` (the last log line, until dismissed),
`console_all`, `spell` (the open dictionary) and `clock`.

### Routes, dispatch and drawing

Every native callback enters through `dispatch.enter(route, ...)`: the route
runs under `xpcall`, an error is logged as one line whose detail holds its
traceback (and re-raised
only in the tests' strict mode), and the screen is drawn if something called
`dispatch.dirty()`. A callback that knows more is coming calls
`dispatch.defer_draw()`; the connection does that for every line but the
last of a read, so a burst of messages draws once. Reads draw at most once
every 100 ms (`runtime/pace.lua`): the last line of a read that comes
sooner holds its draw on a timer. Keys and timers draw at once. The 1 Hz
tick redraws every second, for the clocks and fading.

### Events

`bus.emit(topic, ev)` delivers synchronously, in subscription order, each
subscriber under `xpcall`, then wakes tasks waiting on the event. Topics are
`area.event`; events about a network carry `net`. `docs/EVENTS.md` lists
every topic, and a test checks that every literal topic emitted is listed.

### Resources, timers and tasks

- `resources.add(kind, owner, handle, finalizer)` keeps a handle reachable
  (a collected timer never fires) and closable. Shutdown closes them all.
- `timer.start(owner, ms, route, ...)` is a one-shot timer firing into a
  route; repeat by starting another.
- `task.spawn(name, {net, owner}, fn, ...)` runs a coroutine that can
  `wait_irc(commands, timeout)`, `wait_reply`, `wait_event`, `sleep`,
  `dnslookup`, `execute` and `prompt`, and calls `t:send`, `t:log`,
  `t:emit`, `t:api`, `t:spawn` (a task of its own) and `t:cancel`.
  `t:request(commands, timeout, cmd, ...)` sends a command and iterates
  over its replies: the labeled reply when the network has
  `labeled-response`, else `wait_irc` steps.
  A task scoped to a network is canceled when its connection ends; a
  task canceled while it runs ends at its next wait, and canceling emits
  `task.canceled`, which takes its prompt away.
  A task keeps running the code it started with across a reload; the
  contract between a suspended task and the current task module is the
  short list of record fields and resume values at the top of
  `runtime/task.lua`. Keep it stable.

### Clock, configuration, secrets, log

- `clock.now()` is for durations (monotonic through `snowcone.monotime`).
  Compare by difference with `>=`. Times of day come from `os.date`.
- A message has two times: `timestamp`, our `clock.now()` at receipt, for
  everything we compute (fading, liveness, which connection it came on),
  and `time`, the `HH:MM:SS` it shows: the server's time tag when there is
  one, otherwise ours. The server's time is only displayed and sent back
  to it; it is never ordered or compared.
- Configuration: a TOML file — the one last given to `/reload`, else
  `--config=PATH`, else `hub.toml` in the snowcone config directory — with `KEY.PATH=value` overrides; validated
  against `runtime/config_schema.lua`, then by each module's
  `check_config`.
- Secrets — a string, `{file}`, `{command, arguments}` or `{prompt}` — are
  resolved inside tasks when needed and never stored in state; the
  connect task resolves registration's and automatic SASL's with the
  layers' (`resolving_secrets`) and keeps them until it ends. Files
  hub writes for them, such as new private keys, are created with
  `files.write_private`: readable only by the user, never over an
  existing file.
- `log.add(category, ...)` and `log.add_net(net, category, ...)` feed the
  status view and the status bar.

## 4. Networks

`state.nets[id]` is one record per configured network; any number may be
connected at once.

- **Phases:** `idle`, `resolving_secrets`, `connecting`, `registering`,
  `connected`, `closing`; `target` is `connected`, `idle` or `removed`.
- **Shelved:** a network set aside, `shelved` on its record, is left out of
  the status bar (and its Meta-digit) unless it is current. It starts so
  without `autoconnect`; `manager.shelve` (`/shelve`) disconnects it and
  sets it, emitting `net.shelved` so the UI moves off it, and any
  `manager.connect` clears it. It lasts only as long as the process.
- **Attempts:** every connection attempt increments `attempt`, and its
  callbacks are bound to `(id, attempt)`. Events from an attempt that already
  ended are dropped.
- **Reconnecting:** exponential backoff with jitter within the network's
  `reconnect` range, reset after a session that lasted a minute. Errors in
  configuration (bad secrets, no host, a nick or password the server can't
  take) stop retrying (`manager.give_up`); refused connections retry.
  Every ending has a kind (`hub.CloseReason`: `local`, `config`, `banned`,
  `timeout`, `stream`, `server`; a refused connection is `stream`) that
  decides what comes next,
  and is kept in `rec.closed` until a connection registers, so the views
  say why a network is down. A ban (465) retries after the longest delay.
- **Liveness:** a PING once a minute (and after 30 s of silence) measures
  lag; 60 s of silence closes the connection. All timeouts belong to Lua;
  the C++ side has none.
- **Registration:** `CAP LS 302`, PASS, NICK and USER go out together; SASL
  runs over the configured credentials in order until one succeeds; the
  welcome and the end of MOTD finish it. The wanted nick is the
  configured one, or the last given to `/nick` (until the configured nick
  changes). A nick that is taken or held gets a temporary one, and the
  wanted nick is reclaimed (below); a nick refused as erroneous, or a
  password refused (464), is a configuration error. A server's ERROR
  text becomes the reason the connection ended.
- **Nick recovery** (`net/reclaim.lua`; `net/nick.lua` says which nick is
  wanted): while we are registered on a
  nick other than the wanted one, a task exists to take it back, and
  only then. It starts when registration ends on another nick (a
  temporary one, or the one a bouncer welcomes us on), when a `/nick` is
  refused for now, and when the server changes our nick without our
  asking (services, or a collision); it ends when we have the nick or
  want another. Nicks are compared as the server takes them, cut to
  NICKLEN, so a long nick the server shortens is the one wanted. Behind
  a bouncer (soju or ZNC, by the capabilities it offers) its other
  clients share the session, so the nick it welcomes us on is kept, and
  a nick change we didn't ask for is theirs: it isn't undone, and it
  ends a reclaim under way. The nick comes free by MONITOR, by its
  holder quitting or changing nick where we see it, or by a server
  notice. A refusal that holds for a while is tried again later: 437 and
  435 after a delay that doubles on the connection, 438 after the wait
  the server names, sending nothing meanwhile.
- **MONITOR** (`net/monitor.lua`): the one sender of MONITOR. A nick is
  on the server's list while something has a reason to watch it (chat's
  private buffers, the nick being reclaimed), and leaves with its last
  reason, so those that watch don't know of one another. Reasons last
  for the connection; each asks again once registered. A nick whose
  last reason goes before the server answers its MONITOR + is taken off
  on the answer, and one refused for a full list is asked for again when
  another leaves. Only nicks asked for here are followed.
- **Intent** (`rec.intent`, `net/intent.lua`): what any connection should
  become, kept across connections and changed only by what we do: the
  wanted nick, the channels we are in with their keys, and our away
  message. Registration replays it after the end of MOTD: AWAY, then
  JOIN for those channels and then the configured `join` buffers. Our PART or
  KICK, or closing a channel's buffer, takes a channel out.
- **Protocol model** (`rec.irc`): nick, modes, capabilities, ISUPPORT,
  channels and members, monitor list, batches, soju bouncer networks.
  Keys fold with the network's
  CASEMAPPING, and so does "is this our nick". Names kept to compare
  later, like the nick to reclaim, are kept as given and folded when
  compared; features' stores keyed by name refold when the server
  announces its CASEMAPPING (chat keeps the last one between connections).
- **Batches** are handled line by line as they arrive and emitted whole
  when they close. Replays (chat history) are the exception: they never
  change the connection's state and reach only the chat buffers, placed
  before what arrived on the current connection, in the server's order.
  Handlers update only the model and emit events; everything user-facing
  is a feature.
- **Server software:** a network's `ircd` (Solanum or OFTC hybrid) is read
  with `net/ircd.lua`. Each difference — numerics, notice formats, snomasks,
  MAP lines, WHOIS replies, CHALLENGE — is a table keyed by
  `ircd.of(net)`, or a branch, next to the code that uses it, in whichever
  layer that is; a new ircd is a new key in those tables.
- **Server notices** are recognized and parsed by `net/snote`. The
  connection records on each message, on every network and before tasks
  and features see it, whether it is one (`msg.snote`); what to do with
  them is the snotice feature's.
- **Operator status** fires `irc.oper` when we become an operator, from
  RPL_YOUREOPER or a user mode `o` (a bouncer session that is already
  opered); a user mode `-o` clears `irc.oper`.
- **Sending** goes through `send.send(net, cmd, ...)`: arguments are checked,
  `{content, secret}` arguments are masked in logs, and every line, in or
  out, is recorded in the network's console and the all-networks console.
- **Rate limit:** a network's `rate_limit` paces outgoing lines with a
  token bucket kept as a single time (`lib/ratelimit.lua`). A line that
  can't go yet waits in `rec.sendq`, in order, and a timer drains it. It is
  recorded and reported when queued, with `msg.delivery` showing whether
  its line has gone; the queue is dropped with the connection.
  `send.send_first` (PONG) goes ahead of the queue; `send.send_last` (QUIT)
  drops it and goes at once; the lag PING waits until it would go at once.

## 5. Features

A feature is enabled per network (`features` in its configuration; all by
default) and keeps per-network state in `state.features[name][net]`, created
on first use and dropped on `net.removed`. Feature commands carry `feature`
and only run, and only show, for networks that have it.

A feature that needs another on the same network to do its job says so in
`config_schema.feature_requires`, and configuration refuses a network that
enables it alone, so every combination that loads is one that works. A
feature that only does more with another (snotice gives every server a
load row when topology maps them) doesn't require it; it works either way,
checking `common.enabled` where it must. Add a requirement when a
feature's results would be unreachable or wrong without the other, not to
save a check.

| Feature | What it does |
| --- | --- |
| snotice | From server notices, keeps recent connections, exits, bans, new channels, per-second load trackers, address-range counts and watches; emits `snote` and `snote.<name>`. |
| topology | Populations from MAP, links and upstream from LINKS, versions, uptimes, user shedding, DNS rotations. Asks for MAP and LINKS at registration, on becoming an operator and on netsplits and netjoins. |
| oper | Libera ban masks; staging a K-Line, unkline or undline with a TESTMASK count; sending it only on confirmation; operator commands, among them the bans as typed (unkline, D-Lines, X-Lines, RESVs) and wallops. |
| chat | Buffers per network and target, routing (WALLOPS and broadcasts to the sender's buffer; our own lines never mentions or unseen), mentions, hide rules, typing notices, chat history, MONITOR for private buffers, paced CTCP replies, quiets, bans and kicks with Libera channel ban masks. |
| queries | WHO, WHOIS, WHOWAS, STATS, TRACE, ETRACE, MASKTRACE, CHANTRACE and LIST on every network, each shown in the detail pane; and the lookups features make for themselves: a user for a ban, TESTMASK counts, the organization of an address (always loaded; not per network). |
| notify | Desktop or terminal notifications of mentions while the terminal is unfocused (always loaded; not per network). |
| plugins | Not a feature but the plugin host, at this layer so that plugins see what features see: loads plugins into each generation (section 6). Always loaded. |

Features send only queries on their own (MAP, LINKS, TESTMASK, CHATHISTORY,
MONITOR, WHO, WHOIS, WHOWAS, CTCP replies) and typing notices. Anything
with an effect — bans, joins, messages — goes out only from a user action.

## 6. Plugins

A plugin is a Lua file in the plugins directory, listed in
`[plugins] modules`, that returns `function(api)`. The api is documented in
`docs/PLUGINS.md` and at the top of `features/plugins/init.lua`: events, commands,
views, persistent `api.state`, sending, logging, tasks, timers and HTTP
listeners. Plugins start once their generation is current, into that
generation, so they reload with the client; a newer generation closes their
resources and tasks before starting its own plugins, and their callbacks
fire only into their own generation. A plugin's errors, from any of its
callbacks (handlers, commands, views, timers, tasks, HTTP handlers), go
through `log.error` with its name. Its views and detail kinds fail like
built-in ones (section 7), reported under their `origin`, which names it.

## 7. User interface

### Views

A view is a record:

| Field | Purpose |
| --- | --- |
| `id`, `title` | Its name and heading. |
| `scope` | `net` for a view of the current network. |
| `render(ctx, win)` | Draws it. |
| `keypress(ctx, key)` | Optional; true when it took the key. |
| `status(ctx, win)` | Optional status bar fragments: data, such as loads. |
| `modes(ctx)` | Optional tags of what alters it from its default, each a string or `{tag, value}`. |
| `terminal_title(ctx)` | Optional; what it shows, for the terminal's title. Default: `title`. |
| `reset(vs)` | Optional; clears what else it keeps when its scroll and filter are cleared. |
| `document` | Drawn whole into a pad and paged, rather than a stream. |
| `command` | False for no command of its name; every other built-in view gets one. A plugin's view gets none, and opens with `api.show_view`. |
| `feature` | The feature it belongs to. |

A view module returns a view or a list of them, and may bring `commands`
and a `subscribe(sub)` for the events it follows; `ui/init.lua` lists the
modules once. A view with a `feature` behaves as if absent on a network
without it: it leaves the rotation, its command is refused like any
feature command, and the UI moves off it when the current network or a
reload takes the feature away.

Views read feature state and call feature functions; they don't send IRC
or change stores themselves.

### ctx

`ctx` is what a view or detail kind draws with: `vs`, its persistent
state (scroll, filter, its own fields); `net`, the current network (the
detail's for a kind); `id`; the size (`rows`, `cols`); and
`add_chip`/`add_segments`/`add_button`/`add_click`, mouse regions
rebuilt every frame (`ui/clicks.lua`). A button that sets a mode or runs
an action is a chip, `add_chip(win, label, action, role)`: the label on a
color of its role (neutral, accent, ok, warn or danger) with the modern
theme, or `[label]` in reverse video with the classic, two columns wider
than the label either way. A chip or segment that can't act now is
disabled: drawn muted in its place, taking no click, so a view's
controls keep their places and stay to be found; only those that belong
to content (DISCARD, a staged K-Line, an entry's [x]) come and go.
Between two chips side by side goes `chip_gap(win)`: a space, or none
between rounded caps, which part them. The choices of one setting are a
single control, `add_segments`, with the one in effect lit: `[summary|message|raw]`
with the classic theme. A button that goes somewhere else is plain with
an arrow, `add_button(win, '→console', action, true)`, `←BACK`. A status
function also gets `ctx.fragment(win)`, which starts each fragment it
adds.

### The detail pane

One pane for the client shows one thing in full above the view.
`state.ui.detail` is `{kind, net, data}`, and doubles as the kind's view
state, so it holds the scroll and the kind's own fields; `detail_back` is
the stack ←BACK returns through. `ui/details/init.lua` lists the kinds
and draws the pane's frame around them.

A kind is a record:

| Field | Purpose |
| --- | --- |
| `kind` | Its name. |
| `render(ctx, win)` | Draws the content, wrapped like a document. |
| `rows(ctx)` | In place of `render`, for content that can be long: returns the count of rows and `draw(win, i)`, which draws row `i` at the cursor, and optionally `pinned(i)`, which gives a function drawing the row to keep above row `i` once scrolled (a table's header), or nil. Only the rows shown are drawn. |
| `title(detail)`, `modes(detail)` | Optional, for the rule. |
| `keypress(ctx, key)` | Optional; comes before the view's. |
| `filter` | It takes the filter while shown, and reads it with `control.filter(ctx.id)`. |
| `wide` | Its rows don't wrap; it scrolls sideways across the pad's width. |
| `events` | Optional map from a topic to `fn(ev)` returning the detail's `net` and `data`; the pane opens the kind on that event. |
| `commands` | `{name, spec, usage, fn, help, scope, feature, group, complete, shape, exists}` entries: `spec` is for the parser, `usage` (`nick [count]`) for people; `fn(ctx, ...)` gets a `hub.CommandContext`, `net` plus what whoever ran the line adds (from the UI: `target`, the shown buffer, and `filter`, the cliconn view's); `group` (default: the feature) places it in `/help`; `complete(ctx, before, seed)`, optional, gives Tab's candidates for an argument, or nil for channels and nicks (`features/common.lua` makes the usual ones: `one_of`, `default_first`, `server_at`, `complete_nothing`), and a feature's command maker takes it after `fn`; `shape(ctx, rest, slot, before)`, optional, gives the words and placeholders of a spec's rest of the line as the input line shows them; `exists(ctx, i, word)`, optional, says whether a word names something there is. `commands/run.lua` runs a line for a given origin, so commands run headless. |
| `views` | View records (section 7). |
| `check_config(cfg)` | Check and complete its part of a loaded configuration, before anything changes; raising fails the load. For what only the module knows, such as chat's hide rules; the schema has the rest. |
| `activate(first)` | Runs once the generation is current. |

Duplicate routes, commands or views fail the build.

### The HUB root

| Field | Survives reload | Contents |
| --- | --- | --- |
| `state` | yes | All persistent data (below). |
| `resources` | yes | Native handles by id: `{kind, owner, handle, finalizer}`. |
| `tasks` | yes | Live tasks by id. |
| `current` | replaced | The generation: routes, bus, commands, views, config, module cache. |
| `config_file` | yes | The configuration file last given to `/reload`. |
| `boot` | yes | First-load options (ui, tick, strict, test transport...). |
| `generation` | yes | Count of successful loads. |
| `last_reload` | yes | Time and result of the last load, for `/client`. |
| `errors` | yes | Error counts, total and by origin, for `/client`. |
| `dirty`, `defer_draw` | yes | A draw is due; the current callback holds it back. |
| `drawn_at`, `draw_timer` | yes | When the screen was last drawn; the timer of a draw held back (`runtime/pace.lua`). |
| `entry_installed` | yes | The `setmodule` entry is in place. |
| `tty_suspended` | yes | How many children hold the terminal. |
| `tty_unfocused` | yes | The terminal said it lost focus (`runtime/tty.lua`). |
| `tty_title` | yes | The window title last written (`runtime/tty.lua`). |
| `task_next_id` | yes | Last task id given out. |
| `plugins_started` | yes | Plugin names to stop before the next generation starts its own. |
| `quitting`, `shut_down` | yes | Quitting has begun; shutdown has run. |

`HUB.state` holds `config` (the active configuration), `nets` (section 4),
`features[name][net]` (per-network feature state), `ui` (view states, input,
current network), `log`, `log_last` (the last log line, until dismissed),
`console_all`, `spell` (the open dictionary) and `clock`.

### Routes, dispatch and drawing

Every native callback enters through `dispatch.enter(route, ...)`: the route
runs under `xpcall`, an error is logged as one line whose detail holds its
traceback (and re-raised
only in the tests' strict mode), and the screen is drawn if something called
`dispatch.dirty()`. A callback that knows more is coming calls
`dispatch.defer_draw()`; the connection does that for every line but the
last of a read, so a burst of messages draws once. Reads draw at most once
every 100 ms (`runtime/pace.lua`): the last line of a read that comes
sooner holds its draw on a timer. Keys and timers draw at once. The 1 Hz
tick redraws every second, for the clocks and fading.

### Events

`bus.emit(topic, ev)` delivers synchronously, in subscription order, each
subscriber under `xpcall`, then wakes tasks waiting on the event. Topics are
`area.event`; events about a network carry `net`. `docs/EVENTS.md` lists
every topic, and a test checks that every literal topic emitted is listed.

### Resources, timers and tasks

- `resources.add(kind, owner, handle, finalizer)` keeps a handle reachable
  (a collected timer never fires) and closable. Shutdown closes them all.
- `timer.start(owner, ms, route, ...)` is a one-shot timer firing into a
  route; repeat by starting another.
- `task.spawn(name, {net, owner}, fn, ...)` runs a coroutine that can
  `wait_irc(commands, timeout)`, `wait_reply`, `wait_event`, `sleep`,
  `dnslookup`, `execute` and `prompt`, and calls `t:send`, `t:log`,
  `t:emit`, `t:api`, `t:spawn` (a task of its own) and `t:cancel`.
  `t:request(commands, timeout, cmd, ...)` sends a command and iterates
  over its replies: the labeled reply when the network has
  `labeled-response`, else `wait_irc` steps.
  A task scoped to a network is canceled when its connection ends; a
  task canceled while it runs ends at its next wait, and canceling emits
  `task.canceled`, which takes its prompt away.
  A task keeps running the code it started with across a reload; the
  contract between a suspended task and the current task module is the
  short list of record fields and resume values at the top of
  `runtime/task.lua`. Keep it stable.

### Clock, configuration, secrets, log

- `clock.now()` is for durations (monotonic through `snowcone.monotime`).
  Compare by difference with `>=`. Times of day come from `os.date`.
- A message has two times: `timestamp`, our `clock.now()` at receipt, for
  everything we compute (fading, liveness, which connection it came on),
  and `time`, the `HH:MM:SS` it shows: the server's time tag when there is
  one, otherwise ours. The server's time is only displayed and sent back
  to it; it is never ordered or compared.
- Configuration: a TOML file — the one last given to `/reload`, else
  `--config=PATH`, else `hub.toml` in the snowcone config directory — with `KEY.PATH=value` overrides; validated
  against `runtime/config_schema.lua`, then by each module's
  `check_config`.
- Secrets — a string, `{file}`, `{command, arguments}` or `{prompt}` — are
  resolved inside tasks when needed and never stored in state; the
  connect task resolves registration's and automatic SASL's with the
  layers' (`resolving_secrets`) and keeps them until it ends. Files
  hub writes for them, such as new private keys, are created with
  `files.write_private`: readable only by the user, never over an
  existing file.
- `log.add(category, ...)` and `log.add_net(net, category, ...)` feed the
  status view and the status bar.

## 4. Networks

`state.nets[id]` is one record per configured network; any number may be
connected at once.

- **Phases:** `idle`, `resolving_secrets`, `connecting`, `registering`,
  `connected`, `closing`; `target` is `connected`, `idle` or `removed`.
- **Shelved:** a network set aside, `shelved` on its record, is left out of
  the status bar (and its Meta-digit) unless it is current. It starts so
  without `autoconnect`; `manager.shelve` (`/shelve`) disconnects it and
  sets it, emitting `net.shelved` so the UI moves off it, and any
  `manager.connect` clears it. It lasts only as long as the process.
- **Attempts:** every connection attempt increments `attempt`, and its
  callbacks are bound to `(id, attempt)`. Events from an attempt that already
  ended are dropped.
- **Reconnecting:** exponential backoff with jitter within the network's
  `reconnect` range, reset after a session that lasted a minute. Errors in
  configuration (bad secrets, no host, a nick or password the server can't
  take) stop retrying (`manager.give_up`); refused connections retry.
  Every ending has a kind (`hub.CloseReason`: `local`, `config`, `banned`,
  `timeout`, `stream`, `server`; a refused connection is `stream`) that
  decides what comes next,
  and is kept in `rec.closed` until a connection registers, so the views
  say why a network is down. A ban (465) retries after the longest delay.
- **Liveness:** a PING once a minute (and after 30 s of silence) measures
  lag; 60 s of silence closes the connection. All timeouts belong to Lua;
  the C++ side has none.
- **Registration:** `CAP LS 302`, PASS, NICK and USER go out together; SASL
  runs over the configured credentials in order until one succeeds; the
  welcome and the end of MOTD finish it. The wanted nick is the
  configured one, or the last given to `/nick` (until the configured nick
  changes). A nick that is taken or held gets a temporary one, and the
  wanted nick is reclaimed (below); a nick refused as erroneous, or a
  password refused (464), is a configuration error. A server's ERROR
  text becomes the reason the connection ended.
- **Nick recovery** (`net/reclaim.lua`; `net/nick.lua` says which nick is
  wanted): while we are registered on a
  nick other than the wanted one, a task exists to take it back, and
  only then. It starts when registration ends on another nick (a
  temporary one, or the one a bouncer welcomes us on), when a `/nick` is
  refused for now, and when the server changes our nick without our
  asking (services, or a collision); it ends when we have the nick or
  want another. Nicks are compared as the server takes them, cut to
  NICKLEN, so a long nick the server shortens is the one wanted. Behind
  a bouncer (soju or ZNC, by the capabilities it offers) its other
  clients share the session, so the nick it welcomes us on is kept, and
  a nick change we didn't ask for is theirs: it isn't undone, and it
  ends a reclaim under way. The nick comes free by MONITOR, by its
  holder quitting or changing nick where we see it, or by a server
  notice. A refusal that holds for a while is tried again later: 437 and
  435 after a delay that doubles on the connection, 438 after the wait
  the server names, sending nothing meanwhile.
- **MONITOR** (`net/monitor.lua`): the one sender of MONITOR. A nick is
  on the server's list while something has a reason to watch it (chat's
  private buffers, the nick being reclaimed), and leaves with its last
  reason, so those that watch don't know of one another. Reasons last
  for the connection; each asks again once registered. A nick whose
  last reason goes before the server answers its MONITOR + is taken off
  on the answer, and one refused for a full list is asked for again when
  another leaves. Only nicks asked for here are followed.
- **Intent** (`rec.intent`, `net/intent.lua`): what any connection should
  become, kept across connections and changed only by what we do: the
  wanted nick, the channels we are in with their keys, and our away
  message. Registration replays it after the end of MOTD: AWAY, then
  JOIN for those channels and then the configured `join` buffers. Our PART or
  KICK, or closing a channel's buffer, takes a channel out.
- **Protocol model** (`rec.irc`): nick, modes, capabilities, ISUPPORT,
  channels and members, monitor list, batches, soju bouncer networks.
  Keys fold with the network's
  CASEMAPPING, and so does "is this our nick". Names kept to compare
  later, like the nick to reclaim, are kept as given and folded when
  compared; features' stores keyed by name refold when the server
  announces its CASEMAPPING (chat keeps the last one between connections).
- **Batches** are handled line by line as they arrive and emitted whole
  when they close. Replays (chat history) are the exception: they never
  change the connection's state and reach only the chat buffers, placed
  before what arrived on the current connection, in the server's order.
  Handlers update only the model and emit events; everything user-facing
  is a feature.
- **Server software:** a network's `ircd` (Solanum or OFTC hybrid) is read
  with `net/ircd.lua`. Each difference — numerics, notice formats, snomasks,
  MAP lines, WHOIS replies, CHALLENGE — is a table keyed by
  `ircd.of(net)`, or a branch, next to the code that uses it, in whichever
  layer that is; a new ircd is a new key in those tables.
- **Server notices** are recognized and parsed by `net/snote`. The
  connection records on each message, on every network and before tasks
  and features see it, whether it is one (`msg.snote`); what to do with
  them is the snotice feature's.
- **Operator status** fires `irc.oper` when we become an operator, from
  RPL_YOUREOPER or a user mode `o` (a bouncer session that is already
  opered); a user mode `-o` clears `irc.oper`.
- **Sending** goes through `send.send(net, cmd, ...)`: arguments are checked,
  `{content, secret}` arguments are masked in logs, and every line, in or
  out, is recorded in the network's console and the all-networks console.
- **Rate limit:** a network's `rate_limit` paces outgoing lines with a
  token bucket kept as a single time (`lib/ratelimit.lua`). A line that
  can't go yet waits in `rec.sendq`, in order, and a timer drains it. It is
  recorded and reported when queued, with `msg.delivery` showing whether
  its line has gone; the queue is dropped with the connection.
  `send.send_first` (PONG) goes ahead of the queue; `send.send_last` (QUIT)
  drops it and goes at once; the lag PING waits until it would go at once.

## 5. Features

A feature is enabled per network (`features` in its configuration; all by
default) and keeps per-network state in `state.features[name][net]`, created
on first use and dropped on `net.removed`. Feature commands carry `feature`
and only run, and only show, for networks that have it.

A feature that needs another on the same network to do its job says so in
`config_schema.feature_requires`, and configuration refuses a network that
enables it alone, so every combination that loads is one that works. A
feature that only does more with another (snotice gives every server a
load row when topology maps them) doesn't require it; it works either way,
checking `common.enabled` where it must. Add a requirement when a
feature's results would be unreachable or wrong without the other, not to
save a check.

| Feature | What it does |
| --- | --- |
| snotice | From server notices, keeps recent connections, exits, bans, new channels, per-second load trackers, address-range counts and watches; emits `snote` and `snote.<name>`. |
| topology | Populations from MAP, links and upstream from LINKS, versions, uptimes, user shedding, DNS rotations. Asks for MAP and LINKS at registration, on becoming an operator and on netsplits and netjoins. |
| oper | Libera ban masks; staging a K-Line, unkline or undline with a TESTMASK count; sending it only on confirmation; operator commands, among them the bans as typed (unkline, D-Lines, X-Lines, RESVs) and wallops. |
| chat | Buffers per network and target, routing (WALLOPS and broadcasts to the sender's buffer; our own lines never mentions or unseen), mentions, hide rules, typing notices, chat history, MONITOR for private buffers, paced CTCP replies, quiets, bans and kicks with Libera channel ban masks. |
| queries | WHO, WHOIS, WHOWAS, STATS, TRACE, ETRACE, MASKTRACE, CHANTRACE and LIST on every network, each shown in the detail pane; and the lookups features make for themselves: a user for a ban, TESTMASK counts, the organization of an address (always loaded; not per network). |
| notify | Desktop or terminal notifications of mentions while the terminal is unfocused (always loaded; not per network). |
| plugins | Not a feature but the plugin host, at this layer so that plugins see what features see: loads plugins into each generation (section 6). Always loaded. |

Features send only queries on their own (MAP, LINKS, TESTMASK, CHATHISTORY,
MONITOR, WHO, WHOIS, WHOWAS, CTCP replies) and typing notices. Anything
with an effect — bans, joins, messages — goes out only from a user action.

## 6. Plugins

A plugin is a Lua file in the plugins directory, listed in
`[plugins] modules`, that returns `function(api)`. The api is documented in
`docs/PLUGINS.md` and at the top of `features/plugins/init.lua`: events, commands,
views, persistent `api.state`, sending, logging, tasks, timers and HTTP
listeners. Plugins start once their generation is current, into that
generation, so they reload with the client; a newer generation closes their
resources and tasks before starting its own plugins, and their callbacks
fire only into their own generation. A plugin's errors, from any of its
callbacks (handlers, commands, views, timers, tasks, HTTP handlers), go
through `log.error` with its name. Its views and detail kinds fail like
built-in ones (section 7), reported under their `origin`, which names it.

## 7. User interface

### Views

A view is a record:

| Field | Purpose |
| --- | --- |
| `id`, `title` | Its name and heading. |
| `scope` | `net` for a view of the current network. |
| `render(ctx, win)` | Draws it. |
| `keypress(ctx, key)` | Optional; true when it took the key. |
| `status(ctx, win)` | Optional status bar fragments: data, such as loads. |
| `modes(ctx)` | Optional tags of what alters it from its default, each a string or `{tag, value}`. |
| `terminal_title(ctx)` | Optional; what it shows, for the terminal's title. Default: `title`. |
| `reset(vs)` | Optional; clears what else it keeps when its scroll and filter are cleared. |
| `document` | Drawn whole into a pad and paged, rather than a stream. |
| `command` | False for no command of its name; every other built-in view gets one. A plugin's view gets none, and opens with `api.show_view`. |
| `feature` | The feature it belongs to. |

A view module returns a view or a list of them, and may bring `commands`
and a `subscribe(sub)` for the events it follows; `ui/init.lua` lists the
modules once. A view with a `feature` behaves as if absent on a network
without it: it leaves the rotation, its command is refused like any
feature command, and the UI moves off it when the current network or a
reload takes the feature away.

Views read feature state and call feature functions; they don't send IRC
or change stores themselves.

### ctx

`ctx` is what a view or detail kind draws with: `vs`, its persistent
state (scroll, filter, its own fields); `net`, the current network (the
detail's for a kind); `id`; the size (`rows`, `cols`); and
`add_chip`/`add_segments`/`add_button`/`add_click`, mouse regions
rebuilt every frame (`ui/clicks.lua`). A button that sets a mode or runs
an action is a chip, `add_chip(win, label, action, role)`: the label on a
color of its role (neutral, accent, ok, warn or danger) with the modern
theme, or `[label]` in reverse video with the classic, two columns wider
than the label either way. A chip or segment that can't act now is
disabled: drawn muted in its place, taking no click, so a view's
controls keep their places and stay to be found; only those that belong
to content (DISCARD, a staged K-Line, an entry's [x]) come and go.
Between two chips side by side goes `chip_gap(win)`: a space, or none
between rounded caps, which part them. The choices of one setting are a
single control, `add_segments`, with the one in effect lit: `[summary|message|raw]`
with the classic theme. A button that goes somewhere else is plain with
an arrow, `add_button(win, '→console', action, true)`, `←BACK`. A status
function also gets `ctx.fragment(win)`, which starts each fragment it
adds.

### The detail pane

One pane for the client shows one thing in full above the view.
`state.ui.detail` is `{kind, net, data}`, and doubles as the kind's view
state, so it holds the scroll and the kind's own fields; `detail_back` is
the stack ←BACK returns through. `ui/details/init.lua` lists the kinds
and draws the pane's frame around them.

A kind is a record:

| Field | Purpose |
| --- | --- |
| `kind` | Its name. |
| `render(ctx, win)` | Draws the content, wrapped like a document. |
| `rows(ctx)` | In place of `render`, for content that can be long: returns the count of rows and `draw(win, i)`, which draws row `i` at the cursor, and optionally `pinned(i)`, which gives a function drawing the row to keep above row `i` once scrolled (a table's header), or nil. Only the rows shown are drawn. |
| `title(detail)`, `modes(detail)` | Optional, for the rule. |
| `keypress(ctx, key)` | Optional; comes before the view's. |
| `filter` | It takes the filter while shown, and reads it with `control.filter(ctx.id)`. |
| `wide` | Its rows don't wrap; it scrolls sideways across the pad's width. |
| `events` | Optional map from a topic to `fn(ev)` returning the detail's `net` and `data`; the pane opens the kind on that event. |
| `awaits(detail, kind, net, data)` | Optional: whether a detail of another kind opening by its event follows this one, shown, so ← comes back (the nick pane's [whois] reply). |
| `subscribe(sub)` | Optional: subscribes to more events, as the nick pane follows a nick's changes. |

Everything a kind draws from a server, a plugin or a file is scrubbed,
or drawn with `irc_formatting`.

**Events or `dispatch.open_detail`.** A feature never opens the pane. It
logs one line with the detail (`log.add_detail`), which reopens it, and
emits an event the UI answers by opening it when the user asked for the
thing. Plugins hear these events. Anything private opens with
`dispatch.open_detail` instead, which no subscriber hears, and is held
only by the pane: never logged, never in an event, gone once the pane
shows something else.

Code below the UI opens things only through `dispatch.show_view` and
`dispatch.open_detail`. They do nothing without a UI and raise an error
for an unknown view or kind. A plugin has them as `api.show_view` and
`api.open_detail`, and adds kinds of its own with `api.detail`, into
`details.kinds`, which is the generation's, so they end with it. A
plugin's kinds don't open on `events`, which are read when the generation
is built; a plugin subscribes and calls `api.open_detail` instead.

### A view or the detail pane

A view is a place: what a network or the client has all the time, kept
up to date whether or not anyone is looking — a stream, a store's
counts, a page about a scope. There is one of each, per network when it
is net-scoped; the user goes there by its command or the rotation and
comes back to it as they left it.

The pane shows a thing: one the user asked for, over the view they were
in, which stays in sight below it. A thing is one of:

- **An answer** to something sent: a WHO, a WHOIS, a listing, a /quote's
  reply. It is what the server said then, logged as one line in /status
  that reopens it, until [DISCARD] drops it.
- **One item in full**, from a view or an answer: a message, an error, a
  channel. It may be live, but it is about that one item.
- **A tool** for the line being typed or the view under it: the buffers
  to jump to, the formatting palette. It closes once used.
- **Something private**, opened with `dispatch.open_detail` and held
  only by the pane (below).

To choose:

- What exists before anyone asks is a view; what comes of asking — a
  command sent, a click on an item — is a thing in the pane.
- What there is one of, per network or for the client, is a view; what
  there can be many of, one each time it is asked for, goes in the pane,
  and the log holds the rest.
- A view's command only shows it. A command that asks the server
  something shows the answer in the pane; it doesn't fill a view.
- Something the user works with alongside a view (a reply to read while
  typing, a message beside its buffer) goes in the pane, so the view
  stays in sight.
- The pane never holds the only copy of a stream: what keeps coming is a
  view's.

**Failures.** A view or kind that fails to draw (`render`, `status`,
`modes`, `title`) is disabled until the next reload, and reported once to
the status view. A stand-in takes its record's place in `current.views` or
`details.kinds`, drawing a line that says it failed, so nothing else needs
to know and a reload brings the real one back. Input is only reported, a
`keypress` or a click: it doesn't fail again by itself, and can fail for a
reason that passes. Strict mode raises, so a test can't miss a failure.

### Streams

Streams draw with `draw.draw_rotation` (principle 6), which records the
page size and scroll limit, so every stream scrolls the same way. A
scrolled view pins the number of the newest entry and counts its scroll
in the entries it shows, so neither new entries nor a filter move it.
Choosing another network unscrolls the net-scoped views.

### Networks

One network is current; net-scoped views and commands use it, and a
command names another after its name (`/quote@network`).

### Scopes

Three pages, three scopes of state: `/client` is the client, `/session` a
network across its connections, `/networks` the overview. `/client` shows
counts, never sizes.

### Status bar

Fragments are divided by one separator, `statusbar.separator`, a glyph
chosen by `[ui] separators` (`ui/theme.lua`). With `[ui] theme` modern, on
256 colors or more, the bar is a band of one background from end to end,
and a fragment without a color of its own is on it: the band is the bar
window's base color (`draw.set_base`), which the color setters and IRC
formatting keep as the background. A view's
`status` shows data; its `modes` shows only what alters it from its
default. The bar adds the scroll position and the filter every view has,
in the same fragment as the modes, shown only when one is on.

### Terminal title

After each frame, `ui/termtitle.lua` sets the terminal's window title,
and its icon name, which some terminals show on the tab: `!` or `+` for
unseen chat on any network, as the status bar marks them, then
`snowcone`, the current network and what the view shows (its
`terminal_title`, else its title). The marker comes first so a tab that
cuts the title short keeps it. `runtime/tty.lua` writes it only when it
changes, and again after a child process or a stop (^Z) has had the
terminal; while a child has it, the title waits. The native side saves
the titles it found when it takes the terminal and restores them when it
gives the terminal back.

### Input modes

Command, filter (live, per view or for the detail pane), talk, and
password. A prompt from a task has its own editor, so a half-typed
command survives and secrets stay out of history.

A line in talk mode that is too long for the server to relay whole shows a
`|` where it would be cut, and the bytes it is over beside the mode. Enter
leaves it in the input line, unsent: nothing splits a line. The limit
counts what the server adds, `:nick!user@host`: our user@host as a message
of ours last showed it, or the longest allowed until one has.

### Profiles

`[ui] profile` (`dashboard`, `chat` or `all`) chooses the view rotation.
The schema's list and `ui/control.lua`'s rotations are kept in step by a
test.
The rotation leaves out views for features the current network lacks.

### Filters

Every view, and a detail kind with `filter`, takes a pattern filter:
PCRE2 when rex_pcre2 is installed, Lua patterns otherwise. The connection
views also take a structured query (`/prefilter`).

## 8. Configuration

A sketch of the file; `docs/CONFIG.md` describes every setting.

```toml
[ui]
profile = 'all'                # dashboard, chat or all
theme = 'modern'               # or classic
separators = 'powerline'       # rounded, slant or plain

[mention]                      # default for networks without their own
patterns = ['%f[%w]mynick%f[^%w]']

[notifications]
backend = 'mac'                # bell, mac or iterm2

[spell]                        # optional
dictionary = '/usr/share/hunspell/en_US'  # personal = your word list

[plugins]
directory = 'plugins'          # relative to this file; default: plugins in the config directory
modules = ['example']
[plugins.custom.example]       # the plugin's api.config

[[networks]]
id = 'libera'                  # required; shown in the status bar
ircd = 'solanum'               # or oftc-hybrid
features = ['snotice', 'oper', 'topology', 'chat']
autoconnect = true
reconnect = { min_delay = 1, max_delay = 300 }
rate_limit = { burst = 5, interval = 2 }  # optional
reclaim_nick = true
snomask = '+BFZbcklnsx'
servers_file = 'servers.toml'  # read with the configuration; a bad one fails the load
quit_message = 'bye'
[networks.server]              # host and port, or path
[[networks.layers]]            # tls (with an optional key pin), socks or http
[networks.websocket]           # optional: IRC over a WebSocket, on top of the layers
[networks.identity]            # nick, user, realname
[networks.registration]        # password, username, capabilities
[networks.sasl]                # automatic, credentials
[networks.oper]                # automatic, credentials (password or challenge)
[networks.mention]             # replaces [mention] for this network
[[networks.buffers]]           # name, join, key, mention, activity, label, hidden
[[networks.hide]]              # buffer, nick, account, command, pattern, regex, action
[[networks.watches]]           # pattern, color, beep, flash, active
```

On reload the new configuration is validated before anything changes, then
applied per network:

| Change | Effect |
| --- | --- |
| New network | Added, and connected if `autoconnect`. |
| Removed network | QUIT, closed, record and feature state dropped. |
| `server`, `layers`, `websocket`, `identity`, `registration`, `sasl` | Kept for the live connection, marked `restart_pending`; `/reconnect` applies them. |
| Anything else | Applies at once. |

## 9. Native API

hub relies on these parts of the `snowcone` table (see `client/`):

| Function | Contract |
| --- | --- |
| `connect(host, port, layers, cb)` | Handle with `send` and `close`; `cb` gets `PROGRESS` (`start`, text; `done`, text, info) for each layer, `CON`, then `MSG` (message, flush), then `END`. Bad layers raise. Dropping the handle doesn't end the session. |
| `newtimer()` | `start(ms, fn)`, `cancel()`; a collected timer never fires. |
| `dnslookup(name, fn)` | `fn(err)` or `fn(nil, addr...)`. Returns a handle whose `cancel()` keeps `fn` from running; dropping the handle doesn't cancel. |
| `execute(cmd, args, fn, opts?)` | `fn(code, stdout, stderr)` or `fn(nil, err)`. Options: `input` (without it the child has the terminal), `group` (own process group, needs `input`), `max_output` (per stream, 16 MiB default; past it the child is killed). Returns a handle whose `cancel()` kills the child (or its group) and keeps `fn` from running; dropping the handle doesn't cancel. |
| `time()`, `monotime()` | Wall clock (seconds, nanoseconds); monotonic seconds. |
| `setmodule(fn)` | The single entry for keyboard, paste, mouse, resize, signals and print. A bracketed paste arrives whole as `on_paste(text)`, raw (escape sequences intact); one over 64 KiB is discarded and arrives as `on_paste(nil, size)`. A left click arrives as `on_mouse(y, x, shifted)` and a turn of the wheel as `on_wheel(y, x, delta)`, 1 up and -1 down. |
| `start_ui()` | Takes over the terminal (ncurses, bracketed paste, keyboard input, signal handling, the window title and icon name, saved to restore at exit) and defines `ncurses`, `tty_width` and `tty_height`. Without it a program has no terminal and `print` writes to stdout; tests never call it. One-way; does nothing on a reload. hub's `init.lua` calls it when run as the program. |
| `catch_signals(on)` | SIGINT, SIGTERM and SIGHUP arrive as `on_signal(name)`; otherwise the terminal is restored and the default action taken. `shutdown()` restores the terminal and the defaults for good, so a ^C then ends a process that fails to exit. ^Z (SIGTSTP) is handled natively: the terminal is restored, the process group stops, and SIGCONT redraws through `on_resize`. |
| `write_private(path, content)` | Creates a file only its owner can read and write; an existing file is left alone and is an error. Returns true, or nil and a message. |
| `set_title(text)` | Sets the terminal's window title and icon name (OSC 0) while the client has the terminal; nothing without a UI or while a child has it. |
| `start_httpd`, `parse_irc`, `parse_irc_tags`, `irccase`, `pton`, `shutdown`, `raise`, `isalnum`, `stop_input`, `start_input` | As documented in `client/`. |

Optional libraries (`mystringprep`, `mmdb`, `rex_pcre2`) are detected,
never assumed.

## 10. Testing

All tests run in snowcone without a UI, from CTest, with `luacheck` over
`hub/`. The Lua Language Server checks the types (below).

- `tests/hub/lib.lua`: assertions, `T.boot`/`T.reload` (headless, strict,
  with an empty configuration unless given one), asynchronous cases with
  `T.sleep`, and a watchdog that fails a run whose case never finishes.
  Every case runs, and the run fails at the end if any did; each starts
  from a fresh HUB, the previous case's tasks canceled and resources
  closed. `T.cleanup` undoes what a case changed, pass or fail.
  `T.wait_until` waits on a condition for what a test doesn't control (a
  child process, a lookup); a test never sleeps for a fixed time to let
  something happen.
- `T.network`, `T.boot_networks` and `T.register` boot a network on the
  fake transport and register it; `netlib.lua` and `viewlib.lua` hold the
  helpers the network and UI tests share.
- `T.command(text, net, target)` runs a command line headless, through
  `commands/run.lua`, on a named network and buffer.
- `fake_transport.lua` stands in for `snowcone.connect`; tests play the
  server line by line.
- `fake_ncurses.lua` lets the whole UI load and draw, so `test-views.lua`
  renders every view after replaying real traffic, and the UI's tests
  drive keys through the native entry point. It has exactly the real module's names and
  raises an error for any other; `tests-terminal` checks the two match.
- `tests-terminal` runs the client on a pseudo-terminal, keeping the
  screen with libvterm: it types bytes and checks the key, paste, mouse
  and resize callbacks the scripts in `tests/terminal/` report, calls every
  ncurses binding, checks what is drawn (attributes, colors, wide
  characters, redraws on resize, stop_input), runs hub itself through its
  command line, and checks the terminal is restored however the client
  ends. It is built only when libvterm is found.
- Golden replay: `fixtures/snotes-live.log` (captured from a live network,
  anonymized by `tests/hub/tools/anonymize-snotes.lua`) and `snotes-synthetic.log`,
  replayed through the snotice feature and checked against
  `*.expected.lua`, which `tests/hub/tools/expect-snotes.lua` writes from
  the reference parser in `tests/hub/tools/parse_snote.lua`. Fixtures
  never contain personal data.
- `test-structure.lua` enforces layering, native API ownership and the
  event catalog.
- Two tools measure the tests themselves. `tests/hub/tools/coverage.sh`
  runs them all under luacov and lists each module's line coverage, worst
  first. `tests/hub/tools/mutate.lua FILE...` comments out each line of
  the modules named, in turn, and lists those no test notices: what they
  do is unchecked, or unobservable. Coverage counts what runs; the
  mutation score, what is checked.

### Type checks

`scripts/luals-check.sh` runs the Lua Language Server's checks over the
whole repository, which it takes as the workspace (a directory checked
alone loses `hub/types.lua` and the modules it requires), and exits
nonzero when it finds anything; the repository checks clean. It uses `$LUALS`, else
`lua-language-server` on `PATH`, else the newest VS Code Lua extension's
server. `.luarc.json` at the root is the configuration for it and for an
editor: Lua 5.4, modules found from the root (`hub.net.irc` is
`hub/net/irc.lua`), `out/` left out, and `T.require` read as `require`,
so a test's modules have their types.

- `hub/types.lua` declares the native globals (`snowcone`, `ncurses`, the
  `my*` libraries) for the checks; nothing loads it. A native function or
  field the Lua code uses is declared there.
- Annotations follow the code: a warning is answered with an annotation
  (`---@type`, `---@cast`, a narrower `---@param`) or a
  `---@diagnostic disable-next-line` naming the check, never by
  reshaping code for the checker.
- A test file whose cases index what they expect to be there starts with
  `---@diagnostic disable: need-check-nil`, as a nil fails the test
  anyway. Tests replacing a module's function, such as `clock.now`, mark
  the line `duplicate-set-field`.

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
