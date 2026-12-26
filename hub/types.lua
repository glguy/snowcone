---@meta
-- Types of the native globals hub uses, for the Lua Language Server.
-- Nothing loads this file; its declarations follow client/ and the my*
-- libraries.

-- snowcone ===========================================================

---@class snowcone.Message
---@field tags table<string, string> empty values are ''
---@field source string|nil
---@field command string|integer a numeric is an integer
---@field [integer] string arguments

---@class snowcone.Connection
local Connection = {}

--- Each returns true, or nil and 'connection closed' once closed.
---@param line string
---@return true|nil
---@return string|nil error
function Connection:send(line) end

---@return true|nil
---@return string|nil error
function Connection:close() end

---@class snowcone.Timer
local Timer = {}

--- Replaces any wait in progress. The callback runs at most once.
---@param ms integer
---@param callback fun()
function Timer:start(ms, callback) end

--- No callback from an earlier start runs after this.
function Timer:cancel() end

--- Handle of a DNS lookup or a child process. cancel drops its callback
--- and kills a child.
---@class snowcone.Cancellable
local Cancellable = {}
function Cancellable:cancel() end

---@class snowcone.Listener
local Listener = {}
function Listener:close() end

---@class snowcone.TlsLayer
---@field type 'tls'
---@field client_cert myopenssl.X509|nil
---@field client_key myopenssl.Pkey|nil
---@field verify string|nil name the certificate must match; '' disables verification
---@field sni string|nil
---@field alpn string[]|nil

---@class snowcone.ProxyLayer
---@field type 'socks4'|'socks5'|'http'
---@field host string
---@field port integer
---@field username string|nil not for socks4
---@field password string|nil not for socks4
---@field resolve 'proxy'|'client'|nil where host is resolved; defaults to 'proxy'

---@class snowcone.WebSocketLayer
---@field type 'websocket'
---@field host string|nil Host header; defaults to the host and port it runs over
---@field path string|nil defaults to '/'
---@field origin string|nil
---@field subprotocols string[]|nil offered in order; {} offers none and uses text

---@alias snowcone.Layer snowcone.TlsLayer|snowcone.ProxyLayer|snowcone.WebSocketLayer

--- Where a connection's socket connects: host and port over TCP or SCTP,
--- or path for a local (UNIX domain) socket, which takes no host or port.
--- SCTP connects only where snowcone.sctp is true.
---@class snowcone.Socket
---@field type 'tcp'|'sctp'|'unix'
---@field host string|nil non-empty, without NUL bytes
---@field port integer|nil 1 to 65535
---@field path string|nil non-empty, without NUL bytes
---@field local_address string|nil the IP address to connect from, for a host and port

---@class snowcone.ExecuteOptions
---@field input string|nil written to stdin; without it the child gets the terminal
---@field group boolean|nil own process group, so cancel kills descendants while the child runs (needs input)
---@field max_output integer|nil bytes accepted on each of stdout and stderr

---@class snowcone.lib
---@field SIGINT integer
---@field sctp boolean whether connect takes an SCTP socket: Linux builds
---@field SIGTSTP integer
snowcone = {}

--- What establishing a layer found out.
---@class snowcone.LayerInfo
---@field layer integer 0 for the base connection, then the index in layers
---@field type 'tcp'|'sctp'|'local'|'tls'|'socks4'|'socks5'|'http'|'websocket'
---@field endpoint string|nil tcp, sctp: address connected to; socks4, socks5: as the proxy reported
---@field target string|nil socks4, socks5, http: the address sent, when resolve = 'client' resolved a name
---@field server_cert string|nil tls: the server's certificate, DER encoded
---@field client_cert string|nil tls: the layer's client certificate, DER encoded
---@field tls_version string|nil tls: the protocol version, as OpenSSL names it (TLSv1.3)
---@field cipher string|nil tls: the cipher suite's IANA name (TLS_AES_256_GCM_SHA384)
---@field group string|nil tls: the key exchange's group (X25519MLKEM768), for TLS 1.2 DHE the group its prime is known as (ffdhe2048), else its type and size (DH 2048); nil for RSA key transport
---@field server_signature string|nil tls: the server's signature scheme (ecdsa_secp256r1_sha256); nil for RSA key transport, and before OpenSSL 3.5
---@field client_signature string|nil tls: this side's, proving client_cert; nil when the server didn't ask, and before OpenSSL 3.5
---@field subprotocol string|nil websocket: nil when the server chose none

