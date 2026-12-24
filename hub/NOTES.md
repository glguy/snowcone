# hub decisions

Decisions the code doesn't explain on its own, with their reasons.
The handbook's Internals part
(`docs/modules/ROOT/pages/internals/`) describes how hub is built; this file doesn't repeat it. Add an entry when
a decision is made, and change or remove it when the decision does. Record
what someone might otherwise undo, not the history of what changed.

## Runtime

- **`init.lua` is a stub.** The client reports an error in the main file
  only by leaving curses mode, so nothing that can fail lives there: it
  loads `runtime/loader.lua` fresh and calls `loader.reload`. Its optional
  chunk argument is how tests boot hub headless.
- **The command line is checked before the terminal is taken.** On the
  first run `init.lua` reads it with `runtime/argv.lua`, which requires
  nothing, so `--help` and usage errors print to the shell and exit (2
  for an error) without starting the UI. Unknown options and bare words
  are errors, so a misspelled flag is never ignored. The client runs hub
  unless the first argument is a `*.lua` file, so these are hub's only
  arguments.
- **Globals fail at load time.** Each generation's environment reads
  through to `_G` and raises on assignment, so an accidental global is
  caught without luacheck.
- **`ui/control.lua`** holds view selection and input mode, and
  `ui/talk.lua` the shown buffers, so key handlers, the command line and
  the renderer share them without a require cycle.
- **No state versions or migrations.** `init_state` only adds, and that
  has been enough. A change that must reshape existing state needs a
  decision first.
- **Functions stay out of state.** A rolling log's filter is a function
  the view makes each frame, so maps never hold it: the renderer counts
  the entries new since the last frame against it. The scroll pin and
  the rolling record live in the view state, since two views of one map
  would fight over them kept in the map. Click regions hold their
  actions, so they live in `ui/clicks.lua`, rebuilt every frame.
- **One draw per burst.** The screen is not redrawn per inbound message:
  code that changes what is shown calls `dispatch.dirty()`, and the
  connection defers drawing until the line that ends a read. Reads draw
  at most once per interval (`runtime/pace.lua`); keys and timers draw at
  once.
- **Commands run below the UI.** `commands/run.lua` parses and runs a
  line for a `hub.CommandOrigin`: the default network, and a function
  that adds to the context what only the caller knows. The UI adds the
  shown buffer and the cliconn filter; tests name the network and buffer
  outright, so a feature's commands are tested headless.
- **Terminal focus belongs to `runtime/tty.lua`,** not UI state: the key
  map records focus changes there and notify reads them, so no feature
  reads `HUB.state.ui`. Without a terminal it is always focused.
- **Strict mode** (tests) re-raises route and subscriber errors after
  logging them; a failed reload still returns `false, err` so tests can
  check it.
- **Tasks outlive their code.** A coroutine suspended under old code is
  resumed by whichever generation's task module gets its wakeup, so the
  record fields and resume values at the top of `runtime/task.lua` are a
  contract: keep them few and stable. `seq` changes with every wait so
  stale wakeups are ignored.
- **A task's lookup or child is canceled with it**, and canceling an
  execute kills the child. Completion and cancellation share `end_wait`,
  which also gives back the terminal.
- **Plugins start at activation, not during the build,** so their tasks
  never run before `HUB.current` exists on first boot. A
  new generation closes the old plugins' resources and tasks first, and
  plugin timer and httpd callbacks go through a per-generation registry,
  so one that fires after a reload does nothing.
- **Quitting.** The first quit (`/quit`, ^C, SIGINT, SIGTERM, SIGHUP) sends
  QUIT and keeps drawing, so a slow network shows why it is waiting; the
  next exits at once. Shutdown cancels every task after abandoning the
  networks and before closing resources, so no pending lookup or child
  keeps the event loop alive. Handlers can still run after that, such as a
  plugin's for the `net.closed` that led to it, so a resource added then is
  closed at once and a task ends at its first wait. The terminal is
  restored before all that, and errors logged from then on go to stderr
  too, since nothing will show the log. Nothing draws after shutdown,
  which would put the terminal back into curses mode. A ^C while a child
  has the terminal is the child's. There is no fallback in C++: exiting
  cleanly is Lua's job, and a broken client is killed from outside.
- **Pastes** keep their lines in talk and command modes, blank lines
  dropped, each line sent by its own Enter; elsewhere they go in up to
  the first newline. One over the native 64 KiB limit is reported as an
  error; it was most likely a mistake.
