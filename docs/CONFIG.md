# Configuring snowcone hub

This document describes the configuration file of hub, the client `snowcone` starts: where it lives, what goes in it and what each setting does. Every connection setting lives in a `[[networks]]` table. The schema is [hub/runtime/config_schema.lua](../hub/runtime/config_schema.lua).

Contents:

- [The file](#the-file)
  - [Paths](#paths): how file names in the configuration and in commands are found
- [A complete example](#a-complete-example)
- [Top-level tables](#top-level-tables): `ui`, `mention`, `notifications`, `spell`, `plugins`
- [Networks](#networks)
  - [Network settings](#network-settings)
  - [Features](#features)
  - [Connecting](#connecting): `socket`, `layers` (TLS, SOCKS4, SOCKS5, HTTP CONNECT), `websocket`
  - [Registering](#registering): `identity`, `registration` (server password, capabilities)
  - [SASL](#sasl)
  - [Becoming an operator](#becoming-an-operator): `oper`
  - [Buffers](#buffers): channels to join, and how each buffer's messages count
  - [Hide rules](#hide-rules): messages the buffer view leaves out
  - [Mentions and watches](#mentions-and-watches)
  - [The servers file](#the-servers-file)
- [Secrets](#secrets)
- [Reloading](#reloading)
- [Changes hub makes to the file](#changes-hub-makes-to-the-file): `/config`, `/set`, `/unset`, `/savewatches`, and what they keep

## The file

The configuration is a TOML file. hub reads the first of these that applies:

1. the file last given to `/reload` (see [Reloading](#reloading)),
2. the file named with `--config=PATH` (or `--config PATH`),
3. `$XDG_CONFIG_HOME/snowcone/hub.toml` (by default `~/.config/snowcone/hub.toml`).

A file given with `/reload` or `--config` must be named `*.toml`.

`$XDG_CONFIG_HOME/snowcone` is the *configuration directory*. Files hub keeps by default, such as the `plugins` directory and the `words` list, are there.

Settings can be overridden on the command line with `key.path=value`, for example `ui.profile=chat`. A key of decimal digits in the path indexes a list, and may name an entry already there or one more at the end. A network can also be named by its id, and a network's buffer by its name: `networks.libera.reclaim_nick=false`, `networks.libera.buffers.#snowcone.join=true`. An entry whose id or name has a dot, an `=` or a space, is all digits, or is shared with another entry is named only by its number, and errors name it the same way. No key in a path can have an `=` or a space. The value is read as a TOML value (`true`, `3`, `'text'`, `[1, 2]`), or else taken as text; TOML that holds more than the one value, or a comment, is refused. Overrides are applied to the file's contents before checking.

A field of the wrong type, a missing required field or a value not among those a field lists stops the load with an error naming the field. So does a field the schema doesn't know, reported as `Unexpected field ...`, so a misspelled or outdated key is never ignored.

### Paths

Every setting that names a file or directory finds it the same way: `servers_file`, `plugins.directory`, `spell.dictionary`, `spell.personal`, and `{ file = ... }` [secrets](#secrets) (among them `client_cert.file` and `key.file`).

- A leading `~` or `~/` is your home directory. `~user` is not expanded.
- An absolute path is used as written.
- A relative path is relative to the directory of the configuration file, so a configuration and the files beside it can move together.

A file named in a command, as in `/reload FILE`, `/dump FILE`, `/key_new TYPE FILE`, `/cert_new KEYFILE CERTFILE` and `/key_show FILE`, is found the same way, except that a relative path is relative to the configuration directory. `--config=PATH` is relative to the current directory, like any path on a command line.

## A complete example

```toml
[ui]
profile = 'all'

[mention]
patterns = ['%f[%w]mynick%f[^%w]']

[notifications]
backend = 'mac'

[plugins]
modules = ['hello']

[[networks]]
id = 'libera'
servers_file = 'servers.toml'
snomask = '+BFZbcklnsx'

[networks.socket]
host = 'irc.libera.chat'
port = 6697

[[networks.layers]]
type = 'tls'

[networks.identity]
nick = 'mynick'
realname = 'My Name'

[networks.sasl]
automatic = ['PLAIN']

[[networks.sasl.credentials]]
mechanism = 'PLAIN'
username = 'mynick'
password = { command = 'pass', arguments = ['show', 'libera'] }

[networks.oper]
automatic = ['challenge']

[[networks.oper.credentials]]
mechanism = 'challenge'
username = 'mynick'
key.file = 'libera-challenge.pem'
password.prompt = 'challenge key password'

[[networks.buffers]]
name = '#snowcone'
join = true
label = 's'

[[networks.buffers]]
name = '#libera'
join = true
activity = false

[[networks.watches]]
pattern = 'badbot'
color = 'red'
beep = true

[[networks]]
id = 'oftc'
ircd = 'oftc-hybrid'
features = {snotice = false, oper = false, admin = false, topology = false}

[networks.socket]
host = 'irc.oftc.net'
port = 6697

[[networks.layers]]
type = 'tls'

[networks.identity]
nick = 'mynick'
```

In TOML, tables such as `[networks.socket]` and `[[networks.layers]]` belong to the most recent `[[networks]]` entry above them.

## Top-level tables

### `[ui]`

How the screen looks, and which views C-n and C-p go through.

| Field | Default | Meaning |
|---|---|---|
| `profile` | `'all'` | The view rotation for C-n/C-p: `'dashboard'`, `'chat'` or `'all'`. `/profile` changes it until the configured value next changes. |
| `theme` | `'modern'` | The look of the screen's chrome. `'modern'`, on terminals of 256 colors or more, draws the status bar and the detail pane's rule as bands of dark gray (the rule with ✕ to close at the left), buttons as chips of color, the choices of one setting as one control with the one in effect lit, table headers in a soft blue and muted text in gray. `'classic'`, as on terminals of fewer colors, keeps the status bar on the terminal's background, the rule a line with [CLOSE], buttons in brackets in reverse video, and ANSI colors. |
| `separators` | `'powerline'` | The glyphs between the status bar's fragments: `'powerline'` triangles, `'rounded'` half circles or `'slant'` diagonals, which need a Powerline or Nerd font, or `'plain'`, which needs none. |

### `[mention]`

What makes a channel message a mention.

| Field | Meaning |
|---|---|
| `patterns` | Lua patterns: a channel message matching any of them, or any of `regexes`, is a mention. A malformed one fails the load. A mention's buffer is marked `!` and a notification may be sent. Your nick is not matched unless a pattern names it, so without any patterns no channel message is a mention. A private message to you is always a mention, whatever these say; see [Buffers](#buffers). A [buffer's own](#buffers) mention settings replace both rules. |
| `regexes` | PCRE2 regular expressions, which make a mention as `patterns` do. They are matched as written: `(?i)` ignores case. They need `rex_pcre2`; a configuration with one fails to load without it, and so does one that doesn't compile. |

A network's own `[networks.mention]` replaces these for that network. It does not add to them. Setting either `patterns` or `regexes` replaces both lists: a network with only `regexes` uses none of the top-level `patterns`.

### `[notifications]`

Notifications are sent for mentions while the terminal doesn't have focus. A buffer gets one notification until you see it.

| Field | Meaning |
|---|---|
| `backend` | Required when the table is present. How to notify: `'bell'` rings the terminal bell. `'mac'` uses `terminal-notifier`. `'iterm2'` uses iTerm2's notification escape. |

Without this table, no notifications are sent.

### `[spell]`

Spell checking for the messages you type. It needs snowcone built with hunspell, and a hunspell dictionary.

| Field | Default | Meaning |
|---|---|---|
| `dictionary` | | Required when the table is present. A hunspell dictionary without its extension: `'/usr/share/hunspell/en_US'` reads `en_US.aff` and `en_US.dic`; naming either file works too. |
| `personal` | `words` in the configuration directory | Your own words, one per line, also accepted. `/spell_add` appends to it. |

While you talk (not in commands, filters or prompts), misspelled words are underlined in red. The word you are still typing isn't flagged. Words with digits, URLs, channel names, and the nicks in the shown channel (with their possessives) are never checked. M-$ replaces the misspelled word at the cursor, or else the last one before it, with each suggestion in turn, and then the word as it was. C-_ undoes the whole run. A word with formatting codes inside it is left for you to fix by hand. `/spell WORD` shows whether a word is spelled right and offers suggestions. `/spell_add WORD` accepts it from now on.

A dictionary that isn't UTF-8 (many `en_US` files are ISO8859-1) checks only words written entirely in ASCII. Words in a script the dictionary doesn't cover, such as Cyrillic against `en_US`, are all flagged.

`/reload` opens the dictionary again and re-reads the personal list, so it picks up a dictionary installed after an error, or words added by hand.

Without this table, or without hunspell, nothing is checked.

### `[plugins]`

Plugins to load, and their settings.

| Field | Default | Meaning |
|---|---|---|
| `modules` | none | Plugin names to load, in order. Each name loads `<directory>/<name>.lua`. |
| `directory` | `plugins` in the configuration directory | Where plugin files are found. |
| `custom` | | Per-plugin settings. A plugin named `hello` sees `[plugins.custom.hello]` as `api.config`. |

A plugin file returns a function that receives the plugin api. See [PLUGINS.md](PLUGINS.md).

## Networks

Each `[[networks]]` entry is one network that hub keeps a connection to. There can be any number, including none.

### Network settings

| Field | Default | Meaning |
|---|---|---|
| `id` | | Required. The network's name in the status bar, in `/net <id>` and in `@id` before a command, so keep it short. Letters, digits, `_` and `-`, and not all digits, such as `2`: a key path such as `networks.<id>.nick` names the network by it. Ids must be unique. |
| `ircd` | `'solanum'` | The server software the network runs: `'solanum'` or `'oftc-hybrid'`. It decides how server notices are recognized and parsed, what numerics mean, how `snomask` is set, how CHALLENGE works and how MAP, TESTMASK and TESTLINE replies read. OFTC hybrid has no MASKTRACE, CHANTRACE or TESTKLINE, and its connection notices carry no account, so a K-Line can't freeze one. |
| `features` | all on | Which [features](#features) run on this network. |
| `autoconnect` | `true` | Connect at startup, and after a reload that adds the network. With `false`, the network waits for `/connect` (as `/connect@id` when no network is current), and stays out of the status bar until then. |
| `reconnect.min_delay` | `1` | Seconds before the first reconnect attempt; at least 0.1. |
| `reconnect.max_delay` | `300` | The longest wait between attempts. The delay doubles after each failure up to this limit, and returns to `min_delay` once a connection has stayed registered for a minute. A server that refuses you as banned (465) is retried after this delay at once, since a ban won't lift soon. It must not be below `min_delay`. |
| `rate_limit.burst` | none | Lines that may go to the server at once. Without a `rate_limit` table, lines are never held back. With one, `burst` and `interval` are both required. |
| `rate_limit.interval` | none | Seconds to earn back one line of the burst, above 0. A line that has to wait shows as `queued` in chat and the console until it goes, or `unsent` if the connection ends first. A PONG goes ahead of waiting lines, and QUIT drops them and goes at once. `burst = 5` and `interval = 2` match RFC 1459's message timer. |
| `buffers` | none | Channels to join, and settings for the buffers of channels and nicks. See [Buffers](#buffers). |
| `hide` | none | Rules for the messages the buffer view leaves out. See [Hide rules](#hide-rules). |
| `reclaim_nick` | `true` | When the wanted nick is taken, or the server changes our nick, watch the wanted one with MONITOR and take it back once it is free. A nick the server holds for a while, or refuses for changing nick too fast, is tried again later. Behind a bouncer, the nick it gives us, and changes made by its other clients, are left alone. The wanted nick is the configured one, or the last given to `/nick`, which later connections register with too until the configured nick changes. |
| `quit_message` | `'quitting'` | The QUIT message for `/disconnect`, `/shelve`, `/reconnect` and quitting. |
| `snomask` | `'BFZbcklnsx'`, or `'bcfknrs'` on OFTC hybrid | Which server notices to see, set after becoming an operator: on Solanum the server notice mask (`MODE nick +s mask`), on OFTC hybrid the user modes that select notices (`MODE nick +modes`). Used only with the `snotice` feature. |
| `servers_file` | none | A TOML file describing the network's servers. See [The servers file](#the-servers-file). |
| `socket`, `layers`, `websocket` | | How to connect. See [Connecting](#connecting). `socket` is required. |
| `identity`, `registration` | | What to register with. See [Registering](#registering). `identity` is required. |
| `sasl` | | See [SASL](#sasl). |
| `oper` | | See [Becoming an operator](#becoming-an-operator). |
| `mention`, `watches` | | See [Mentions and watches](#mentions-and-watches). |

### Features

`features` turns on and off what hub does on a network beyond keeping the connection and answering queries: `/who`, `/whois`, `/wii`, `/whowas`, `/stats`, `/trace`, `/etrace`, `/masktrace`, `/chantrace`, `/motd`, `/info`, `/serverhelp`, `/lusers`, `/privs`, `/scan`, `/list`, `/findforwards` and `/accept` work on every network. Each feature is on unless set to `false`. For a network where you only chat:

```toml
[networks.features]
snotice = false
oper = false
admin = false
topology = false
```

| Feature | Default | Requires | What it does |
|---|---|---|---|
| `chat` | `true` | | Chat buffers, talk mode, mentions, chat history and the chat commands. |
| `snotice` | `true` | | Parses server notices into the connection, exit, ban, channel, address-range and watch views (cliconn, cliexit, connload, exitload, bans, channels, netcount, watches), sets the snomask after opering, and runs watches. |
| `oper` | `true` | `snotice` | The K-Line workflow (stage, test and send K-Lines, and the unklines, undlines, unxlines and unresvs a ban's pane in the bans view stages), plus `/testline`, `/testkline`, `/testgecos`, `/kill`, `/wallops`, `/operwall`, and bans sent as typed: `/unkline`, `/dline`, `/undline`, `/xline`, `/unxline`, `/resv`, `/unresv`. A staged K-Line is shown and sent from the action bar of cliconn and cliexit. `/oper` doesn't need it. |
| `admin` | `true` | `oper` | Commands for running the servers: on Solanum its modules, with `/modlist` (shown as a table), `/modload`, `/modunload`, `/modreload` and `/modrestart`; and `/serverconnect`, `/serverquit`, `/serverrehash`, `/serverdie` and `/serverrestart` (CONNECT, SQUIT, REHASH, DIE, RESTART); and on Solanum `/grant`, `/dehelper` and `/shedding`. Turn it off for opers without these privileges, so the commands don't show. |
| `topology` | `true` | `snotice` | Server populations from MAP, links from LINKS, versions, uptimes and DNS rotations, shown in the load views. Shedding and drain notices update `/maintenance` as they happen. |

A feature that is on while a feature it requires is off is an error.

### Connecting

A connection is a `socket`, then any `layers` in order, then IRC, carried over a `websocket` if there is one.

#### `[networks.socket]`

Where the socket connects: a host and port over TCP, or a UNIX domain socket. With a proxy, this is the proxy, not the IRC server.

Its fields say which it is: `host` and `port` for TCP, `path` for a UNIX domain socket.

```toml
[networks.socket]
host = 'irc.libera.chat'
port = 6697
```

| Field | Meaning |
|---|---|
| `host` | Required. The hostname or address to connect to. |
| `port` | Required. The TCP port. |

```toml
[networks.socket]
path = '/var/run/ircd.sock'
```

| Field | Meaning |
|---|---|
| `path` | Required. The path of the UNIX domain socket. |

`/session` shows the description of the current connection under `transport`, for example `tcp=192.0.2.7:6697 tls`. Each TLS layer adds `tls`, and a WebSocket adds `ws=` and the subprotocol the server chose. A proxy layer that resolved its `host` here adds `target=` and the address it sent (see [`resolve`](#resolving-a-proxy-layers-host)).

#### `[[networks.layers]]`

Layers wrap the socket in order. The first layer runs over the socket, and each later layer runs over the one before it. Each layer's `type` says what it is: `'tls'`, `'socks4'`, `'socks5'` or `'http'`. To use a proxy, `socket` connects to the proxy, and a proxy layer names the host to reach through it. The proxy layer goes before the TLS layer that should travel through it:

```toml
[networks.socket]     # connect to the proxy
host = '127.0.0.1'
port = 9050

[[networks.layers]]   # first: a tunnel through the proxy to the IRC server
type = 'socks5'
host = 'irc.example.net'
port = 6697

[[networks.layers]]   # then: TLS to the IRC server, through the tunnel
type = 'tls'
```

A layer with a missing or misspelled `type` is an error, never skipped, so a typo can't silently leave a connection unencrypted.

##### TLS layer

```toml
[[networks.layers]]
type = 'tls'
client_cert.file = 'client.pem'
verify_host = 'irc.example.net'
```

| Field | Meaning |
|---|---|
| `client_cert` | The client certificate, as PEM text. It is a [secret](#secrets), so write `client_cert.file = 'path'` to read it from a file. |
| `client_key` | The [private key](#private-keys): PEM text, or a key in an OpenSSL store. Defaults to `client_cert`, so one file holding both works. It must match the certificate. |
| `client_password` | A secret that decrypts an encrypted `client_key`, or unlocks a stored one. |
| `verify_host` | The name the server's certificate must match; see below. |
| `sni_host` | The server name sent in the handshake; see below. |
| `alpn` | Protocol names to offer with ALPN, in order. |
| `pin` | The server's key, as a digest of its public key: `sha256:HEX`; see below. |

`/certs` shows, in the detail pane, what each TLS layer the current or last connection attempt established negotiated, and its certificates. The handshake's algorithms come first: the protocol version (`TLSv1.3`), the cipher suite that protects the traffic (`TLS_AES_256_GCM_SHA384`), the group the session key was agreed with (`X25519MLKEM768`), the scheme the server signed the handshake with (`ecdsa_secp256r1_sha256`), proving it holds its certificate's key, and the scheme this side signed with to prove the client certificate's, which is left out when the server didn't ask for the client certificate. TLS 1.2's finite-field DHE names no group, as the server sends its parameters instead: shown is the group they are known as (`ffdhe2048`), or for parameters of the server's own, their type and size (`DH 2048`); TLS 1.2's RSA key transport has neither a group nor the server's signature. In TLS 1.2 an `ecdsa_` scheme fixes only the hash: `ecdsa_secp256r1_sha256` there means SHA-256 on whatever curve the certificate's key is. OpenSSL names the signature schemes only from 3.5, so with an older one both are left out. These are not the certificate's own *Signature Algorithm*, which is how its issuer signed it. Then the certificates: the server's, and the layer's client certificate when it has one, whether or not the server asked for it. Each comes with pins of its public key, `sha256:` and, when the layer's `pin` names another digest, that one too, and OpenSSL's description of it.

Notes:

- A plain string in `client_cert` or `client_key` is the PEM text itself, not a path. Use `.file` for a path.
- `verify_host` defaults to `sni_host` when that is set and non-empty. Otherwise it defaults to the host this layer runs over: `socket.host`, or the `host` of the nearest proxy layer before it.
  - An IP address is matched against the certificate's IP address entries.
  - Setting `verify_host` alone covers connecting by IP address, or to an onion service whose certificate names a public hostname.
- `verify_host = ''` disables certificate verification, so any certificate is accepted. Use it only when something else establishes trust, such as `pin`.
- Over `socket.path`, with no proxy layer before the TLS layer, there is no host to default to. `verify_host` is then required (a hostname, or `''`), and connecting without it fails.
- `sni_host` defaults to `verify_host` when that is set and non-empty, and otherwise to the same host. Set both only when they must differ. IP addresses are never sent as a server name, and `sni_host = ''` sends none.
- `alpn`: each name is 1 to 255 bytes, for example `alpn = ['irc']`. By default no ALPN is sent, because some servers and proxies refuse a handshake that offers only protocols they don't speak. Set it for a front end that routes by ALPN. Use `['http/1.1']` on a TLS layer that wraps an HTTPS proxy.
- `pin` is a digest's name, a colon, and the digest of the server's DER-encoded public key (SubjectPublicKeyInfo) in hex, in either case: `sha256:9f86…`. Any digest OpenSSL knows will do, such as `sha256`, `sha512` or `sha3-256`. A SHAKE digest (`shake128`, `shake256`) can be any length, so its length is the pin's: whole bytes, an even number of hex digits. A name OpenSSL doesn't know, or a digest of the wrong length, is a configuration error. If the server presents a different key, the connection is dropped, before anything is sent over that layer, with a message naming the layer, and not retried: the network stays idle until you fix the configuration and `/connect`. The pin is checked as well as `verify_host`, not instead of it. `/certs` shows the `sha256:` pin of the layer's server key, and the pin in the digest and length `pin` names when that is another. The hex is also what this prints first:

  ```sh
  openssl s_client -connect irc.example.net:6697 </dev/null | openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -r
  ```

##### SOCKS4 layer

```toml
[[networks.layers]]
type = 'socks4'
host = 'irc.example.net'
port = 6697
```

| Field | Meaning |
|---|---|
| `host` | Required. The host to reach through the proxy: a hostname or address. |
| `port` | Required. The port to reach through the proxy. |
| `resolve` | Where `host`'s name is resolved: `'proxy'` sends the name, `'client'` sends an address resolved here. Defaults to `'proxy'`; see [below](#resolving-a-proxy-layers-host). |

SOCKS4 has no authentication: it sends an empty user ID and takes no `username` or `password`. It reaches only IPv4 addresses. A name sent to the proxy uses the SOCKS4a extension; for a server without it, set `resolve = 'client'`.

##### SOCKS5 layer

```toml
[[networks.layers]]
type = 'socks5'
host = 'irc.example.net'
port = 6697
username = 'proxyuser'
password = 'proxypass'
```

| Field | Meaning |
|---|---|
| `host` | Required. The host to reach through the proxy: a hostname or address. |
| `port` | Required. The port to reach through the proxy. |
| `username` | The username to authenticate with. |
| `password` | A [secret](#secrets): the password to authenticate with. |
| `resolve` | Where `host`'s name is resolved: `'proxy'` sends the name, `'client'` sends an address resolved here. Defaults to `'proxy'`; see [below](#resolving-a-proxy-layers-host). |

`username` and `password` must be given together or both left out. One without the other fails the connection attempt (the load doesn't catch it), rather than connecting silently without authentication. `password` is a [secret](#secrets). SOCKS5 allows neither to be empty, and each is at most 255 bytes.

##### HTTP CONNECT layer

```toml
[[networks.layers]]
type = 'http'
host = 'irc.example.net'
port = 6697
```

This takes the same fields as SOCKS5. With `username` and `password`, the CONNECT request carries Basic authentication. Here the password may be empty, but the username can't contain `:`. For an HTTPS proxy, put a TLS layer (with `alpn = ['http/1.1']`) before this one.

##### Resolving a proxy layer's `host`

By default a proxy layer sends its `host` to the proxy as a name, and the proxy looks it up. With `resolve = 'client'`, snowcone looks it up and sends one address:

- It picks the first address of the family the proxy was reached over: the family of `socket`'s address, or of the address sent to the proxy layer before. When that is unknown, as over `socket.path` or after a proxy that was sent a name, it picks the first address. SOCKS4 takes only IPv4 addresses. A link-local address with a scope, such as `fe80::1%en0`, is never picked: its interface is one of this host's, not the proxy's.
- Only that address is tried. If the proxy can't reach it, the connection attempt fails, and the usual reconnect tries again. `/session` shows the address under `transport`, as `target=`.
- The lookup doesn't go through the proxy, so the network you are on sees the name. Keep the default `'proxy'` for Tor and other proxies meant to hide where you connect.

An IP address in `host` is sent as an address either way. A scoped IPv6 address such as `fe80::1%eth0` is sent as a name, since its scope names an interface on the proxy's host.

#### `[networks.websocket]`

With this table, IRC is carried over a WebSocket, as the IRCv3 WebSocket specification describes. It runs over the last of the `layers`, or the socket when there are none. For a `wss://irc.example.net/webirc` address, add a TLS layer:

```toml
[networks.socket]
host = 'irc.example.net'
port = 443

[[networks.layers]]
type = 'tls'
alpn = ['http/1.1']

[networks.websocket]
path = '/webirc'
```

| Field | Meaning |
|---|---|
| `host` | The `Host` header. Defaults to the host and port the WebSocket runs over: `socket.host` and `socket.port`, or the `host` and `port` of the last proxy layer. |
| `path` | The path to request. Defaults to `/`. Must start with `/`. |
| `origin` | The `Origin` header. Set it for a server that only accepts listed origins; by default none is sent. |
| `subprotocols` | The IRCv3 subprotocols to offer, in order of preference: `binary.ircv3.net` and `text.ircv3.net`. Defaults to both, binary first. `[]` offers none; see below. |

None of these may contain spaces or control characters. Over `socket.path`, with no proxy layer, there is no host to default to, so `host` is required.

Each line goes in its own message, and a carriage return ends a line just as a line feed does. When the server closes the WebSocket, the disconnect reason includes its close code and any reason it gave.

The server must choose one of the subprotocols offered, or the connection fails. Over `text.ircv3.net`, everything sent must be UTF-8.

A gateway that predates the IRCv3 subprotocols may refuse an offer of more than one (with HTTP 400) or ignore the offer. For one of those, set `subprotocols = []`: none is offered, the server must choose none, and messages are sent as text. The connection description then reads `ws=none`.

### Registering

#### `[networks.identity]`

Who to register as.

| Field | Default | Meaning |
|---|---|---|
| `nick` | | Required. The nick to register with, and the one `reclaim_nick` takes back. No spaces or control characters. A nick the server refuses as erroneous stops the network from connecting until the configuration changes. |
| `user` | `nick` | The username sent in USER. |
| `realname` | `nick` | The real name sent in USER. |
| `bot` | `false` | Mark the connection as a bot: after registration, set the user mode the server names in ISUPPORT `BOT` (IRCv3 bot mode). A server that names none gets no mode, and the log says so. |

#### `[networks.registration]`

What is sent before registering: a server password, and changes to the capabilities requested.

| Field | Meaning |
|---|---|
| `password` | The server password, sent with PASS before registration. It is a [secret](#secrets). |
| `username` | With `password`, PASS sends `username:password`. No `:`. |
| `capabilities` | Changes to the requested capabilities; see below. |

`username:password` is the form bouncers such as soju and ZNC use:

```toml
[networks.socket]
host = 'bouncer.example.net'
port = 6697

[[networks.layers]]
type = 'tls'

[networks.registration]
username = 'me/libera'
password.prompt = 'bouncer password'
```

#### Capabilities

By default hub requests these capabilities when the server offers them:

`account-notify`, `account-tag`, `away-notify`, `batch`, `cap-notify`, `chghost`, `draft/chathistory`, `echo-message`, `extended-join`, `extended-monitor`, `invite-notify`, `labeled-response`, `message-tags`, `multi-prefix`, `sasl`, `server-time`, `setname`, `soju.im/bouncer-networks`, `soju.im/bouncer-networks-notify`, `solanum.chat/identify-msg`, `solanum.chat/oper`, `solanum.chat/realhost`.

`echo-message` is requested only together with `labeled-response` and `batch`, which hub uses to match each echo to the message it already shows.

`registration.capabilities` adds names to that list, or removes them with a leading `-`:

```toml
[networks.registration]
capabilities = ['draft/event-playback', '-draft/chathistory']
```

In `/session`, under `caps`, enabled capabilities are green, and wanted capabilities that aren't enabled are red.

### SASL

```toml
[networks.sasl]
automatic = ['PLAIN', 'backup']

[[networks.sasl.credentials]]
mechanism = 'PLAIN'
username = 'mynick'
password.command = 'pass'
password.arguments = ['show', 'libera']

[[networks.sasl.credentials]]
name = 'backup'
mechanism = 'EXTERNAL'
```

`credentials` is a list of named credentials. A credential's `name` defaults to its `mechanism`.

`automatic` lists credential **names** to use at registration. They are tried in order, skipping any whose mechanism the server doesn't advertise, and the first that succeeds ends the list. A name that matches no credential fails the load. Without `automatic`, SASL happens only when you run `/sasl`.

`/sasl <name>` authenticates with one credential. `/sasl` alone tries the `automatic` list, or the first credential when there is none.

| Field | Meaning |
|---|---|
| `name` | The name used in `automatic` and `/sasl`. Defaults to `mechanism`. |
| `mechanism` | Required. The SASL mechanism, from the list below. A field it needs that is missing fails when the credential is used. |
| `username` | The authentication identity. |
| `password` | A [secret](#secrets): the password, or the passphrase of `key`. |
| `key` | The [private key](#private-keys) for the challenge mechanisms. |
| `authzid` | The authorization identity, to log in as someone else when the server allows it. |

Mechanisms and what each needs:

| Mechanism | Needs |
|---|---|
| `PLAIN` | `username`, `password` |
| `EXTERNAL` | nothing; the server uses the TLS client certificate |
| `SCRAM-SHA-1`, `SCRAM-SHA-256`, `SCRAM-SHA-512` | `username`, `password` |
| `ECDSA-NIST256P-CHALLENGE` | `username`, `key` (PEM) |
| `ECDH-X25519-CHALLENGE` | `username`, `key`: PEM, or the raw 32-byte private key in base64 |
| `ANONYMOUS` | `username` (sent as the trace text) |
| `AUTHCOOKIE` | `username`, `password`, `authzid` |

#### Making keys and certificates

`/key_new TYPE FILE` makes a private key and writes it to `FILE`, which must not exist yet, with its public key after it. It asks for a password to encrypt the key with; an empty one leaves it unencrypted. `TYPE` is one of:

| Type | Key | For |
|---|---|---|
| `ec:CURVE` | ECDSA on the named curve, as `ec:P-256` | `ec:P-256` for `ECDSA-NIST256P-CHALLENGE` |
| `x25519`, `x448` | key agreement | `x25519` for `ECDH-X25519-CHALLENGE` |
| `ed25519`, `ed448` | EdDSA | a client certificate |
| `ml-dsa:SET` | ML-DSA (FIPS 204) with parameter set `44`, `65` or `87`, as `ml-dsa:65`; needs OpenSSL 3.5 | a client certificate, where the server's TLS takes one |
| `rsa:BITS` | RSA of the given size, as `rsa:4096` | an operator `'challenge'` key, or a client certificate |

`/cert_new KEYFILE CERTFILE` makes a self-signed client certificate for the key in `KEYFILE`, asking for its password if it has one, and writes the certificate alone to `CERTFILE`. Use it with `client_cert.file = 'CERTFILE'` and `client_key.file = 'KEYFILE'`, and an `EXTERNAL` credential. An X25519 or X448 key can't sign one.

`/key_show FILE [METHOD]` shows what to register for a key or certificate, in the detail pane and as a log line that opens it. It reads a certificate from the file if there is one, else a public key, else the private key, asking for its password. Without a method it shows the public key, as PEM for an ircd's configuration, and for a P-256 or X25519 key the NickServ `SET PUBKEY` or `SET X25519-PUBKEY` command. With a method it shows the fingerprint services know the certificate by, and its NickServ `CERT ADD` command. The method is the one the network's ircd uses, named as solanum's `certfp_method` names it:

| Method | Fingerprint | Used by |
|---|---|---|
| `sha1` | SHA-1 of the certificate | OFTC (hybrid always uses it) |
| `sha256` | SHA-256 of the certificate | |
| `sha512` | SHA-512 of the certificate | Libera.Chat |
| `spki_sha256` | `SPKI:SHA2-256:` and SHA-256 of the public key | solanum's example configuration |
| `spki_sha512` | `SPKI:SHA2-512:` and SHA-512 of the public key | |

A certificate's fingerprint is in upper case, as hybrid writes it; an SPKI one is in lower case, as solanum writes it. An SPKI fingerprint needs only the key, so it can be read from a key file, and it stays the same when a new certificate is made for the same key.

While connected with a certificate, `/msg NickServ CERT ADD` alone adds the fingerprint the network sees, on networks whose services are atheme.

### Becoming an operator

`[networks.oper]` works like [SASL](#sasl): a list of named credentials, and the names to log in with at registration.

```toml
[networks.oper]
automatic = ['challenge']

[[networks.oper.credentials]]
mechanism = 'challenge'
username = 'opername'
key.file = 'challenge.pem'
password.prompt = 'challenge key password'

[[networks.oper.credentials]]
name = 'backup'
mechanism = 'password'
username = 'opername'
password = { command = 'pass', arguments = ['show', 'oper'] }
```

`automatic` lists credential names, tried in order right after registration until one makes you an operator. A name that matches no credential fails the load. Without `automatic`, nothing is tried until you run `/oper`.

| Field | Meaning |
|---|---|
| `name` | The name used in `automatic` and `/oper`. Defaults to `mechanism`. |
| `mechanism` | Required. How to log in: `'password'` with OPER; `'challenge'` with CHALLENGE, using an RSA key, in the form the network's [`ircd`](#network-settings) uses. |
| `username` | Required. The operator name. |
| `password` | With `'password'`, required: a [secret](#secrets) sent with OPER. With `'challenge'`, a secret that decrypts `key`. |
| `key` | With `'challenge'`, required: the [private key](#private-keys), usually `key.file`. |

`/oper <name>` logs in with one credential. `/oper` alone tries the `automatic` list, or the first credential when there is none. It works on any network, with or without the `oper` feature. After you become an operator, the `snotice` feature sets the [snomask](#network-settings).

### Buffers

Each `[[networks.buffers]]` entry names a channel or nick and sets how its buffer behaves. A buffer without an entry has the defaults.

A private message to you from someone without a buffer goes to the network's `*inbox*` buffer, which holds messages from every such sender. A stranger's message asks the server for nothing: no chat history and no MONITOR. The inbox takes no lines of your own. A nick gets a buffer of its own when you open one, with `/talk`, `/msg` or a message you send them from another client, and then its messages move out of the inbox into it, unseen as they were, and its history and presence (MONITOR) follow. A nick with a `[[networks.buffers]]` entry, such as `NickServ`, always gets its own buffer. Closing a nick's buffer sends their later messages to the inbox again.

| Field | Default | Meaning |
|---|---|---|
| `name` | | Required. The channel or nick, matched with the network's casemapping. Two entries can't name the same buffer. |
| `join` | `false` | JOIN the channel after every registration, so also after each reconnect. The channels to join go as many to a line as fit, in the order of the entries. Leave it out for a channel a bouncer joins for you, or for a nick. A new connection also rejoins the channels you were in when the last one ended, configured or not, and sets you away again if you were. Closing a channel's buffer, even while disconnected, leaves it out, and so does parting it while disconnected (`/part`). |
| `key` | none | The channel key (`+k`) to join with. A key you joined with later, or one set while you are in the channel, takes its place until you leave. |
| `mention.patterns`, `mention.regexes` | | The buffer's own mention patterns and regular expressions, as in the [top-level table](#mention). See below. |
| `activity` | `true` | With `false`, only mentions mark the buffer unseen. Other messages are still stored. |
| `label` | the first free one | The buffer's key in the jump pane (`j` in the buffer view): one letter or digit. No other buffer gets that key, even while this buffer isn't open. Two entries can't have the same label. With `false`, the buffer has no key, but you can still click it. |
| `hidden` | `false` | Leave the buffer out of the jump pane. It still has a label, and typing that label in the jump pane still goes to the buffer. With `label = false` as well, the buffer can't be reached from the jump pane at all. |

Other people's messages mark their buffer unseen (`+`, yellow); joins, parts and your own lines don't. A mention marks it `!` in magenta instead: M-a goes to it first, and it can send a [notification](#notifications). In a channel, a mention is a message matching the [mention patterns](#mention). In a private buffer, a mention is a message addressed to your nick, other than a CTCP request such as VERSION (an action is a mention). A message to a broadcast mask, or to a nick you no longer have, is not. Whether a private buffer is marked doesn't depend on the network and top-level mention patterns.

In the buffer, a magenta ▸ marks each message whose text matches the buffer's mention patterns (its own, else the network's or the top-level ones), in private buffers too. A private message addressed to you marks its buffer, but not the message unless its text matches.

A buffer's own `mention.patterns` or `mention.regexes` replace those rules for that buffer, in a channel or a private buffer. Setting either one replaces both lists:

- `patterns = []`: nothing in the buffer is a mention.
- `patterns = ['']`: every message is a mention.

```toml
[[networks.buffers]]
name = '#busy'
join = true
activity = false
label = false

[[networks.buffers]]
name = '#alerts'
join = true
mention.patterns = ['']

[[networks.buffers]]
name = 'somebot'
mention.patterns = []
activity = false
hidden = true
```

`#busy` is marked only by mentions, every message in `#alerts` is a mention, and `somebot`'s messages never mark its buffer.

### Hide rules

The buffer view leaves out the messages that hide rules hide. M-h shows them in the buffer shown, and again hides them. Each buffer keeps its own setting while you switch between buffers, and its mode reads `show` while it shows them. Bringing a hidden message into view, as a click on a reply does, shows them too. `/filter` searches every message, hidden or not.

Each `[[networks.hide]]` entry is a rule. They are tried in order and the first that matches decides. After them come built-in rules that hide joins, parts, quits, nick changes, account changes and host changes. A rule with `action = 'show'` overrides the rules after it, the built-in ones included.

A rule with `action = 'discard'` keeps the messages it matches out of buffers altogether: they aren't stored, not even in the inbox, and they are left out of chat history too. A CTCP request it discards gets no reply. The console still shows them, so it is the place to look when a discarding rule seems to match too much.

| Field | Matches |
|---|---|
| `buffer` | The buffer the message is placed in: a channel or a nick, in any case the network's casemapping allows. A private message in the inbox matches by its sender, the buffer it would have. |
| `nick` | The sender's nick, in any case. |
| `account` | The sender's account, in any case, from the message's `account` tag. A message without one never matches. |
| `command` | The IRC command, in capitals: `PRIVMSG`, `NOTICE`, `WALLOPS`, `OPERWALL`, `JOIN`, `PART`, `KICK`, `TOPIC`, `MODE`, `QUIT`, `NICK`, `ACCOUNT`, `CHGHOST`, or a channel error's numeric by its digits, such as `'474'`. A command that never reaches a buffer fails the load. |
| `pattern` | The text of a PRIVMSG or NOTICE, as a Lua pattern. |
| `regex` | The text of a PRIVMSG or NOTICE, as a PCRE2 regular expression, matched as written: `(?i)` ignores case. A configuration with one fails to load without `rex_pcre2`. |
| `action` | What to do with a matching message: `'hide'`, the default, `'show'` or `'discard'`. |

Each matching field takes one string or a list of them, and a list matches when any of its entries does. A rule matches when every field it has matches. It must have at least one, can't have both `pattern` and `regex`, and fails the load with a pattern or regex that doesn't compile. A rule that could never match fails the load too: one with an empty list, a `nick` or `account` holding `!`, `@`, `*`, `?`, a comma or a space (they are matched exactly, not as masks), or a `pattern` or `regex` with a `command` list that has neither PRIVMSG nor NOTICE.

The text `pattern` and `regex` see has its IRC formatting removed, and an action (`/me`) is seen without its CTCP framing. They never match other commands, such as the reason of a PART or QUIT.

A hidden message is kept in its buffer. It never marks the buffer unseen and is never a mention, so it sends no notification. A hidden private message from someone new goes to the inbox, which shows it only with M-h; discard such messages instead. Your own messages are never hidden or discarded. The message's detail pane names the rule that decided it, such as `networks.libera.hide.1`.

```toml
[[networks.hide]]
buffer = '#libera-audit'
nick = 'OperServ'
pattern = '^KLINE:EXPIRE:'

[[networks.hide]]
buffer = '#project'
nick = ['ci-bot', 'deploy-bot']

[[networks.hide]]
buffer = '#small'
command = ['JOIN', 'PART', 'QUIT']
action = 'show'
```

A message is decided as it reaches its buffer, including from chat history. A QUIT or NICK reaches each buffer of a channel the user was in, so a rule naming one buffer can hide it there and not in the others. A reload changes how later messages are decided, not the ones already kept.

### Mentions and watches

`[networks.mention]` takes `patterns` and `regexes` like the [top-level table](#mention) and replaces the top-level ones for this network. A [buffer's own](#buffers) replace both.

`[[networks.watches]]` are patterns that highlight the connections whose server notices match, on networks with the `snotice` feature:

| Field | Default | Meaning |
|---|---|---|
| `pattern` | | Required. A PCRE2 regular expression when `rex_pcre2` is installed, otherwise a Lua pattern. `/client` shows which, under `filters`. A pattern without capital letters ignores case. One that doesn't compile fails the load, and so does a Lua pattern that repeats more than two items with `*`, `+` or `-`. |
| `color` | | The highlight color: `black`, `red`, `green`, `yellow`, `blue`, `magenta`, `cyan` or `white`. |
| `beep` | `false` | Ring the bell on a match. |
| `flash` | `false` | Flash the screen on a match. |
| `active` | `true` | With `false`, the watch is listed but doesn't match. |

The watches view lists watches with their hit counts. `/addwatch 'pattern' [color] [[no]beep] [[no]flash]` adds a watch, its options in any order, and `/editwatch number` changes one: while you type it, the placeholders show the watch's settings. Watches added with `/addwatch` are kept alongside configured ones. On reload, configured watches are replaced and keep their hit counts. `/savewatches` writes the network's watches as they are now into its `[[networks.watches]]`: configured ones as edited, toggled or deleted, and the ones added since. See [Changes hub makes to the file](#changes-hub-makes-to-the-file).

### The servers file

`servers_file` names a TOML file (found as [Paths](#paths) describes) named `*.toml`, describing the network's servers. It is read when the configuration loads. A file that can't be read or parsed, or has a field of the wrong type or one the schema doesn't know, stops the load. All keys are optional:

```toml
primary_hub = 'hub.example'   # topology: the root of the link tree
flags = ['+']                 # rotation labels shown in the load views' Flags column
kline_tags = ['tagged']       # oper: tags to choose from

kline_reasons = [             # oper: reasons to choose from
  { name = 'spam', reason = 'Spamming is not allowed' },
]

[servers]
'alpha.example' = {
  alias = 'al',               # short name in the connection views
  region = 'EU',              # a label in `regions`
  ipv4 = '192.0.2.1',         # addresses checked against DNS rotations
  ipv6 = '2001:db8::1',
  expect = ['+'],             # which of `flags` the server should be in
}

[regions]                     # rotation hostnames, looked up every 30 s
EU = { hostname = 'eu.irc.example', color = 'green' }

[net_tracks]                  # snotice: address ranges counted in netcount
docs = ['192.0.2.0/24', '2001:db8::/32']
```

| Field | Meaning |
|---|---|
| `primary_hub` | The server at the root of the link tree, for the `topology` feature. |
| `flags` | Rotation labels, shown in the load views' Flags column. |
| `kline_tags` | Tags to choose from when staging a K-Line, for the `oper` feature. |
| `kline_reasons` | Reasons to choose from when staging a K-Line, in order. |
| `kline_reasons.name` | Required. What the reason is listed as. |
| `kline_reasons.reason` | Required. The reason sent with the K-Line. |
| `servers` | The network's servers, by name. |
| `servers.alias` | A short name for the server in the connection views. |
| `servers.region` | The server's region: a label in `regions`. |
| `servers.ipv4`, `servers.ipv6` | The server's addresses, checked against the DNS rotations. |
| `servers.expect` | Which of `flags` the server should be in. |
| `regions` | The DNS rotations, by label. |
| `regions.hostname` | The rotation's hostname, looked up every 30 seconds. |
| `regions.color` | The color of the label in the load views. |
| `net_tracks` | Address ranges counted in the netcount view, by name, for the `snotice` feature. |

Server names contain dots, so they are quoted keys. An inline table may span lines (TOML 1.1), as `alpha.example` does here, or sit on one.

[tests/hub/fixtures/servers.toml](../tests/hub/fixtures/servers.toml) uses every key.

## Secrets

Fields that hold passwords, keys or certificates accept a secret, which is one of:

| Form | Value |
|---|---|
| `'text'` | The string itself. |
| `{ file = 'path' }` | The contents of the file (see [Paths](#paths)), without its final line break. |
| `{ command = 'program', arguments = [...] }` | The program's output, as described below. |
| `{ prompt = 'label' }` | Asked for in the input line when needed, showing the network and label. Esc aborts it. |

A `command` secret has these fields:

| Field | Default | Meaning |
|---|---|---|
| `command` | | Required. The program to run. |
| `arguments` | none | Its arguments, passed as they are, with no shell. |
| `multiline` | `false` | Use all of the output, as for a PEM key, rather than only its first line. |
| `use_tty` | `false` | Share snowcone's terminal with the program as its standard input, for helpers that ask for a passphrase. One such program has the terminal at a time; the others wait their turn. Otherwise its standard input is empty. Its output is still captured. |

A command that exits with a non-zero status fails that secret, and the failure is logged with its error output.

Secrets are resolved each time they are needed and are never stored. Those for the connection, registration (`password`) and automatic SASL are all resolved before connecting, so a prompt never holds an open connection; oper secrets are resolved at login. A prompt or command is therefore asked again on each reconnect.

In TOML, dotted keys keep these short:

```toml
password.file = '/etc/snowcone/server.pass'
password.prompt = 'Operator password'
password = { command = 'security', arguments = ['find-generic-password', '-s', 'irc', '-w'] }
```

### Private keys

A field that holds a private key (`client_key`, and `key` in SASL and `oper` credentials) takes a secret holding its PEM text, or a key in an OpenSSL store:

```toml
key.store = 'pkcs11:token=mytoken;object=oper'
```

`store` is the key's name in an OpenSSL store, such as a `pkcs11:` URI. The store is opened with the credential's `password`, or the layer's `client_password`, when one is given.

## Reloading

`/reload` (or SIGUSR1) reads the configuration file and the servers files again, and loads new code, without dropping connections.

`/reload FILE` switches to another configuration file, found as [Paths](#paths) describes for commands. Once it loads, every later `/reload` and SIGUSR1 reads it too, until another file is given. A file that fails to load isn't remembered. The configuration directory stays the same, and command-line overrides still apply. `/client` shows the file in use under `code`, as `config`.

- **Networks:**
  - A network added to the file connects if `autoconnect` allows.
  - A network removed from the file disconnects.
  - `autoconnect` matters only for a network the reload adds. Changing it on a network already there neither connects nor disconnects it; use `/connect`, `/disconnect` or `/shelve`.
- **Settings that apply at once:** `ircd`, `features`, `reconnect`, `rate_limit`, `reclaim_nick`, `quit_message`, `mention`, `watches`, `hide` (for messages that arrive afterwards), the `mention`, `activity`, `label` and `hidden` of `buffers`, the servers file and the top-level tables. Messages already received keep how they counted.
- **Settings that wait for the next time you become an operator:** `snomask`, and the snomask modes a change of `ircd` implies. `oper` credentials are used by the next `/oper`, and `oper.automatic` at the next registration.
- **Settings that wait for a new connection:** `join` and `key` in `buffers`; hub doesn't join or part channels on a reload. A change to `socket`, `layers`, `websocket`, `identity`, `registration` or `sasl` marks the network `restart pending: /reconnect` in `/networks` and `/session` until you reconnect.

A configuration that fails to load leaves the running one in place. The error is logged, hub switches to `/status` to show it, and `/client` shows `last load` with the time, `failed:` and the error under `code`.

## Changes hub makes to the file

Some commands change the configuration file and then reload it: `/savewatches`, and `/config save`, which saves the changes `/set` and `/unset` stage. While changes are staged, `/savewatches` is refused until they are saved or discarded, since it would change the file they were staged on.

A [command-line override](#the-file) applies over the file at every load, so a setting it covers loads as the override has it, whatever the file says. `/set` and `/unset` say when an override covers what they change, or part of it, and the pane marks each setting an override covers with `override`.

`/set KEY.PATH value` stages a change. It names the setting and reads the value as a [command-line override](#the-file) does: `/set networks.libera.quit_message 'back soon'`. `/unset KEY.PATH` stages removing a setting, as the pane's `x` does. A list entry is named as in an override, and when one is removed, the entries after it move up. A required setting can be removed, to be given again before saving, but not one that says what kind an entry is, such as a layer's `type`: remove the entry instead. Tab completes the path a key at a time, from the schema and the file with the staged changes applied, and after the path it offers the value set now, a table or list written inline, the default, and `true` and `false` or the words the setting takes. A secret's value is offered too, since Tab is asking for it. Each change is checked against the schema as it is staged, but for settings it holds that are required. The whole file is checked only when it is saved, so a change that needs another before it loads, such as a server's `host` and `port`, can be made in steps.

A setting of several forms that isn't set yet takes the form of the key you set in it: `/set networks.libera.socket.host irc.libera.chat` starts a TCP socket, and `socket.path` a UNIX one; `registration.password.command` starts a secret run by a command. To change a setting's form, remove it first. Setting a field of the entry after a list's last adds that entry: `/set networks.libera.buffers.3.name '#snowcone'`. In a list of several kinds, set the field that says the kind first, as `/set networks.libera.layers.1.type socks5`, then the rest: `layers.1.host`, `layers.1.port`.

`/config` shows the file in the detail pane, with the staged changes applied and their settings in yellow. A list entry is compared with the file's entry it is, wherever it has moved, so taking out or moving one doesn't mark the ones after it. A move counts as one change, to the list's order:

- A setting with a few choices shows them, and a click on one stages it.
- `edit` puts `/set` with the current value in the input line, to change and run. A list of values, such as `mention.patterns`, has a row for each, and its `+add` puts `/set` of one more in the input line.
- A secret shows its [form](#secrets). Its text shows as `hidden`, and `edit` puts it in the input line. One that isn't set has a `+` chip for each form. A form that is a table shows its own settings, such as a command's `arguments` and `multiline`. For another form, remove the secret with `x` and add it again.
- A `socket` that isn't set has `+tcp` and `+unix`, each adding that kind, open to be filled in. For the other kind, remove it with `x` and add it again.
- `x` stages removing a setting or list entry, and `↑` and `↓` move an entry a place, as to put a proxy layer before the TLS layer that goes through it. A `+` chip adds an entry of each kind the list takes, open to be filled in.
- `diff` shows the lines of the file the changes alter, a secret's text as `(hidden)`, or `(hidden, changed)` where the changes change it. `?` shows what each setting is for, and the overrides that cover it.

`/config save` (or the pane's `save`) writes the changes, and `/config discard` drops them. Changes that undo each other leave nothing to save. The changes hold for the file, and its text, they were staged on. If the file changes outside hub, or `/reload FILE` switches to another one, they are refused until discarded, since an entry's number could then mean another entry. The new file is checked first, as a reload would load it, command-line overrides included. One that wouldn't load is not written, and the command fails. An override that no longer applies, such as one naming a network by an id the changes rename, fails the save and is named as a command-line override. The new file replaces the old whole, so a failed write leaves the old one as it was. It keeps the old file's permissions, and a symlink still points to it. A file that isn't writable is not saved over.

What it keeps, and what it doesn't:

- Keys stay in their order, and tables, arrays of tables, dotted keys and inline tables keep their form. A value hub doesn't change keeps how it was written. A changed string keeps its quotes when they can hold the new text, and takes double quotes when they can't. A changed number is written plainly, in decimal. A key hub adds goes after the ones already there.
- A table's `[header]` is left out when nothing is under it but other tables' headers and it has no comment, as `[plugins]` above `[plugins.custom]`. The file means the same without it.
- A comment block stays when it sits directly above a key or a table's header. A comment at the end of a line moves to its own line above it. A secret given in another form keeps the comment above it.
- A comment separated from what follows by a blank line is dropped, and so is a comment at the end of the file.
- Spacing is made regular: a blank line between tables, one space each side of `=`, inline tables as `{a = 1}`, and quoted keys in double quotes.

Hub doesn't change the servers files.