--- Callback events: ('PROGRESS', 'start', text) and ('PROGRESS', 'done',
--- text, info) as each layer connects, ('CON'), ('MSG', message, redraw) and
--- ('END', error), where error is nil after a local close.
---@param socket snowcone.Socket
---@param layers snowcone.Layer[]
---@param callback fun(event: 'PROGRESS'|'CON'|'MSG'|'END', ...)
---@return snowcone.Connection
function snowcone.connect(socket, layers, callback) end

--- The callback runs once: callback(nil, address...) or callback(error).
---@param hostname string
---@param callback fun(err: string|nil, ...: string)
---@return snowcone.Cancellable
function snowcone.dnslookup(hostname, callback) end

--- The callback runs once: callback(code, stdout, stderr) or
--- callback(nil, error).
---@param command string looked up in PATH without a directory
---@param args (string|number)[]
---@param callback fun(code: integer|nil, out: string, err: string|nil)
---@param options snowcone.ExecuteOptions|nil
---@return snowcone.Cancellable
function snowcone.execute(command, args, callback, options) end

--- The handler returns status, body and headers; no status gives a 500.
--- Errors are reported as handler(nil, what, message).
---@param host string
---@param service string
---@param handler fun(method: string|nil, target: string, body: string, headers: table<string, string>): integer|nil, string|nil, table<string, string>|nil
---@return snowcone.Listener
function snowcone.start_httpd(host, service, handler) end

---@return snowcone.Timer
function snowcone.newtimer() end

---@param line string without CR LF
---@return snowcone.Message|nil
---@return string|nil error
function snowcone.parse_irc(line) end

---@param tags string
---@return table<string, string>|nil
---@return string|nil error
function snowcone.parse_irc_tags(tags) end

--- Network-format bytes of a presentation-format address.
---@param address string
---@return string|nil
---@return string|nil error
function snowcone.pton(address) end

--- Create a file only its owner can read, holding content; an existing
--- file is an error.
---@param path string
---@param content string
---@return true|nil
---@return string|nil error
function snowcone.write_private(path, content) end

--- Make path hold content, all or nothing: a new file renamed over the
--- old, through a symlink, with the old file's mode, or 0600 when
--- private. A file that isn't writable is refused.
---@param path string
---@param content string
---@param private boolean|nil
---@return true|nil
---@return string|nil error
function snowcone.replace_file(path, content, private) end

--- Seconds, with fractions, on a monotonic clock.
---@return number
function snowcone.monotime() end

---@return integer seconds
---@return integer nanoseconds
function snowcone.time() end

---@param signal integer
function snowcone.raise(signal) end

--- Signals SIGINT, SIGTERM and SIGHUP go to the module as 'on_signal'.
---@param on boolean
function snowcone.catch_signals(on) end

--- The function the client calls for every event, as module(name, ...);
--- nil unregisters it.
---@param module fun(name: string, ...)|nil
function snowcone.setmodule(module) end

--- Take over the terminal and define ncurses, tty_width and tty_height.
function snowcone.start_ui() end

function snowcone.start_input() end
function snowcone.stop_input() end
--- Set the terminal's window title, while the client has the terminal.
---@param title string
function snowcone.set_title(title) end
function snowcone.shutdown() end

-- ncurses ============================================================

-- The terminal's size. nil until snowcone.start_ui, so without a terminal.

---@type integer|nil
tty_width = 0
---@type integer|nil
tty_height = 0

---@class ncurses.Window
local Window = {}

---@param ... string|number
function Window:waddstr(...) end

---@param y integer
---@param x integer
function Window:wmove(y, x) end

function Window:werase() end
function Window:wclear() end
function Window:delwin() end

---@param lines integer
---@param columns integer
function Window:wresize(lines, columns) end

---@param pminrow integer
---@param pmincol integer
---@param sminrow integer
---@param smincol integer
---@param smaxrow integer
---@param smaxcol integer
function Window:pnoutrefresh(pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol) end

---@param pminrow integer
---@param pmincol integer
---@param sminrow integer
---@param smincol integer
---@param smaxrow integer
---@param smaxcol integer
function Window:prefresh(pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol) end

