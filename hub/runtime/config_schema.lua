-- Configuration schema. Every connection setting is per network, under
-- [[networks]]. Checks for spaces and line breaks are schema constraints.
--
-- Besides what hub/lib/schema.lua checks, a schema may say:
--   doc      what the field is for, in one line; the config pane shows it
--   default  the value an omitted field has, where it is a plain value
--   secret   true for a secret, its text hidden in the config pane until
--            asked for, by [edit] or Tab
--   label    on each oneOf alternative, the name it is offered by
-- The handbook's configuration reference is made from these by
-- docs/gen/reference.lua, which adds what its notes files say.

local M = {}

-- Copy of a schema with more keys set
local function with(schema, extra)
    local copy = {}
    for k, v in pairs(schema) do copy[k] = v end
    for k, v in pairs(extra) do copy[k] = v end
    return copy
end

-- The set of a list's names, for a string schema's `values`
local function set_of(list)
    local set = {}
    for _, name in ipairs(list) do set[name] = true end
    return set
end

local function table_(fields, doc)
    return {type = 'table', fields = fields, doc = doc}
end

local function required_table(fields, doc)
    return {type = 'table', required = true, fields = fields, doc = doc}
end

local function array(elements, doc)
    return {type = 'table', elements = elements, doc = doc}
end

-- A table of any keys whose values all match one schema
local function assocs(values, doc)
    return {type = 'table', assocs = values, doc = doc}
end

-- No spaces, line breaks or NUL: a single IRC parameter
local word <const> = '^[^\n\r\x00 ]+$'
-- A word not starting with ':': a parameter that may come before others
local middle <const> = '^[^\n\r\x00 :][^\n\r\x00 ]*$'
-- No line breaks or NUL: may be the last IRC parameter
local line <const> = '^[^\n\r\x00]*$'

--- The colors a watch or region can have, as drawing names them
M.colors = {
    black = true, red = true, green = true, yellow = true,
    blue = true, magenta = true, cyan = true, white = true,
}

-- A TCP port number. 0 is excluded: it is not a usable port.
local function required_port(doc)
    return {type = 'number', integer = true, minimum = 1, maximum = 65535, required = true, doc = doc}
end

local command_schema <const> = table_ {
    command   = {type = 'string', required = true, pattern = '.', expected = 'a program',
                 doc = 'The program to run.'},
    arguments = array({type = 'string'}, 'Its arguments, passed as they are, with no shell.'),
    multiline = {type = 'boolean', default = false,
                 doc = 'Use all of the output, as for a PEM key, rather than only its first line.'},
    use_tty   = {type = 'boolean', default = false,
                 doc = "Share snowcone's terminal with the program as its standard input, "
                    .. 'for helpers that ask for a passphrase.'},
}
command_schema.label = 'command'

local prompt_schema <const> = table_ {
    prompt = {type = 'string', required = true, pattern = '.', expected = 'a label',
              doc = 'Asked for in the input line when needed, showing the network and label.'},
}
prompt_schema.label = 'prompt'

local file_schema <const> = table_ {
    file = {type = 'string', required = true, pattern = '.', expected = 'a path',
            doc = 'The contents of the file (see Paths), without its final line break.'},
}
file_schema.label = 'file'

-- A secret: the text itself, or where to get it
local function password(string_schema, doc, required)
    return {
        required = required,
        secret = true,
        doc = doc,
        oneOf = {with(string_schema, {label = 'text'}), command_schema, prompt_schema, file_schema},
    }
end

--- A secret of any text, as a plugin's settings hold one (api.secret)
M.secret = password({type = 'string'}, 'A secret: the text itself, or where to get it.')

local line_string <const> = {type = 'string', pattern = line}

-- A private key: a secret holding its text, or the name of a key in an
-- OpenSSL store, such as a pkcs11: URI
local function private_key(doc, required)
    return {
        required = required,
        secret = true,
        doc = doc,
        oneOf = {
            {type = 'string', label = 'text'}, command_schema, prompt_schema, file_schema,
            with(table_ {
                store = {type = 'string', pattern = '.', expected = 'a store name', required = true,
                         doc = "`store` is the key's name in an OpenSSL store, such as a `pkcs11:` URI."},
            }, {label = 'store'}),
        },
    }