- **`scrub` replaces C1 controls too** (U+0080 to U+009F), which some
  terminals obey. It matters where text leaves curses: the iTerm2 OSC 9
  notification and the stderr fallback of `dispatch.report`.
- **Server times are never ordered or compared,** since they don't mix
  with our own clock.
- **Tests** pass a configuration table (`{}` by default) so they never read
  the user's files, and have a watchdog because snowcone exits 0 when
  nothing is pending.
- **Type annotations** are for the Lua Language Server. `types.lua`
  declares the native globals; nothing loads it, so luacheck, the
  structure test and `install` skip it. Records that cross modules are
  `hub.*` classes, declared where they are made. One value per `@return`,
  named only when there are several; a description of an unnamed one
  follows `#`. Optional is `T|nil`. Callbacks are `fun(...)` types and
  record shapes `{k: T}`, rather than prose.

## Configuration

- **Loaded inside the guarded build**, so a bad file on reload leaves the
  old code and configuration running; it is committed at activation.
- **Only values sent on an IRC line** (`registration.password`, `oper.password`)
  reject CR, LF and NUL. Other secrets may be PEM text.
- **A field the schema doesn't name fails the load**, so a misspelled or
  outdated key can't be ignored in silence. `lib/schema.lua` takes the
  first oneOf alternative that matches, and raises errors without a
  source position.
- **A plugin's settings are checked when it starts,** by the schema it
  gives `api.settings`, not when the configuration loads: the schema
  exists only once the plugin's file runs. So a `/set` under
  `plugins.custom` that doesn't fit is refused only by the plugin, at
  the reload, which stops it with a failure naming the setting.
- **Networks plugins supply are theirs** (`net/manager` `supply`), kept
  apart from `apply_config`, which reconciles only the configuration's: a
  reload would otherwise QUIT them before the plugin could supply them
  again. Each record remembers the generation that last supplied it, and
  once plugins have started (`app.activate`), those not supplied again
  go. Features that make per-network state at activation hear
  `net.configured` for one supplied after it. The configuration wins an
  id both have.
- **The servers file is network configuration**, read with it; a file that
  can't be read or checked fails the load. It isn't topology's, so oper's
  reasons and snotice's ranges don't depend on that feature.
- **Watches from configuration** are replaced on every load, keeping hit
  counts by pattern; watches added with `/addwatch` stay.
  `/addwatch filter` and `/editwatch n filter` take the cliconn view's
  filter from `ctx.filter`, which only the UI supplies.

- **The spell dictionary reopens on every activation** (runtime/spell.lua),
  closing the one before, rather than being kept while its paths stay the
  same: /reload then re-reads the dictionary and a hand-edited personal
  list and repeats an error opening them, as for any other load error.
  Opening en_US takes about 10 ms.

## Networks and protocol

- **The stale-event guard** needs the attempt to match *and* the record to
  still have a connection; otherwise an END from an attempt closed locally
  is handled twice.
- **Registration** sends `CAP LS 302`, PASS, NICK and USER together. A
  server without CAP sends 001 during LS, and ERR_UNKNOWNCOMMAND for CAP
  ends LS; that 001 completes registration.
- `sasl` without a value in CAP LS means the mechanisms are unknown, so
  all are tried.
- Handlers live in `handlers.by_command`, apart from module exports, so a
  server command can't name a non-handler. Not `commands`: the loader
  reads a module's `commands` as its user commands, and RPL_WELCOME is 1. `handlers.for_ircd` gives a
  network's table: OFTC hybrid's is a copy of it, taken at load, with its
  own quiet list numerics.
- **`draft/event-playback` is not requested by default:** playback should
  bring chat, not joins and parts. Add it per network with
  `registration.capabilities`.
- **Batches** are handled as lines arrive, so a netsplit's QUITs update the
  model at once, and are still emitted whole. A replay batch
  (`chathistory`, `draft/chathistory-targets` and anything nested in one)
  never touches the connection's state.
- **Requests use labeled-response when they can,** and work without it:
  `t:request` iterates over the labeled reply, or over `wait_irc` steps,
  so callers still check that a reply is about their request and break
  at its end. Solanum labels remote WHOIS and STATS replies and both
  CHALLENGE steps: the labeled batch closes after the remote server's end
  numeric. Labels are `sc` and a count, apart from any typed by hand.
  The maintenance check (`/maintenance`, netjoins) stays on `wait_irc`,
  since it asks every server at once. A labeled batch nested in another isn't flattened; no server sends one
  yet.