--- Defined by snowcone.start_ui, and nil without a terminal. A nil window means stdscr.
---@class ncurses.lib
---@field COLOR_BLACK integer
---@field COLOR_RED integer
---@field COLOR_GREEN integer
---@field COLOR_YELLOW integer
---@field COLOR_BLUE integer
---@field COLOR_MAGENTA integer
---@field COLOR_CYAN integer
---@field COLOR_WHITE integer
---@field COLOR_DEFAULT integer
---@field COLORS integer 2^24 for direct color, where a color is 0xRRGGBB
---@field WA_NORMAL integer
---@field WA_STANDOUT integer
---@field WA_UNDERLINE integer
---@field WA_REVERSE integer
---@field WA_BLINK integer
---@field WA_DIM integer
---@field WA_BOLD integer
---@field WA_ALTCHARSET integer
---@field WA_ITALIC integer
local ncurses_lib = {}

---@param lines integer
---@param columns integer
---@param y integer
---@param x integer
---@return ncurses.Window
function ncurses_lib.newwin(lines, columns, y, x) end

---@param lines integer
---@param columns integer
---@return ncurses.Window
function ncurses_lib.newpad(lines, columns) end

---@param win ncurses.Window|nil
---@return integer y
---@return integer x
function ncurses_lib.getyx(win) end

---@param win ncurses.Window|nil
---@return integer lines
---@return integer columns
function ncurses_lib.getmaxyx(win) end

--- The cells text takes when drawn, and its length in bytes; with max,
--- those of its longest start that takes at most max cells.
---@param text string without control characters
---@param max integer|nil
---@return integer cells
---@return integer bytes
function ncurses_lib.width(text, max) end

--- Colors run from -1 (the default) to COLORS - 1.
---@param fore integer|nil
---@param back integer|nil
---@param win ncurses.Window|nil
function ncurses_lib.colorset(fore, back, win) end

---@param attrs integer
---@param win ncurses.Window|nil
function ncurses_lib.attron(attrs, win) end

---@param attrs integer
---@param win ncurses.Window|nil
function ncurses_lib.attroff(attrs, win) end

---@param attrs integer
---@param pair integer
---@param win ncurses.Window|nil
function ncurses_lib.attrset(attrs, pair, win) end

---@param win ncurses.Window|nil
---@return integer attrs
---@return integer pair
function ncurses_lib.attrget(win) end

---@param visibility integer
---@return integer previous
function ncurses_lib.cursset(visibility) end

---@param win ncurses.Window|nil
function ncurses_lib.erase(win) end

---@param win ncurses.Window|nil
function ncurses_lib.clear(win) end

---@param win ncurses.Window|nil
function ncurses_lib.noutrefresh(win) end

--- Copy the window to the terminal at once.
---@param win ncurses.Window|nil
function ncurses_lib.refresh(win) end

--- Move the cursor; raises when (y, x) is outside the window.
---@param y integer
---@param x integer
---@param win ncurses.Window|nil
function ncurses_lib.move(y, x, win) end

--- Write each string at stdscr's cursor, ignoring ncurses errors.
---@param ... string|number
function ncurses_lib.addstr(...) end

--- Move stdscr's cursor and write each string, ignoring ncurses errors;
--- does nothing when (y, x) is outside stdscr.
---@param y integer
---@param x integer
---@param ... string|number
function ncurses_lib.mvaddstr(y, x, ...) end

function ncurses_lib.doupdate() end
function ncurses_lib.beep() end
function ncurses_lib.flash() end

---@type ncurses.lib|nil
ncurses = ncurses_lib

-- myopenssl ==========================================================

---@class myopenssl.Digest
local Digest = {}

--- `length` gives an XOF's output length in bytes, and only an XOF's.
---@param data string
---@param length integer|nil
---@return string
function Digest:digest(data, length) end

--- Whether this is an extendable-output function, such as SHAKE
---@return boolean
function Digest:xof() end

---@param data string
---@param key string
---@return string
function Digest:hmac(data, key) end

---@return integer
function Digest:size() end

--- PBKDF2-HMAC with this digest.
---@param password string
---@param salt string
---@param iterations integer
---@param keylen integer
---@return string
function Digest:pbkdf2(password, salt, iterations, keylen) end