end

local identity_fields <const> = {
    nick     = {type = 'string', pattern = word, required = true,
                doc = 'The nick to register with, and the one `reclaim_nick` takes back.'},
    user     = {type = 'string', pattern = middle, doc = 'The username sent in USER.'},
    realname = {type = 'string', pattern = '^[^\n\r\x00]+$', doc = 'The real name sent in USER.'},
    bot      = {type = 'boolean', default = false, doc = 'Mark the connection as a bot'},
}

-- The socket a connection starts with: TCP or SCTP to a host and port, or
-- a local (UNIX domain) socket at a path, told by its type. SCTP only
-- where snowcone.sctp says it is built (config.lua checks).

local socket_type_doc <const> = "The socket's `type` says what it is: `'tcp'`, `'sctp'` or `'unix'`."

-- That it is an address is for config.lua to check
local local_address_schema <const> = {
    type = 'string', pattern = '.', expected = 'an IP address',
    doc = "The IP address of this host's to connect from.",
}

local tcp_socket <const> = table_ {
    type = {type = 'string', pattern = '^tcp$', required = true, doc = socket_type_doc},
    host = {type = 'string', pattern = '.', expected = 'a host name', required = true,
            doc = 'The hostname or address to connect to.'},
    port = required_port 'The TCP port.',
    local_address = local_address_schema,
}
tcp_socket.label = 'tcp'

local sctp_socket <const> = table_ {
    type = {type = 'string', pattern = '^sctp$', required = true, doc = socket_type_doc},
    host = {type = 'string', pattern = '.', expected = 'a host name', required = true,
            doc = 'The hostname or address to connect to.'},
    port = required_port 'The SCTP port.',
    local_address = local_address_schema,
}
sctp_socket.label = 'sctp'

local unix_socket <const> = table_ {
    type = {type = 'string', pattern = '^unix$', required = true, doc = socket_type_doc},
    path = {type = 'string', pattern = '.', expected = 'a path', required = true,
            doc = 'The path of the UNIX domain socket.'},
}
unix_socket.label = 'unix'

local socket_schema <const> = {
    required = true,
    doc = 'Where the socket connects: a host and port over TCP or SCTP, or a UNIX domain socket.',
    oneOf = {tcp_socket, sctp_socket, unix_socket},
}

-- What is sent before registering: PASS and the capabilities to request
local registration_schema <const> = table_({
    capabilities = array({type = 'string', pattern = word}, 'Changes to the requested capabilities'),
    username     = {type = 'string', pattern = '^[^\n\r\x00:]*$',
                    doc = 'With `password`, PASS sends `username:password`.'},
    password     = password(line_string, 'The server password, sent with PASS before registration.'),
}, 'What is sent before registering: a server password, and changes to the capabilities requested.')

local layer_type_doc <const> =
    "Each layer's `type` says what it is: `'tls'`, `'socks4'`, `'socks5'` or `'http'`."
local proxy_host_schema <const> = {
    type = 'string', pattern = '^[^\x00-\x20\x7f]+$', expected = 'a host name', required = true,
    doc = 'The host to reach through the proxy: a hostname or address.',
}
local proxy_port_schema <const> = required_port 'The port to reach through the proxy.'
local proxy_username_doc <const> = 'The username to authenticate with.'
local proxy_password_doc <const> = 'A secret: the password to authenticate with.'
local proxy_resolve_schema <const> = {
    type = 'string', values = {proxy = true, client = true}, default = 'proxy',
    doc = "Where `host`'s name is resolved: `'proxy'` sends the name, `'client'` sends an address resolved here.",
}

-- RFC 1929: a username and password of 1 to 255 bytes; the native layer
-- refuses longer ones, and a resolved secret is checked when connecting
local non_empty <const> = {type = 'string', pattern = '.', expected = 'a non-empty string'}

-- SOCKS4 sends an empty user ID and has no password
local socks4_layer <const> = table_ {
    type    = {type = 'string', pattern = '^socks4$', required = true, doc = layer_type_doc},
    host    = proxy_host_schema,
    port    = proxy_port_schema,
    resolve = proxy_resolve_schema,
}
socks4_layer.label = 'socks4'

