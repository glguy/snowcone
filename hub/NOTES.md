# hub decisions

Decisions neither the code nor the handbook explains, with their reasons.
The handbook's Internals part (`docs/modules/ROOT/pages/internals/`)
describes how hub is built; this file doesn't repeat it. Add an entry when
a decision is made, and change or remove it when the decision does or the
handbook comes to cover it. Record what someone might otherwise undo, not
the history of what changed.

## Runtime

- **The command line is checked before the terminal is taken.** On the
  first run `init.lua` reads it with `runtime/argv.lua`, which requires
  nothing, so `--help` and usage errors print to the shell and exit (2
  for an error) without starting the UI. Unknown options and bare words
  are errors, so a misspelled flag is never ignored. The client runs hub
  unless the first argument is a `*.lua` file, so these are hub's only
  arguments.
- **No state versions or migrations.** `init_state` only adds, and that
  has been enough. A change that must reshape existing state needs a
  decision first.
- **A rolling log's filter is a function the view makes each frame,** so
  maps, which are state, never hold it: the renderer counts the entries
  new since the last frame against it. The scroll pin and the rolling
  record live in the view state, since two views of one map would fight
  over them kept in the map.
- **A task's lookup or child is canceled with it**, and canceling an
  execute kills the child. Completion and cancellation share `end_wait`,
  which also gives back the terminal.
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
- **`scrub` replaces C1 controls too** (U+0080 to U+009F), which some
  terminals obey. It matters where text leaves curses: the iTerm2 OSC 9
  notification and the stderr fallbacks of `dispatch.report` and the log.
- **Patterns over text name the ASCII they mean,** `[^ ]` and `[A-Z]`
  rather than `%S` and `%u`, and lower case with `gsub('[A-Z]+',
  string.lower)`. ncurses needs the user's locale, Lua's character classes
  follow it, and on macOS a UTF-8 one puts bytes past ASCII in them: `%s`
  matches the last byte of `à`. Classes are fine where only ASCII comes.
- **Tests have a watchdog** because snowcone exits 0 when nothing is
  pending, so a case that never finishes would pass.
- **Type annotations.** Records that cross modules are `hub.*` classes,
  declared where they are made. One value per `@return`, named only when
  there are several; a description of an unnamed one follows `#`. Optional
  is `T|nil`. Callbacks are `fun(...)` types and record shapes `{k: T}`,
  rather than prose.

## Configuration