--- Also compares with ==, < and <=. // and % truncate toward zero.
---@class myopenssl.Bignum
---@operator add(myopenssl.Bignum): myopenssl.Bignum
---@operator sub(myopenssl.Bignum): myopenssl.Bignum
---@operator mul(myopenssl.Bignum): myopenssl.Bignum
---@operator idiv(myopenssl.Bignum): myopenssl.Bignum
---@operator mod(myopenssl.Bignum): myopenssl.Bignum
---@operator pow(myopenssl.Bignum): myopenssl.Bignum
---@operator shl(integer): myopenssl.Bignum
---@operator shr(integer): myopenssl.Bignum
---@operator unm: myopenssl.Bignum
local Bignum = {}

--- The quotient and remainder, both truncated toward zero.
---@param divisor myopenssl.Bignum
---@return myopenssl.Bignum quotient
---@return myopenssl.Bignum remainder
function Bignum:div_mod(divisor) end

--- (self ^ exponent) mod modulus.
---@param exponent myopenssl.Bignum
---@param modulus myopenssl.Bignum
---@return myopenssl.Bignum
function Bignum:mod_exp(exponent, modulus) end

--- Options of an operation, by OpenSSL's names for its parameters. An RSA key
--- must be given `pad-mode`. Which others apply depends on the operation,
--- the key's type and the version of OpenSSL.
---@class myopenssl.PkeyOptions
---@field pad-mode? 'pkcs1'|'oaep'|'pss'|'x931'|'none'
---@field digest? string|myopenssl.Digest
---@field mgf1-digest? string|myopenssl.Digest
---@field oaep-label? string
---@field saltlen? integer|'digest'|'max'|'auto'
---@field context-string? string
---@field instance? string
---@field deterministic? integer
---@field nonce-type? integer
---@field [string] string|integer|myopenssl.Digest

---@class myopenssl.Pkey
local Pkey = {}

--- The key's parameters by name: strings, or bignums for numbers.
---@return table<string, any>
function Pkey:export() end

---@param msg string
---@param options myopenssl.PkeyOptions|nil
---@return string
function Pkey:sign(msg, options) end

---@param digest myopenssl.Digest|nil
---@param msg string
---@param options myopenssl.PkeyOptions|nil
---@return string
function Pkey:digest_sign(digest, msg, options) end

---@param signature string
---@param msg string
---@param options myopenssl.PkeyOptions|nil
---@return boolean
function Pkey:verify(signature, msg, options) end

--- The data an RSA signature signs, or nil when it doesn't verify.
---@param signature string
---@param options myopenssl.PkeyOptions|nil
---@return string|nil
function Pkey:verify_recover(signature, options) end

---@param digest myopenssl.Digest|nil
---@param signature string
---@param msg string
---@param options myopenssl.PkeyOptions|nil
---@return boolean
function Pkey:digest_verify(digest, signature, msg, options) end

---@param msg string
---@param options myopenssl.PkeyOptions|nil
---@return string
function Pkey:decrypt(msg, options) end

---@param msg string
---@param options myopenssl.PkeyOptions|nil
---@return string
function Pkey:encrypt(msg, options) end

---@param public myopenssl.Pkey
---@param options myopenssl.PkeyOptions|nil
---@return string
function Pkey:derive(public, options) end

---@param cipher string|nil
---@param password string|nil
---@return string
function Pkey:to_private_pem(cipher, password) end

---@return string
function Pkey:to_public_pem() end

--- The public key as a DER SubjectPublicKeyInfo
---@return string
function Pkey:to_public_der() end

--- The key's type, as OpenSSL names it: RSA, EC, X25519, ED25519...
---@return string
function Pkey:type_name() end

---@param key string
---@param value any
function Pkey:set_param(key, value) end

---@class myopenssl.X509
local X509 = {}

---@param version integer
function X509:set_version(version) end

---@param pubkey myopenssl.Pkey
function X509:set_pubkey(pubkey) end

---@return myopenssl.Pkey
function X509:get_pubkey() end

---@param pkey myopenssl.Pkey
---@param digest myopenssl.Digest|nil
---@param options myopenssl.PkeyOptions|nil
function X509:sign(pkey, digest, options) end

--- Whether pkey's owner signed the certificate. Checks only the signature.
---@param pkey myopenssl.Pkey
---@return boolean
function X509:verify(pkey) end