local socks5_layer <const> = table_ {
    type     = {type = 'string', pattern = '^socks5$', required = true, doc = layer_type_doc},
    host     = proxy_host_schema,
    port     = proxy_port_schema,
    username = with(non_empty, {doc = proxy_username_doc}),
    password = password(non_empty, proxy_password_doc),
    resolve  = proxy_resolve_schema,
}
socks5_layer.label = 'socks5'

-- RFC 7617: the user-id ends at the first colon, so it can't contain one
local http_layer <const> = table_ {
    type     = {type = 'string', pattern = '^http$', required = true, doc = layer_type_doc},
    host     = proxy_host_schema,
    port     = proxy_port_schema,
    username = {type = 'string', pattern = '^[^:]*$', expected = 'no colon', doc = proxy_username_doc},
    password = password({type = 'string'}, proxy_password_doc),
    resolve  = proxy_resolve_schema,
}
http_layer.label = 'http'

local tls_layer <const> = table_ {
    type            = {type = 'string', pattern = '^tls$', required = true, doc = layer_type_doc},
    client_cert     = password({type = 'string'}, 'The client certificate, as PEM text.'),
    client_key      = private_key 'The private key: PEM text, or a key in an OpenSSL store.',
    client_password = password({type = 'string'},
                               'A secret that decrypts an encrypted `client_key`, or unlocks a stored one.'),
    verify_host     = {type = 'string', doc = "The name the server's certificate must match"},
    sni_host        = {type = 'string', doc = 'The server name sent in the handshake'},
    alpn            = array({type = 'string'}, 'Protocol names to offer with ALPN, in order.'),
    pin             = {type = 'string', pattern = '^[%w%-]+:%x+$',
                       expected = 'a digest name, a colon and hex digits, as sha256:HEX',
                       doc = "The server's key, as a digest of its public key: `sha256:HEX`"},
}
tls_layer.label = 'tls'

local layers_schema <const> = array({oneOf = {socks4_layer, socks5_layer, http_layer, tls_layer}},
    'Layers wrap the socket in order.')

-- IRC over a WebSocket, on top of every layer. Sent in the HTTP request
-- that opens it, so no spaces or control characters
local websocket_schema <const> = table_({
    host   = {type = 'string', pattern = '^[^%c ]+$', expected = 'no spaces or control characters',
              doc = 'The `Host` header.'},
    path   = {type = 'string', pattern = '^/[^%c ]*$', default = '/',
              expected = "a path starting with '/', without spaces or control characters",
              doc = 'The path to request.'},
    origin = {type = 'string', pattern = '^[^%c ]+$', expected = 'no spaces or control characters',
              doc = 'The `Origin` header.'},
    subprotocols = array({type = 'string', values = {['binary.ircv3.net'] = true, ['text.ircv3.net'] = true}},
        'The IRCv3 subprotocols to offer, in order of preference'),
}, 'With this table, IRC is carried over a WebSocket, as the IRCv3 WebSocket specification describes.')

local credentials_doc <const> = 'A list of named credentials.'

-- Operator logins, named like SASL credentials: OPER with a password,
-- or CHALLENGE with an RSA key
local oper_name <const> = {type = 'string', doc = 'The name used in `automatic` and `/oper`.'}
local oper_mechanism_doc <const> = 'How to log in'
local oper_username <const> = {type = 'string', required = true, pattern = middle, doc = 'The operator name.'}
local oper_schema <const> = table_ {
    automatic = array({type = 'string'},
        '`automatic` lists credential names, tried in order right after registration until one makes you an operator.'),
    credentials = array({oneOf = {
        with(table_ {
            name      = oper_name,
            mechanism = {type = 'string', pattern = '^password$', required = true, doc = oper_mechanism_doc},
            username  = oper_username,
            password  = password(line_string, 'A secret sent with OPER.', true),
        }, {label = 'password'}),
        with(table_ {
            name      = oper_name,
            mechanism = {type = 'string', pattern = '^challenge$', required = true, doc = oper_mechanism_doc},
            username  = oper_username,
            key       = private_key('The private key, usually `key.file`.', true),
            password  = password({type = 'string'}, 'A secret that decrypts `key`.'),
        }, {label = 'challenge'}),
    }}, credentials_doc),
}