- **`/quote` labels its line** with labeled-response and shows the reply
  in the detail pane at once, filled in when it comes (30 s, then "no
  reply"; a later reply is only in the console). A label typed by hand
  is left alone, so the user can follow it in the console, and so is a
  network without labels.
- **echo-message only with labeled-response** (and batch): PRIVMSG and
  NOTICE are labeled, so an echo is matched to the line already shown.
  An unlabeled echo would show it twice, so echo-message is requested
  only along with them, and turned off if they go (NAK, CAP DEL).
- **A staged unkline is dropped when no K-Line matches.** TESTKLINE says
  so with NOTESTLINE. TESTLINE says so with the auth block that matches
  (215), or NOTESTLINE when none does. Without labels a hand-typed
  `/stats I` could be taken for that answer; losing a staging is a cheap
  mistake. D-Lines aren't staged for removal from TESTKLINE yet.
- **Chat history** goes before the messages of the current connection, in
  the server's order, skipping lines a buffer already has (by msgid, else
  time tag, source and text).
- **The rate limit lives in Lua.** The native connection writes whatever
  it is given at once, so pacing the hand-off paces the wire. Lines that
  back up in the native or kernel buffers on a stalled link can still
  reach the server together.
- **Queued lines are shown at once, marked.** `irc.sent` fires when a
  line is queued, so chat and the console show it in the order it was
  typed; `msg.delivery` says whether it has gone. It is a table of its
  own so the copies chat makes for STATUSMSG targets share it, and one
  line to several targets changes every buffer it reached together. It
  describes our queue only, not what the server did with each target.
  There is no event when a queued line is written.
- **PONG goes ahead of queued lines** so a backlog can't time the
  connection out; it still counts against the limit. **QUIT drops the
  queue** and ignores the limit, so it isn't lost to the quit timeout.
  **The lag PING waits** until it would go at once, so time in the queue
  isn't measured as lag.
- **Intent outlives connections** (`rec.intent`): a new connection
  rejoins the channels we were in and sets us away again. Only what we do
  changes it, so a channel whose JOIN failed stays wanted, and is tried on
  each connection, until its buffer closes; closing a buffer while
  disconnected drops it too. A configured `join` channel is joined on
  every connection even after a PART: the configuration says so. Keys
  come from a JOIN we sent, else the configuration, and follow `+k` and
  `-k` while we are in the channel. Away comes from AWAY lines we send,
  `/quote` included, not from the replies, which carry no text.
- **Registration's nick and password handling ends at the welcome,**
  not the end of MOTD: a `/nick` typed while the MOTD arrives is the
  user's, refused or waited for as once registered. The end of MOTD is
  waited for 30 s, then registration goes on without it, since a server
  that keeps talking would otherwise never pass the liveness check's
  silence limit and never finish registering. CAP NEW and DEL are acted
  on from the welcome.
- **A refused password (464) before the welcome gives up,** like an
  erroneous nick: retrying the same password can get the address
  throttled by a bouncer or the server.