---@param digest myopenssl.Digest
---@return string
function X509:fingerprint(digest) end

---@return string pem
function X509:export() end

---@return string der
function X509:to_der() end

--- As `openssl x509 -text` prints it
---@return string
function X509:to_text() end

---@param serial integer
function X509:set_serialNumber(serial) end

---@param notBefore string
function X509:set_notBefore(notBefore) end

---@param notAfter string
function X509:set_notAfter(notAfter) end

---@param name [string, string][] {field, value} pairs, in order
function X509:set_issuerName(name) end

---@param name [string, string][] {field, value} pairs, in order
function X509:set_subjectName(name) end

---@return [string, string][]
function X509:get_subjectName() end

---@param ca boolean
function X509:add_caConstraint(ca) end
function X509:add_clientUsageConstraint() end
function X509:add_serverUsageConstraint() end

---@param identifier string
function X509:add_subjectKeyIdentifier(identifier) end

---@param identifier string
function X509:add_authorityKeyIdentifier(identifier) end

---@class myopenssl.lib
---@field X509_VERSION_3 integer
myopenssl = {}

---@param name string
---@return myopenssl.Digest
function myopenssl.get_digest(name) end

--- 'RSA' takes a bit count; 'EC' a curve name. 'ML-DSA-44', 'ML-DSA-65' and
--- 'ML-DSA-87' need OpenSSL 3.5.
---@param type string
---@param arg integer|string|nil
---@return myopenssl.Pkey
function myopenssl.gen_pkey(type, arg) end

---@param pem string
---@param private boolean
---@param password string|nil
---@return myopenssl.Pkey
function myopenssl.read_pem(pem, private, password) end

--- 'X25519', 'X448', 'ED25519' or 'ED448'. 'ML-DSA-44', 'ML-DSA-65' and
--- 'ML-DSA-87' need OpenSSL 3.5.
---@param type string
---@param private boolean
---@param raw string
---@return myopenssl.Pkey
function myopenssl.read_raw(type, private, raw) end

--- A key named by an OpenSSL store URI.
---@param name string
---@param private boolean
---@param password string|nil
---@return myopenssl.Pkey
function myopenssl.pkey_from_store(name, private, password) end

---@return myopenssl.X509
function myopenssl.new_x509() end

---@param pem string
---@param password string|nil
---@return myopenssl.X509
function myopenssl.read_x509(pem, password) end

--- Raises when bytes follow the certificate.
---@param der string
---@return myopenssl.X509
function myopenssl.read_x509_der(der) end

---@param n integer 0 to 2^31 - 1
---@param private boolean|nil use OpenSSL's generator for private keys
---@return string bytes
function myopenssl.rand(n, private) end

--- A bignum is returned as is; anything else is converted with tostring
--- and must be a whole decimal integer, or raises "bad bignum string".
---@param value myopenssl.Bignum|integer|string
---@return myopenssl.Bignum
function myopenssl.bignum(value) end

---@param a string
---@param b string
---@return string
function myopenssl.xor(a, b) end

--- Whether a and b are the same, without the time taken telling where they
--- differ. For checking a secret, such as an HMAC, against what was sent.
---@param a string
---@param b string
---@return boolean
function myopenssl.constant_time_equal(a, b) end

-- Others =============================================================

---@class mybase64.lib
mybase64 = {}

---@param s string
---@return string
function mybase64.to_base64(s) end

--- Strict, padded Base64 unless lenient: then characters outside the
--- alphabet, '=' among them, are skipped, and only one alphabet character
--- left over fails.
---@param s string
---@param lenient boolean|nil
---@return string|nil nil when s doesn't decode
function mybase64.from_base64(s, lenient) end

---@class mytoml.lib
mytoml = {}

--- The document as a table. nil and a message when text isn't TOML, or holds
--- a date, a time or an integer past 64 bits, which are not supported.
---@param text string
---@param opts {layout: boolean|nil}|nil layout: tables keep how they are written, for format_toml
---@return table|nil
---@return string|nil error
function mytoml.parse_toml(text, opts) end

--- The table as TOML, keys sorted. A table with a length is an array, and so
--- is an empty one, but for the outermost. nil and a message when there is no
--- way to write it, such as text that isn't UTF-8.
---@param value table
---@return string|nil text
---@return string|nil error
function mytoml.format_toml(value) end