--- The SASL mechanisms hub/net/sasl speaks, which a test keeps in step
M.sasl_mechanisms = {
    'PLAIN', 'EXTERNAL', 'SCRAM-SHA-1', 'SCRAM-SHA-256', 'SCRAM-SHA-512',
    'ECDSA-NIST256P-CHALLENGE', 'ECDH-X25519-CHALLENGE', 'ANONYMOUS', 'AUTHCOOKIE',
}

local sasl_schema <const> = table_ {
    automatic = array({type = 'string'}, '`automatic` lists credential names to use at registration.'),
    credentials = array(table_ {
        name      = {type = 'string', doc = 'The name used in `automatic` and `/sasl`.'},
        mechanism = {type = 'string', required = true, values = set_of(M.sasl_mechanisms),
                     doc = 'The SASL mechanism, from the list below.'},
        username  = {type = 'string', doc = 'The authentication identity.'},
        password  = password({type = 'string'}, 'A secret: the password, or the passphrase of `key`.'),
        key       = private_key 'The private key for the challenge mechanisms.',
        authzid   = {type = 'string',
                     doc = 'The authorization identity, to log in as someone else when the server allows it.'},
    }, credentials_doc),
}

-- Lua patterns and PCRE2 regular expressions; chat/config.lua checks that
-- they compile
local mention_schema <const> = table_({
    patterns = array({type = 'string'},
        'Lua patterns: a channel message matching any of them, or any of `regexes`, is a mention.'),
    regexes  = array({type = 'string'}, 'PCRE2 regular expressions, which make a mention as `patterns` do.'),
}, 'What makes a channel message a mention.')

-- Settings for the buffer of a channel or nick; chat/config.lua checks that
-- label isn't true, and that names and labels are not repeated
local buffer_schema <const> = table_ {
    name     = {type = 'string', required = true, pattern = '^[^\n\r\x00 ,]+$',
                doc = "The channel or nick, matched with the network's casemapping."},
    join     = {type = 'boolean', default = false,
                doc = 'JOIN the channel after every registration, so also after each reconnect.'},
    key      = {type = 'string', pattern = '^[^\n\r\x00 ,]+$', doc = 'The channel key (`+k`) to join with.'},
    mention  = mention_schema,
    activity = {type = 'boolean', default = true, doc = 'With `false`, only mentions mark the buffer unseen.'},
    label    = {
        doc = "The buffer's key in the jump pane (`j` in the buffer view): one letter or digit.",
        oneOf = {
            {type = 'string', pattern = '^%w$', expected = 'one letter or digit', label = 'key'},
            {type = 'boolean', label = 'none'},
        },
    },
    hidden   = {type = 'boolean', default = false, doc = 'Leave the buffer out of the jump pane.'},
}

-- A hide rule's matching field: one string, or a list of them
local function strings(element, doc)
    return {doc = doc, oneOf = {with(element, {label = 'one'}), with(array(element), {label = 'list'})}}
end

-- A rule hiding messages from the buffer view, discarding them, or
-- showing what a later rule would hide; chat/hide.lua checks the rest
local hide_schema <const> = table_ {
    buffer  = strings({type = 'string'},
        "The buffer the message is placed in: a channel or a nick, in any case the network's casemapping allows."),
    nick    = strings({type = 'string'}, "The sender's nick, in any case."),
    account = strings({type = 'string'}, "The sender's account, in any case, from the message's `account` tag."),
    command = strings({type = 'string', pattern = '^[%u%d]+$', expected = 'an IRC command in capitals'},
        'The IRC command, in capitals'),
    pattern = strings({type = 'string'}, 'The text of a PRIVMSG or NOTICE, as a Lua pattern.'),
    regex   = strings({type = 'string'}, 'The text of a PRIVMSG or NOTICE, as a PCRE2 regular expression'),
    action  = {type = 'string', values = {hide = true, show = true, discard = true}, default = 'hide',
               doc = 'What to do with a matching message'},
}

