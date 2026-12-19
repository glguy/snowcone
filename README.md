# Snowcone - solanum server notice console and chat client

Snowcone is a terminal IRC client for network operators. It is the
solanum server-notice console, with its ban workflow, and a relaxed chat
client, on any number of networks at once. Its code and configuration
reload without dropping a connection.

- Chat on several networks at once, with buffers, mentions, chat history,
  hide rules and spell checking.
- Watch who connects and leaves across a network, with filters, structured
  queries and watches that beep or flash.
- Stage a K-Line from a connection, see how many users it would hit, and
  send it only when you confirm.
- Extend it with Lua plugins that add commands, views and HTTP listeners.

## The handbook

Everything else is in the handbook: installing, a first configuration, a
tour of the screen, guides, and a reference of every setting and command.

- Online: <https://glguy.github.io/snowcone/>
- In the source: [docs/](docs/modules/ROOT/pages/index.adoc), which builds
  with `npm run build` in `docs/` (see "Building the handbook" in its
  Internals part).

## Quick start

On macOS with Homebrew (the handbook has Debian too):

```sh
brew install cmake ninja pkg-config lua luarocks ncurses openssl
luarocks install penlight
cmake --preset arm-mac
cmake --build --preset arm-mac --target install
```

Then write `~/.config/snowcone/hub.toml`:

```toml
[ui]
profile = 'chat'

[[networks]]
id = 'libera'

[networks.socket]
type = 'tcp'
host = 'irc.libera.chat'
port = 6697

[[networks.layers]]
type = 'tls'

[networks.identity]
nick = 'mynick'
```

and run `out/install/arm-mac/bin/snowcone`. `/talk #channel` joins a
channel, `?` lists the keys that work where you are, and `/quit` exits.