-- Optional: nil when snowcone was built without the library.

---@class mystringprep.lib
local mystringprep_lib = {}

---@param s string
---@param profile string
---@return string
function mystringprep_lib.stringprep(s, profile) end

---@type mystringprep.lib|nil
mystringprep = mystringprep_lib

---@class mygeoip.Db
local GeoipDb = {}

---@param addr string
---@return string|nil
function GeoipDb:get_name_by_addr(addr) end

---@param addr string
---@return string|nil
function GeoipDb:get_name_by_addr_v6(addr) end

--- Free the database; again does nothing, and a lookup then raises.
function GeoipDb:close() end

---@class mygeoip.lib
---@field GEOIP_COUNTRY_EDITION integer
---@field GEOIP_REGION_EDITION_REV0 integer
---@field GEOIP_CITY_EDITION_REV0 integer
---@field GEOIP_ORG_EDITION integer
---@field GEOIP_ISP_EDITION integer
---@field GEOIP_CITY_EDITION_REV1 integer
---@field GEOIP_REGION_EDITION_REV1 integer
---@field GEOIP_PROXY_EDITION integer
---@field GEOIP_ASNUM_EDITION integer
---@field GEOIP_NETSPEED_EDITION integer
---@field GEOIP_DOMAIN_EDITION integer
---@field GEOIP_COUNTRY_EDITION_V6 integer
---@field GEOIP_LOCATIONA_EDITION integer
---@field GEOIP_ACCURACYRADIUS_EDITION integer
---@field GEOIP_CITYCONFIDENCE_EDITION integer
---@field GEOIP_CITYCONFIDENCEDIST_EDITION integer
---@field GEOIP_LARGE_COUNTRY_EDITION integer
---@field GEOIP_LARGE_COUNTRY_EDITION_V6 integer
---@field GEOIP_CITYCONFIDENCEDIST_ISP_ORG_EDITION integer
---@field GEOIP_CCM_COUNTRY_EDITION integer
---@field GEOIP_ASNUM_EDITION_V6 integer
---@field GEOIP_ISP_EDITION_V6 integer
---@field GEOIP_ORG_EDITION_V6 integer
---@field GEOIP_DOMAIN_EDITION_V6 integer
---@field GEOIP_LOCATIONA_EDITION_V6 integer
---@field GEOIP_REGISTRAR_EDITION integer
---@field GEOIP_REGISTRAR_EDITION_V6 integer
---@field GEOIP_USERTYPE_EDITION integer
---@field GEOIP_USERTYPE_EDITION_V6 integer
---@field GEOIP_CITY_EDITION_REV1_V6 integer
---@field GEOIP_CITY_EDITION_REV0_V6 integer
---@field GEOIP_NETSPEED_EDITION_REV1 integer
---@field GEOIP_NETSPEED_EDITION_REV1_V6 integer
---@field GEOIP_COUNTRYCONF_EDITION integer
---@field GEOIP_CITYCONF_EDITION integer
---@field GEOIP_REGIONCONF_EDITION integer
---@field GEOIP_POSTALCONF_EDITION integer
---@field GEOIP_ACCURACYRADIUS_EDITION_V6 integer
local mygeoip_lib = {}

---@param edition integer
---@return mygeoip.Db
function mygeoip_lib.open_db(edition) end

---@type mygeoip.lib|nil
mygeoip = mygeoip_lib

---@class myhunspell.Handle
local HunspellHandle = {}

---@param word string
---@return boolean
function HunspellHandle:spell(word) end

---@param word string
---@return string[]
function HunspellHandle:suggest(word) end

--- Accept a word until the handle is closed.
---@param word string
function HunspellHandle:add(word) end

---@return string # the dictionary's encoding, such as UTF-8 or ISO8859-1
function HunspellHandle:encoding() end

function HunspellHandle:close() end

---@class myhunspell.lib
local myhunspell_lib = {}

--- Open a dictionary. Raises when a file can't be read or isn't a regular
--- file, when the .dic's first line isn't a word count, or when a path
--- holds a NUL.
---@param aff string
---@param dic string
---@return myhunspell.Handle
function myhunspell_lib.open(aff, dic) end

---@type myhunspell.lib|nil
myhunspell = myhunspell_lib