-- No shorter than this, so a refused connection can't spin
local function delay(default, doc)
    return {type = 'number', minimum = 0.1, default = default, doc = doc}
end

-- Lines that may go at once, and seconds to earn back one; config.lua
-- checks that interval is above 0
local rate_limit_schema <const> = table_ {
    burst    = {type = 'number', integer = true, minimum = 1, required = true,
                doc = 'Lines that may go to the server at once.'},
    interval = {type = 'number', minimum = 0, required = true,
                doc = 'Seconds to earn back one line of the burst, above 0.'},
}

--- The features a network may enable
M.features = {'snotice', 'oper', 'admin', 'topology', 'chat'}

-- What each feature does
local feature_docs <const> = {
    chat     = 'Chat buffers, talk mode, mentions, chat history and the chat commands.',
    snotice  = 'Parses server notices into the connection, exit, ban, channel, address-range and watch views',
    oper     = 'The K-Line workflow (stage, test and send K-Lines, and the unklines, undlines, unxlines '
        .. "and unresvs a ban's pane in the bans view stages)",
    admin    = 'Commands for running the servers',
    topology = 'Server populations from MAP, links from LINKS, versions, uptimes and DNS rotations, '
        .. 'shown in the load views.',
}

-- A toggle for each feature, on unless set to false
local features_schema <const> = (function()
    local fields = {}
    for _, name in ipairs(M.features) do
        fields[name] = {type = 'boolean', default = true, doc = feature_docs[name]}
    end
    return table_(fields, 'Which features run on this network.')
end)()

--- The features each feature needs on the same network; config.lua
--- refuses a network that enables one without them. Only combinations
--- that work are allowed: oper stages K-Lines that only snotice's views
--- show and send, only its load views show topology, and admin's
--- commands are for operators whose oper feature runs.
M.feature_requires = {
    oper = {'snotice'},
    admin = {'oper'},
    topology = {'snotice'},
}

--- The server software a network may run
M.ircds = {'solanum', 'oftc-hybrid'}

--- The notification backends, each a module hub.features.notify.<name>
M.notification_backends = {'bell', 'iterm2', 'notify-send', 'terminal-notifier'}

--- One entry of [[networks]].
M.network = table_ {
    id           = {type = 'string', required = true, pattern = '^[%w_%-]+$',
                    expected = 'letters, digits, _ and -',
                    doc = "The network's name in the status bar, in `/net <id>` and in `@id` "
                        .. 'before a command, so keep it short.'},
    ircd         = {type = 'string', values = set_of(M.ircds), default = 'solanum',
                    doc = 'The server software the network runs'},
    features     = features_schema,
    autoconnect  = {type = 'boolean', default = true,
                    doc = 'Connect at startup, and after a reload that adds the network.'},
    reconnect    = table_ {
        min_delay = delay(1, 'Seconds before the first reconnect attempt; at least 0.1.'),
        max_delay = delay(300, 'The longest wait between attempts.'),
    },
    rate_limit   = rate_limit_schema,
    reclaim_nick = {type = 'boolean', default = true,
                    doc = 'When the wanted nick is taken, or the server changes your nick, watch the wanted one '
                        .. 'with MONITOR and take it back once it is free.'},
    buffers      = with(array(buffer_schema, 'Channels to join, and settings for the buffers of channels and nicks.'),
                        {name_by = 'name'}),
    snomask      = {type = 'string', pattern = middle,
                    doc = 'Which server notices to see, set after becoming an operator'},
    quit_message = {type = 'string', pattern = line, default = 'quitting',
                    doc = 'The QUIT message for `/disconnect`, `/shelve`, `/reconnect` and quitting.'},
    servers_file = {type = 'string', doc = "A TOML file describing the network's servers."},
    socket       = socket_schema,
    layers       = layers_schema,
    websocket    = websocket_schema,
    identity     = required_table(identity_fields, 'Who to register as.'),
    registration = registration_schema,
    sasl         = sasl_schema,
    oper         = oper_schema,
    mention      = mention_schema,
    hide         = array(hide_schema, 'Rules for the messages the buffer view leaves out.'),
    watches      = array(table_ {
        pattern = {type = 'string', required = true,
                   doc = 'A PCRE2 regular expression when `rex_pcre2` is installed, otherwise a Lua pattern.'},
        color   = {type = 'string', values = M.colors, doc = 'The highlight color; red when not given'},
        beep    = {type = 'boolean', default = false, doc = 'Ring the bell on a match.'},
        flash   = {type = 'boolean', default = false, doc = 'Flash the screen on a match.'},
        active  = {type = 'boolean', default = true, doc = "With `false`, the watch is listed but doesn't match."},
    }, 'Patterns that highlight the connections whose server notices match'),
}