- **The server's ERROR text is the reason** a connection ended (`server:
  ...` in the status log and `net.closed`), unless we sent QUIT or the
  server sent 465 first, whose text is more to the point.
- **Endings are classified only by what is structured:** our own actions,
  configuration errors, timeouts, the transport, and 465. ERROR text is
  shown, never parsed: it differs by ircd and bouncer. A ban (465, at
  registration or when banned while connected) jumps the backoff to
  `reconnect.max_delay`, since reconnecting into a K-Line every few
  seconds shows up in opers' notices and can earn a D-Line; a minute
  registered resets it as usual. The views show the text without its
  kind.
- QUIT and NICK carry `msg.channels`, filled before the model forgets the
  user, so features can tell which channels they concern.
- Interleaved ban-list replies share one collector; servers don't
  interleave them.

## Features

- **snotice:** the parser must match the golden fixtures on every line,
  and so must any rewrite of it.
  Fixtures never contain personal data: a capture is anonymized
  consistently (so bans still match their notices), and override and
  bad-login notices and the answers to our own bans stay out because they
  carry unparsed personal text.
  Connection entries keep `class`, which `/prefilter` can ask for.
- **Operator status:** `irc.oper` fires when we become an operator, from
  RPL_YOUREOPER or user mode `o`, since a bouncer session may already be
  opered. A user mode `-o` clears `irc.oper`, so features stop treating
  us as one, and becoming one again fires it again. RPL_YOUREOPER also
  sets the network's `snomask`.
- **topology** sends MAP and LINKS when registration ends, so the server
  list doesn't wait for operator status, and again on becoming an operator
  unless it synced in the last 10 s (a bouncer reports oper status right
  after registering). LINKS replies merge both directions. Every server in
  a MAP reply gets a load row, servers file or not. The DNS rotation
  timer's id is kept in state so a reload doesn't add another.
- **oper:** staging sends only queries (TESTMASK); the ban goes out only
  from a confirming click.
- **chat:** our own messages are shown from `irc.sent` at once, since
  echo-message isn't assumed; a line the rate limit holds back is shown
  as `queued` until it goes. With labels, the reply settles it: the echo
  (which isn't shown) replaces its text and tags with the server's, which
  may have edited it and which give it a msgid and server time; ACK
  confirms it, an error refuses it, and a connection that ends first
  leaves it unconfirmed. A labeled line, or one with several targets,
  is copied per buffer, so the console keeps the line as sent and each
  echo updates only its own copy. What chat makes of a message goes on its
  line in the buffer (`hub.ChatLine`), never on the message, which the
  console and other buffers share; what stays true without the buffer,
  such as `statusmsg` and `replayed`, net puts on the message. CTCP
  replies belong to
  chat, so a network without `chat` doesn't answer them. Staff are always
  answered; others share a small budget per network and get no reply
  while a reply would have to wait, so requests can't use up the rate
  limit. VERSION is a fixed string, so a reply never starts a process. A
  nick change onto a nick that already has a buffer renames nothing; the
  change is noted in the old buffer.
- **admin** requires `oper`: its commands are for operators, and a
  network without the oper feature is one where we don't act as one.
- **Watches don't send notifications.** A hit beeps or flashes in the UI
  as the watch asks, focused or not; notify is for mentions, only while
  the terminal is unfocused. Folding beep and flash into notification
  backends (a flash backend, several backends at once) is for later.

## User interface

- **Filters** are per view and use PCRE2 everywhere when `rex_pcre2` is
  installed, Lua patterns otherwise. The connection query language is
  `/prefilter`, because `/filter` is the views' pattern filter.
- **Errors raised at level 0** (no source position) are the user's:
  configuration and usage errors, and bad input from a server. Every
  handler logs them as one line; anything else is a bug and gets a
  traceback, kept in the line's detail rather than as lines of the log
  (one error, one line). `lib/check` is `assert` for these expected
  failures.
- **Prompts** have their own editor, so a half-typed command survives and
  secrets never reach history. Esc aborts, and the task's secret fails.
- **One detail pane for the client, at the top,** rather than one per
  view: inspecting a buffer's message doesn't switch to the console, and
  a WHOIS stays open across views. It takes the paging keys while it
  is open; if wanting to scroll both becomes common, revisit that. A
  multi-line report goes there, with a one-line summary in the status log
  that reopens it, rather than as several log lines.
- **Whatever opens in the pane, ← returns to what it showed.** Only a
  click inside the pane used to, and a click in the view, a command or a
  reply started afresh, so a WHOIS being read was lost to the next thing
  opened, and a reply had to be matched to the pane that asked for it.
  Three things don't add a step back: opening what is shown already,
  stepping through a buffer's messages, whose keys go back themselves,
  and leaving a tool (`?`, M-p, `j`), which goes back. Esc and × still
  close the pane, history and all, so a long one is never in the way. It
  keeps 20, as a reply can be large.
- **A list to browse is a view; one thing looked up is a detail,** as
  `/help` and `/help NAME` are, so looking something up never moves you.
- **No command shows a private key.** `/key_new` writes one to a file,
  with its public key after it so `/key_show` can read that without the
  password, and `/key_show` reports only the public side, as a log line
  that opens the pane. A raw X25519 key from elsewhere still works in
  `key`, but hub doesn't make one.
- **Events or `dispatch.open_detail`.** A detail a plugin might want to
  watch (a WHOIS reply) arrives as an event the UI answers; anything
  private opens with `dispatch.open_detail`, which no plugin hears. Plugins
  are trusted code that can read `HUB`, so this keeps secrets out of
  events, not out of reach.
- **A view or detail kind that fails to draw is disabled until a reload,**
  and logged once. Drawn unguarded, it failed every frame, pushing older
  lines out of the log. Retrying with a log only on a new message, and
  closing the pane, were both considered: a state that stays until `/reload`
  is simpler to reason about, and `/reload` is cheap. The cost is that one
  message the `message` kind can't draw disables that kind for every
  message until then. A stand-in record takes its place, so no call site
  checks anything. Input is the exception, keys and clicks alike: a failure
  there doesn't repeat by itself, and can pass, as `api.send` raising while
  a network is down does, so it is only reported.
- **Every failure goes to the status view through `log.error`.** Plugins
  had a category and a report of their own, and `/plugins` a copy of the
  error with its own traceback link, so where to look depended on what
  failed. `/plugins` now says that a plugin failed and links to `/status`.
  The log is a ring, so an old failure can roll off; `/reload` repeats a
  load or start error.
- **A long wide kind draws by rows** (`rows` in place of `render`): a
  `/quote STATS` reply can run to thousands of rows, and drawing only
  those shown keeps its size from costing anything per frame.
- **Channel information is read live** from the model, so the pane
  follows topic and mode changes. Joining doesn't bring a channel's modes
  or creation time, so opening it asks for MODE when the modes aren't
  known; list modes (bans, quiets, ...) are fetched only from their
  buttons, since they can be long and some need operator status.
- **A channel we aren't in is a snapshot,** in `irc.observed`, apart from
  `irc.channels`, whose records mean membership to everything that reads
  them. No broadcasts reach us there, so `/chaninfo` asks for all of it
  again, the pane shows how old each part is, and our own changes ask
  again after them; it has no members, since NICK and QUIT wouldn't keep
  them. `/chaninfo` opens the channel's buffer in the background: the
  buffer shows refusals and takes `/mode` and `/topic`, and closing it
  forgets the snapshot. A reconnect forgets it too, and the buffer stays;
  `/chaninfo` there fetches it again. Nothing is added to the buffer that
  the server didn't send.
- **A topic is not fetched (nil) or empty ('').** A join brings no reply
  when there is no topic, so the end of its names settles it as empty.
- **`/help` groups commands** by what they're for (client, connection,
  each feature, each plugin), in the order modules list them, so related
  commands sit together; the view commands are one row of names. A
  command's `usage` is what people read; its `spec` is only for the
  parser. A plugin command without a usage gets one from its spec.
- **The status view cuts lines at 400 bytes,** so a long line can't wrap
  past the pad onto the rows below.
- **The editor's line breaks separate lines** sent one per Enter, in
  commands too, so a command can't span lines: `/eval` takes one line of
  Lua.
- **Formatting is typed as IRC codes,** not a markup of our own: the line
  holds what is sent, so history, undo and `/quote` need no translation,
  and nothing a user types literally (`*`, `_`) changes meaning. The input
  line draws the formatting with a glyph per code, so every code point
  keeps one cell; the filter is a pattern and stays plain. The palette
  (M-p, a detail kind) changes a color code right before the cursor
  rather than adding another, so text and background make one code. It
  writes colors with two digits and adds the other color before a comma,
  so text typed after a code stays text. It
  can't keep a hex text color under a new background: that becomes the
  default.
- **Status bar:** `modes` is only for what alters a view from its default;
  data such as loads and chat activity is `status`. A document's position
  shows only once it is scrolled, since the top is the default.
- **Channel bans go out at once,** unlike K-Lines: a quiet or ban
  reaches one channel and is easily undone. The commands don't check our
  status: halfops, and opers with override, can set modes unopped, so
  the server decides. They never ask ChanServ; only a bare `/op` or
  `/voice` does, for ourselves (Atheme's OP and VOICE), while a bare
  `/deop` or `/devoice` drops our own mode directly. `/unban` and `/unquiet`
  take a mask as given (anything with `!`, `@` or `$`) or a nick, whose
  mask is computed as `/ban` would; that misses a ban set while the user
  had another host, which the channel pane's `[x]` removes.
- **The title turns red** while a K-Line is staged on the current network,
  so it is hard to miss; it doesn't share the quiet style of the modes.
- **Closing the shown buffer** moves to one with a mention, else back to
  the previous one, else one with activity, else the next by name. The
  previous buffer beats plain activity so that closing a query visited
  with M-a returns to the channel you were in, rather than whichever
  busy channel comes first.
- **Closing a channel's buffer parts it,** and there is no `/part`:
  staying in a channel without its buffer would reopen the buffer at the
  next message. Parting but keeping the buffer is rare enough to leave to
  `/quote part`. Our PART coming back drops the buffer again, in case a
  message reopened it first.
- **`/client`** is for working out what the client holds: counts only,
  never byte estimates (Lua can't size a value, and shared messages would
  be counted twice), and no CLEAR buttons.