- **Secrets are refused for CR, LF and NUL only where they go on an IRC
  line** (`registration.password`, an oper credential's `password`).
  Others may be PEM text.
- **A plugin's settings can't be checked by `/set`:** their schema exists
  only once the plugin's file runs. One under `plugins.custom` that
  doesn't fit is refused only by the plugin, at the reload, which stops it
  with a failure naming the setting.
- **The servers file is network configuration**, read with it. It isn't
  topology's, so oper's reasons and snotice's ranges don't depend on that
  feature.
- **The spell dictionary reopens on every activation** rather than being
  kept while its paths stay the same: `/reload` then re-reads the
  dictionary and a hand-edited personal list, and repeats an error opening
  them, as for any other load error. Opening en_US takes about 10 ms.

## Networks and protocol

- **The stale-event guard** needs the attempt to match *and* the record to
  still have a connection; otherwise an END from an attempt closed locally
  is handled twice.
- **A server without CAP** sends 001 during LS, and ERR_UNKNOWNCOMMAND for
  CAP ends LS; that 001 completes registration.
- `sasl` without a value in CAP LS means the mechanisms are unknown, so
  all are tried.
- **Handlers live in `handlers.by_command`,** apart from module exports, so
  a server command can't name a non-handler. OFTC hybrid's table is a copy
  of it, taken at load, with its own quiet list numerics.
- **`draft/event-playback` is not requested by default:** playback should
  bring chat, not joins and parts.
- **Solanum labels remote replies:** WHOIS and STATS from another server,
  and both CHALLENGE steps. The labeled batch closes after the remote
  server's end numeric. A labeled batch nested in another isn't flattened;
  no server sends one yet.
- **The maintenance check** (`/maintenance`, netjoins) stays on `wait_irc`
  rather than `t:request`, since it asks every server at once.
- **`/quote` labels its line** with labeled-response and shows the reply
  in the detail pane at once, filled in when it comes (30 s, then "no
  reply"; a later reply is only in the console). A label typed by hand
  is left alone, so the user can follow it in the console, and so is a
  network without labels.
- **A staged unkline is dropped only when the server says no K-Line
  matches.** TESTKLINE says so with NOTESTLINE. TESTLINE says so with the
  auth block that matches (215), or NOTESTLINE when none does. Without
  labels a hand-typed `/stats I` could be taken for that answer; losing a
  staging is a cheap mistake. A D-Line TESTKLINE finds isn't offered for
  removal yet.
- **Chat history skips lines a buffer already has,** by msgid, else time
  tag, source and text.
- **The rate limit lives in Lua.** The native connection writes whatever
  it is given at once, so pacing the hand-off paces the wire. Lines that
  back up in the native or kernel buffers on a stalled link can still
  reach the server together.
- **Queued lines are shown at once, marked.** `irc.sent` fires when a
  line is queued, so chat and the console show it in the order it was
  typed. `msg.delivery` is a table of its own so the copies chat makes for
  several targets share it, and one line changes every buffer it reached
  together. It describes our queue only, not what the server did with each
  target. There is no event when a queued line is written.
- **What skips the queue, and why:** PONG goes ahead so a backlog can't
  time the connection out; QUIT drops the queue so it isn't lost to the
  quit timeout; the lag PING waits, so time in the queue isn't measured as
  lag.
- **Only what we do changes intent** (`rec.intent`), so a channel that
  can't be rejoined stays wanted, and is tried on each connection, until
  we leave it or close its buffer. A configured `join` channel is joined
  on every connection even after a PART: the configuration says so. Away
  comes from AWAY lines we send, `/quote` included, not from the replies,
  which carry no text.
- **Registration's nick and password handling ends at the welcome,**
  not the end of MOTD: a `/nick` typed while the MOTD arrives is the
  user's, refused or waited for as once registered. The end of MOTD is
  waited for 30 s, then registration goes on without it, since a server
  that keeps talking would otherwise never pass the liveness check's
  silence limit and never finish registering. CAP NEW and DEL are acted
  on from the welcome.
- **Endings are classified only by what is structured:** our own actions,
  configuration errors, timeouts, the transport, and 465. ERROR text is
  shown as the reason, unless we sent QUIT or the server sent 465 first,
  whose text is more to the point, but never parsed: it differs by ircd
  and bouncer. A ban jumps the backoff to `reconnect.max_delay`, since
  reconnecting into a K-Line every few seconds shows up in opers' notices
  and can earn a D-Line.
- QUIT and NICK carry `msg.channels`, filled before the model forgets the
  user, so features can tell which channels they concern.
- Interleaved ban-list replies share one collector; servers don't
  interleave them.

## Features

- **snotice:** override and bad-login notices and the answers to our own
  bans stay out of the fixtures because they carry unparsed personal text.
  A capture is anonymized consistently, so bans still match their notices.
  Connection entries keep `class`, which `/prefilter` can ask for.
- **The snomask is set on RPL_YOUREOPER,** not on `irc.oper`, which also
  fires for user mode `o`, as on a bouncer session already opered.
- **topology** sends MAP and LINKS when registration ends, so the server
  list doesn't wait for operator status, and again on becoming an operator
  unless it synced in the last 10 s (a bouncer reports oper status right
  after registering). LINKS replies merge both directions. Every server in
  a MAP reply gets a load row, servers file or not.
- **chat:** our own messages are shown from `irc.sent` at once, since
  echo-message isn't assumed. With labels, the reply settles it: the echo
  (which isn't shown) replaces its text and tags with the server's, which
  may have edited it and which give it a msgid and server time; ACK
  confirms it, an error refuses it, and a connection that ends first
  leaves it unconfirmed. A labeled line, or one with several targets,
  is copied per buffer, so the console keeps the line as sent and each
  echo updates only its own copy.
- **CTCP replies belong to chat,** so a network without `chat` doesn't
  answer them. Staff are always answered; others share a small budget per
  network and get no reply while a reply would have to wait, so requests
  can't use up the rate limit. VERSION is a fixed string, so a reply never
  starts a process.
- **A nick change onto a nick that already has a buffer** renames nothing;
  the change is noted in the old buffer.
- **Watches don't send notifications.** A hit beeps or flashes in the UI
  as the watch asks, focused or not; notify is for mentions, only while
  the terminal is unfocused. Folding beep and flash into notification
  backends (a flash backend, several backends at once) is for later.

## User interface

- **One detail pane for the client, at the top,** rather than one per
  view: inspecting a buffer's message doesn't switch to the console, and
  a WHOIS stays open across views. It takes the paging keys while it
  is open; if wanting to scroll both becomes common, revisit that.
- **Whatever opens in the pane, ← returns to what it showed.** Only a
  click inside the pane used to, so a WHOIS being read was lost to the
  next thing opened, and a reply had to be matched to the pane that asked
  for it. Esc and × still close the pane, history and all, so a long one
  is never in the way. It keeps 20, as a reply can be large.
- **hub doesn't make raw X25519 keys,** though one from elsewhere still
  works in `key`: no command shows a private key, only writes it to a
  file.
- **Keeping private details out of events** keeps secrets out of plugins'
  events, not out of their reach: plugins are trusted code that can read
  `HUB`.
- **A view or detail kind that fails to draw is disabled until a reload.**
  Drawn unguarded, it failed every frame, pushing older lines out of the
  log. Retrying with a log only on a new message, and closing the pane,
  were both considered: a state that stays until `/reload` is simpler to
  reason about, and `/reload` is cheap. The cost is that one message the
  `message` kind can't draw disables that kind for every message until
  then.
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
  commands sit together; the view commands are one row of names.
- **The status view cuts lines at 400 bytes,** so a long line can't wrap
  past the pad onto the rows below.
- **A command can't span lines,** since the editor's line breaks separate
  lines sent one per Enter: `/eval` takes one line of Lua.
- **Formatting is typed as IRC codes,** not a markup of our own: the line
  holds what is sent, so history, undo and `/quote` need no translation,
  and nothing a user types literally (`*`, `_`) changes meaning. The input
  line draws the formatting with a glyph per code, so every code point
  keeps one cell; the filter is a pattern and stays plain. The editor
  deletes a code and its parameters as one, so what is left of a color
  is never another color or stray digits; the cursor still moves through
  them, to type another number. `lib/formatting.lua` alone knows how far
  a code reaches. The palette
  (M-p, a detail kind) and the C-x keys rewrite the run of codes right
  before the cursor with the least that makes the formatting asked for,
  rather than adding another, so text and background make one code and a
  style turned on and off again leaves none. They write colors with two
  digits and add the other color before a comma, and where a code would
  still take in the text after it, a bold on and off again parts them, so
  text after a code stays text. A hex color beside a numbered one takes two codes, as
  no code names both.
- **Keys that mean something else for a while are a key layer**
  (hub.Layer, `ui/control.lua`): the key after C-x, picking a color,
  searching history. A layer is data in `keymap.layers`, and one set of
  rules, the same for each, says what other keys, text, a paste, a click
  and the end of the mode do to it. A new one adds an entry there, not a
  case in the key handler. Only a key takes what a layer found: a click or
  a prompt cancels it, so a line being typed is never lost to a history
  search the user didn't finish. A key a layer doesn't bind always acts, so the
  global keys work everywhere.
- **Style keys sit behind C-x,** as C-b, C-u and C-k edit the line: C-x
  and a style's first letter, and C-x c to pick a color, which takes the
  arrows, digits and Enter until it is done.
- **Monospace and strikethrough show as marks,** a muted `` ` `` or `~` at
  either end, as the terminal can't draw them and leaving them out would
  mislead. Muted tells them from ones typed. The line being typed keeps
  its glyphs; filters, notifications and mentions see neither.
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
- **Closing a channel's buffer parts it:** staying in a channel without its
  buffer would reopen the buffer at the next message. `/part` is for
  leaving and keeping the buffer. After `/close`, our PART coming back
  drops the buffer again, in case a message reopened it first.
- **`/client` shows counts, never byte estimates:** Lua can't size a value,
  and shared messages would be counted twice. It has no CLEAR buttons.