local server_address_doc <const> = "The server's addresses, checked against the DNS rotations."

--- A network's servers file (servers_file).
M.servers_file = table_ {
    primary_hub   = {type = 'string', doc = 'The server at the root of the link tree, for the `topology` feature.'},
    flags         = array({type = 'string'}, "Rotation labels, shown in the load views' Flags column."),
    servers       = assocs(table_ {
        alias  = {type = 'string', doc = 'A short name for the server in the connection views.'},
        region = {type = 'string', doc = "The server's region: a label in `regions`."},
        ipv4   = {type = 'string', doc = server_address_doc},
        ipv6   = {type = 'string', doc = server_address_doc},
        expect = array({type = 'string'}, 'Which of `flags` the server should be in.'),
    }, "The network's servers, by name."),
    regions       = assocs(table_ {
        hostname = {type = 'string', doc = "The rotation's hostname, looked up every 30 seconds."},
        color    = {type = 'string', values = M.colors, doc = 'The color of the label in the load views.'},
    }, 'The DNS rotations, by label.'),
    kline_reasons = array(table_ {
        name   = {type = 'string', pattern = line, required = true, doc = 'What the reason is listed as.'},
        reason = {type = 'string', pattern = line, required = true, doc = 'The reason sent with the K-Line.'},
    }, 'Reasons to choose from when staging a K-Line, in order.'),
    kline_tags    = array({type = 'string', pattern = word},
        'Tags to choose from when staging a K-Line, for the `oper` feature.'),
    net_tracks    = assocs(array {type = 'string'},
        'Address ranges counted in the netcount view, by name, for the `snotice` feature.'),
}

--- The whole file.
M.file = table_ {
    ui = table_({
        -- the view rotations of ui/control.lua, which a test keeps in step
        profile    = {type = 'string', values = {dashboard = true, chat = true, all = true}, default = 'all',
                      doc = 'The view rotation for C-n/C-p'},
        theme      = {type = 'string', values = {modern = true, classic = true}, default = 'modern',
                      doc = "The look of the screen's chrome."},
        separators = {type = 'string', values = {powerline = true, rounded = true, slant = true, plain = true},
                      default = 'powerline', doc = "The glyphs between the status bar's fragments"},
    }, 'How the screen looks, and which views C-n and C-p go through.'),
    networks = with(array(M.network, 'Each `[[networks]]` entry is one network that snowcone keeps a connection to.'),
                    {name_by = 'id'}),
    plugins = table_({
        modules   = array({type = 'string'}, 'Plugin names to load, in order.'),
        directory = {type = 'string', doc = 'Where plugin files are found.'},
        custom    = {type = 'table', doc = 'Per-plugin settings.'},
    }, 'Plugins to load, and their settings.'),
    notifications = table_({
        backend = {type = 'string', required = true, values = set_of(M.notification_backends),
                   doc = 'How to notify'},
        activate = {type = 'string', pattern = '^[A-Za-z0-9][A-Za-z0-9._%-]*$', expected = 'a bundle identifier',
                    doc = "The application that clicking a `'terminal-notifier'` notification brings forward, "
                        .. 'by its bundle identifier.'},
    }, "Notifications are sent for mentions while the terminal doesn't have focus."),
    mention = mention_schema,
    spell = table_({
        dictionary = {type = 'string', required = true, pattern = '.', expected = 'a dictionary path',
                      doc = 'A hunspell dictionary without its extension'},
        personal   = {type = 'string', pattern = '.', expected = 'a word list path',
                      doc = 'Your own words, one per line, also accepted.'},
    }, 'Spell checking for the messages you type.'),
}

return M
