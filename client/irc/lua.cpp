#include "lua.hpp"
#include "../app.hpp"
#include "../boundary.hpp"
#include "../net/connection.hpp"
#include "../net/errors.hpp"
#include "../net/httpconnect.hpp"
#include "../net/linebuffer.hpp"
#include "../safecall.hpp"
#include "../strings.hpp"
#include "../userdata.hpp"

#include <pkey.hpp>
#include <x509.hpp>

#include <openssl/err.h>

#include <ircmsg.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <algorithm>
#include <charconv> // from_chars
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <system_error>
#include <variant>

template <>
char const* const udata_name<std::weak_ptr<connection>> = "irc_connection";

namespace {

using namespace std::literals::string_view_literals;

/// conn:close(): close the connection, ending the session with END(nil).
/// Returns true, or nil and "connection closed" if this handle already
/// closed it or the connection is gone.
auto l_close_irc(lua_State* const L) -> int
{
    auto const w = check_udata<std::weak_ptr<connection>>(L, 1);

    if (auto const irc = w->lock())
    {
        irc->close();
        w->reset();
        lua_pushboolean(L, 1);
        return 1;
    }
    else
    {
        luaL_pushfail(L);
        push_string(L, "connection closed"sv);
        return 2;
    }
}

/// conn:send(line): queue bytes to send; line should include its CR LF.
/// Returns true, or nil and "connection closed" once the connection is
/// closed or has ended.
auto l_send_irc(lua_State* const L) -> int
{
    auto const w = check_udata<std::weak_ptr<connection>>(L, 1);
    auto const cmd = check_string_view(L, 2);

    // A connection that ended is closed, even when Lua didn't close it
    auto const irc = w->lock();
    if (irc && not irc->closed())
    {
        irc->write(cmd);
        lua_pushboolean(L, 1);
        return 1;
    }
    else
    {
        luaL_pushfail(L);
        push_string(L, "connection closed"sv);
        return 2;
    }
}

/// __gc: release the handle's weak_ptr; the session itself keeps running.
/// The empty weak_ptr owns nothing, so leaving it undestroyed is harmless,
/// and a handle used after this (resurrected, or reached through a weak
/// table) just reports "connection closed".
/// Not a lambda in pushirc: GCC 12 can't convert boundary<> of a local lambda
auto l_gc_irc(lua_State* const L) -> int
{
    auto const w = check_udata<std::weak_ptr<connection>>(L, 1);
    w->reset();
    return 0;
}

/// Push a connection handle (with send and close) that refers weakly to irc
auto pushirc(lua_State* const L, std::weak_ptr<connection> const irc) -> void
{
    auto const w = new_udata<std::weak_ptr<connection>>(L, 1, [L] {
        luaL_Reg const MT[]{
            {"__gc", boundary<l_gc_irc>},
            {},
        };
        luaL_setfuncs(L, MT, 0);

        // Setup class methods for IRC objects
        luaL_Reg const Methods[]{
            {"send", boundary<l_send_irc>},
            {"close", boundary<l_close_irc>},
            {}
        };
        luaL_newlibtable(L, Methods);
        luaL_setfuncs(L, Methods, 0);
        lua_setfield(L, -2, "__index");
        // Keep __gc out of reach of Lua code
        lua_pushboolean(L, false);
        lua_setfield(L, -2, "__metatable");
    });
    std::construct_at(w, irc);
}

/// Retrieve the next non-empty line from the buffer.
///
/// Leading spaces are trimmed from each line before checking for emptiness.
/// The function returns a pointer to the first non-empty line found, or
/// `nullptr` if no such line is available.
///
/// @param buff Reference to a LineBuffer to read lines from.
/// @return Pointer to the next non-empty line, or nullptr if none remain.
auto get_nonempty_line(LineBuffer& buff) -> char*
{
    while (auto line = buff.next_line())
    {
        while (' ' == *line)
        {
            line++;
        }
        if ('\0' != *line)
        {
            return line;
        }
    }
    return nullptr;
}

/// Push a table of what establishing a layer found out
auto push_layer_info(lua_State* const L, LayerInfo const& info) -> void
{
    lua_createtable(L, 0, 3);
    lua_pushinteger(L, static_cast<lua_Integer>(info.layer));
    lua_setfield(L, -2, "layer");

    // Set the named field, leaving it absent when value is empty
    auto const field = [L](char const* const name, std::string_view const value) {
        if (not value.empty())
        {
            push_string(L, value);
            lua_setfield(L, -2, name);
        }
    };
    field("type", info.type);
    field("endpoint", info.endpoint);
    field("target", info.target);
    field("server_cert", info.server_cert);
    field("client_cert", info.client_cert);
    field("tls_version", info.tls_version);
    field("cipher", info.cipher);
    field("group", info.group);
    field("server_signature", info.server_signature);
    field("client_signature", info.client_signature);
    field("subprotocol", info.subprotocol);
}

/// Connect, then read messages from the stream and invoke the Lua callback.
///
/// Lua may close the connection at any time: from a callback, or from outside
/// one (a timer, a key press, another connection's callback). A completion
/// that was already queued when that happened still resumes this coroutine,
/// so closed() is checked after every resumption as well as after every
/// callback. No event is delivered after the close, and the closed stream is
/// never read. In that case the coroutine simply returns.
///
/// @param L The main Lua state (callbacks never run on a coroutine's state).
/// @param irc_cb The Lua callback function reference.
/// @param irc The shared pointer to the IRC connection.
/// @param settings The settings for the IRC connection.
/// @throws boost::system::system_error or connection_error on a connect or
/// read failure, irc_parse_error for a malformed line, and
/// std::runtime_error if a line doesn't fit in the line buffer.
auto run_session(
    lua_State* const L,
    int const irc_cb,
    std::shared_ptr<connection> irc,
    Settings settings
) -> boost::asio::awaitable<void>
{
    // Never call back before l_start_irc has returned the handle
    co_await boost::asio::post(boost::asio::use_awaitable);
    if (irc->closed())
    {
        co_return;
    }

    // Connect and invoke the callback function:
    // cb("PROGRESS", "start", text)
    // cb("PROGRESS", "done", text, info)
    // cb("CON")
    {
        // Deliver one PROGRESS event; established is null for "start"
        auto const progress = [L, irc_cb](std::string const& text, LayerInfo const* const established) {
            lua_rawgeti(L, LUA_REGISTRYINDEX, irc_cb);
            push_string(L, "PROGRESS"sv);
            push_string(L, established ? "done"sv : "start"sv);
            push_string(L, text);
            if (established)
            {
                push_layer_info(L, *established);
            }
            safecall(L, "connect progress"sv, established ? 4 : 3);
        };
        co_await irc->connect(std::move(settings), progress);
        if (irc->closed())
        {
            co_return;
        }

        lua_rawgeti(L, LUA_REGISTRYINDEX, irc_cb);
        push_string(L, "CON"sv);
        safecall(L, "successful connect"sv, 1);

        if (irc->closed())
        {
            co_return;
        }
    }

    // Continuously process lines from the stream and invoke the callback
    // cb("MSG", ircmsg, redraw)
    for (LineBuffer buff{connection::irc_buffer_size};;)
    {
        auto const target = buff.prepare();
        if (target.size() == 0)
        {
            throw std::runtime_error{"line buffer full"};
        }

        auto const [read_error, n] = co_await irc->get_stream().async_read_some(
            target, boost::asio::as_tuple(boost::asio::use_awaitable));
        if (irc->closed())
        {
            co_return;
        }
        if (read_error)
        {
            auto const reason = irc->get_stream().close_reason();
            if (reason.empty())
            {
                throw boost::system::system_error{read_error};
            }
            throw connection_error{read_error, reason};
        }
        buff.commit(n);
        for (auto line = get_nonempty_line(buff); nullptr != line; /* empty */)
        {
            auto const msg = parse_irc_message(line); // might throw
            line = get_nonempty_line(buff); // pre-load next line

            lua_rawgeti(L, LUA_REGISTRYINDEX, irc_cb);
            push_string(L, "MSG"sv);
            pushircmsg(L, msg);
            lua_pushboolean(L, nullptr == line); // draw on last line
            safecall(L, "irc message"sv, 3);

            if (irc->closed())
            {
                co_return;
            }
        }
        buff.shift();
    }
}

/// Coroutine that handles the IRC session.
///
/// Runs the session and then always closes the connection, whichever way the
/// session ended. Otherwise a write still in flight would keep the socket
/// open (and Lua able to send on it) until that write completed.
///
/// A failure that follows a local close() (the read on the closed stream, a
/// canceled connect) is just the consequence of that close, so it ends the
/// session normally instead of being reported as an error.
///
/// @param L The main Lua state.
/// @param irc_cb The Lua callback function reference.
/// @param irc The shared pointer to the IRC connection.
/// @param settings The settings for the IRC connection.
auto session_thread(
    lua_State* const L,
    int const irc_cb,
    std::shared_ptr<connection> irc,
    Settings settings
) -> boost::asio::awaitable<void>
{
    std::exception_ptr failure;
    try
    {
        co_await run_session(L, irc_cb, irc, std::move(settings));
    }
    catch (...)
    {
        failure = std::current_exception();
    }

    auto const closed_locally = irc->closed();
    irc->close();

    if (failure && not closed_locally)
    {
        std::rethrow_exception(failure);
    }
}

/// Push t[k] without invoking metamethods (no Lua code can run, so nothing
/// can raise or change the table between validation and use). `t` must be an
/// absolute stack index.
auto raw_field(lua_State* const L, int const t, char const* const k) -> int
{
    lua_pushstring(L, k);
    return lua_rawget(L, t);
}

/// Whether a layer string may hold any bytes, or is handed to a C API
/// (resolver, OpenSSL) that would stop at a NUL
enum class Bytes { Any, CString };

/// Raise a Lua error unless the value at the top of the stack is a string
/// (or nil/absent when `required` is false), without NUL bytes for
/// Bytes::CString. Pops the value. Returns whether a string was given.
auto check_layer_string(lua_State* const L, lua_Integer const n, char const* const field, bool const required, Bytes const bytes) -> bool
{
    auto const absent = lua_type(L, -1) <= LUA_TNIL;
    auto const str = to_string_view(L, -1);
    lua_pop(L, 1);
    if (not required && absent)
    {
        return false;
    }
    if (bytes == Bytes::CString && not (str && not has_nul(*str)))
    {
        luaL_error(L, "layer %d: '%s' must be a string without NUL bytes", static_cast<int>(n), field);
    }
    if (not str)
    {
        luaL_error(L, "layer %d: '%s' must be a string", static_cast<int>(n), field);
    }
    return true;
}

/// Raise a Lua error unless the value at the top of the stack is nil/absent
/// or a list of ALPN protocol names, each a string of 1 to 255 bytes (the
/// wire format's length byte). Pops the value. Raw access only.
auto check_layer_alpn(lua_State* const L, lua_Integer const n) -> void
{
    if (lua_type(L, -1) <= LUA_TNIL)
    {
        lua_pop(L, 1);
        return;
    }

    bool ok = lua_type(L, -1) == LUA_TTABLE;
    if (ok)
    {
        auto const len = static_cast<lua_Integer>(lua_rawlen(L, -1));

        // Every key must be part of the sequence
        lua_Integer keys = 0;
        lua_pushnil(L);
        while (0 != lua_next(L, -2))
        {
            lua_pop(L, 1);
            keys++;
        }
        ok = keys == len;

        for (lua_Integer i = 1; ok && i <= len; i++)
        {
            lua_rawgeti(L, -1, i);
            auto const name = to_string_view(L, -1);
            ok = name && not name->empty() && name->size() <= 255;
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);
    if (not ok)
    {
        luaL_error(L, "layer %d: 'alpn' must be a list of protocol names of 1 to 255 bytes", static_cast<int>(n));
    }
}

/// Raise a Lua error unless the value at the top of the stack is an integer
/// in [1, 65535]. Pops the value.
auto check_layer_port(lua_State* const L, lua_Integer const n) -> void
{
    int isinteger;
    auto const port = lua_tointegerx(L, -1, &isinteger);
    lua_pop(L, 1);
    if (isinteger && port >= 1 && port <= 65535)
    {
        return;
    }
    luaL_error(L, "layer %d: 'port' must be an integer from 1 to 65535", static_cast<int>(n));
}

/// The Resolve a proxy layer's `resolve` names: nil for Proxy, "proxy" or
/// "client"; nullopt for anything else
auto to_resolve(lua_State* const L, int const idx) -> std::optional<Resolve>
{
    if (lua_type(L, idx) <= LUA_TNIL)
    {
        return Resolve::Proxy;
    }
    auto const str = to_string_view(L, idx);
    if (str == "proxy"sv)
    {
        return Resolve::Proxy;
    }
    if (str == "client"sv)
    {
        return Resolve::Client;
    }
    return std::nullopt;
}

/// Raise a Lua error unless the value at the top of the stack is nil/absent,
/// "proxy" or "client". Pops the value.
auto check_layer_resolve(lua_State* const L, lua_Integer const n) -> void
{
    auto const resolve = to_resolve(L, -1);
    lua_pop(L, 1);
    if (not resolve)
    {
        luaL_error(L, "layer %d: 'resolve' must be \"proxy\" or \"client\"", static_cast<int>(n));
    }
}

/// Raise a Lua error unless the value at the top of the stack is nil/absent
/// or a non-empty string with no spaces or control characters, so it can't
/// break out of the HTTP header or request line it is sent in. A `path` must
/// also start with '/'. Pops the value. Returns whether a string was given.
auto check_layer_http_string(lua_State* const L, lua_Integer const n, char const* const field, bool const path) -> bool
{
    auto const absent = lua_type(L, -1) <= LUA_TNIL;
    auto const str = to_string_view(L, -1);
    lua_pop(L, 1);
    if (absent)
    {
        return false;
    }

    auto const ok = str && not str->empty() && (not path || str->front() == '/')
        && str->end() == std::find_if(str->begin(), str->end(), [](char const c) {
            auto const u = static_cast<unsigned char>(c);
            return u <= 0x20 || u == 0x7f;
        });
    if (not ok)
    {
        luaL_error(L, path
            ? "layer %d: '%s' must be a string starting with '/' without spaces or control characters"
            : "layer %d: '%s' must be a non-empty string without spaces or control characters",
            static_cast<int>(n), field);
    }
    return true;
}

/// Raise a Lua error unless the value at the top of the stack is nil/absent
/// or a list of IRCv3 WebSocket subprotocol names. Pops the value. Raw
/// access only.
auto check_layer_subprotocols(lua_State* const L, lua_Integer const n) -> void
{
    if (lua_type(L, -1) <= LUA_TNIL)
    {
        lua_pop(L, 1);
        return;
    }

    bool ok = lua_type(L, -1) == LUA_TTABLE;
    if (ok)
    {
        auto const len = static_cast<lua_Integer>(lua_rawlen(L, -1));

        // Every key must be part of the sequence
        lua_Integer keys = 0;
        lua_pushnil(L);
        while (0 != lua_next(L, -2))
        {
            lua_pop(L, 1);
            keys++;
        }
        ok = keys == len;

        for (lua_Integer i = 1; ok && i <= len; i++)
        {
            lua_rawgeti(L, -1, i);
            auto const name = to_string_view(L, -1);
            ok = name && (*name == websocket::binary_subprotocol || *name == websocket::text_subprotocol);
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);
    if (not ok)
    {
        luaL_error(L, "layer %d: 'subprotocols' must be a list of \"%s\" and \"%s\"",
            static_cast<int>(n), websocket::binary_subprotocol, websocket::text_subprotocol);
    }
}

/// Validate the layers table at stack index `layers` before any C++ objects
/// are built from it. Raising a Lua error longjmps past C++ destructors, so
/// every check that can fail happens here, while only integers are live.
/// Unknown or missing layer types are errors rather than being skipped, since
/// skipping a layer (for example a misspelled "tls") would quietly give a
/// connection without the protection the configuration asked for.
///
/// A TLS layer verifies against the host it runs over unless told otherwise.
/// Over a local socket, with no proxy in between, there is no such host, so
/// `verify` must be given: a hostname, or "" to disable verification. A
/// websocket layer's `host` likewise defaults to that host and port. A
/// websocket layer must be the last.
auto validate_layers(lua_State* const L, int const layers, lua_Integer const layers_n, bool const local_base) -> void
{
    luaL_checktype(L, layers, LUA_TTABLE);

    bool have_host = not local_base;
    bool after_websocket = false;

    for (lua_Integer i = 1; i <= layers_n; ++i)
    {
        auto const n = static_cast<int>(i);

        // A websocket carries IRC lines, not the bytes another layer sends
        if (after_websocket)
        {
            luaL_error(L, "layer %d: no layer can follow a websocket layer", n);
        }

        if (lua_rawgeti(L, layers, i) != LUA_TTABLE)
        {
            luaL_error(L, "layer %d: must be a table", n);
        }
        auto const layer = lua_gettop(L);

        // The type string stays on the stack so the view into it stays valid
        raw_field(L, layer, "type");
        auto const type = to_string_view(L, -1).value_or(""sv);
        if (type.empty() || has_nul(type))
        {
            luaL_error(L, "layer %d: missing or non-string 'type'", n);
        }

        if (type == "tls"sv)
        {
            raw_field(L, layer, "client_cert");
            auto const cert = myopenssl::test_x509(L, -1);
            if (not cert && not lua_isnil(L, -1))
            {
                luaL_error(L, "layer %d: 'client_cert' must be an open x509", n);
            }
            lua_pop(L, 1);

            raw_field(L, layer, "client_key");
            auto const key = myopenssl::test_pkey(L, -1);
            if (not key && not lua_isnil(L, -1))
            {
                luaL_error(L, "layer %d: 'client_key' must be an open pkey", n);
            }
            lua_pop(L, 1);

            if ((cert == nullptr) != (key == nullptr))
            {
                luaL_error(L, "layer %d: 'client_cert' and 'client_key' must be given together", n);
            }
            if (cert && key && 1 != X509_check_private_key(cert, key))
            {
                ERR_clear_error();
                luaL_error(L, "layer %d: 'client_key' does not match 'client_cert'", n);
            }

            raw_field(L, layer, "verify");
            auto const verify_given = check_layer_string(L, i, "verify", false, Bytes::CString);

            raw_field(L, layer, "sni");
            check_layer_string(L, i, "sni", false, Bytes::CString);

            raw_field(L, layer, "alpn");
            check_layer_alpn(L, i);

            if (not have_host && not verify_given)
            {
                luaL_error(L, "layer %d: tls over a local socket requires 'verify' "
                              "(a hostname, or \"\" to disable verification)", n);
            }
        }
        else if (type == "socks4"sv || type == "socks5"sv || type == "http"sv)
        {
            raw_field(L, layer, "host");
            check_layer_string(L, i, "host", true, Bytes::CString);

            raw_field(L, layer, "port");
            check_layer_port(L, i);

            raw_field(L, layer, "resolve");
            check_layer_resolve(L, i);

            raw_field(L, layer, "username");
            raw_field(L, layer, "password");
            if (type == "socks4"sv)
            {
                // Ignoring them would quietly connect without authenticating
                if (lua_type(L, -2) > LUA_TNIL || lua_type(L, -1) > LUA_TNIL)
                {
                    luaL_error(L, "layer %d: socks4 takes no 'username' or 'password'", n);
                }
                lua_pop(L, 2);
            }
            else
            {
                lua_insert(L, -2); // username on top
                // Credentials are sent with their lengths, so any bytes are fine
                auto const username_given = check_layer_string(L, i, "username", false, Bytes::Any);
                auto const password_given = check_layer_string(L, i, "password", false, Bytes::Any);

                // Either one alone would quietly connect without authenticating
                if (username_given != password_given)
                {
                    luaL_error(L, "layer %d: 'username' and 'password' must be given together", n);
                }
            }

            have_host = true;
        }
        else if (type == "websocket"sv)
        {
            raw_field(L, layer, "host");
            auto const host_given = check_layer_http_string(L, i, "host", false);

            raw_field(L, layer, "path");
            check_layer_http_string(L, i, "path", true);

            raw_field(L, layer, "origin");
            check_layer_http_string(L, i, "origin", false);

            raw_field(L, layer, "subprotocols");
            check_layer_subprotocols(L, i);

            if (not have_host && not host_given)
            {
                luaL_error(L, "layer %d: websocket over a local socket requires 'host'", n);
            }

            after_websocket = true;
        }
        else
        {
            luaL_error(L, "layer %d: unknown type '%s'", n, lua_tostring(L, layer + 1));
        }

        lua_pop(L, 2); // layer type, layer table
    }
}

} // namespace

/**
 * @brief Start a new IRC session
 *
 * param:       string      Host to connect to (socket path when port is 0)
 * param:       integer     Port to connect to, 0..65535; 0 means a local socket
 * param:       table       Array of layers; each has a `type` of "tls", "socks4",
 *                          "socks5", "http" or "websocket"
 * param:       function    Callback function for events on IRC session
 *
 * Layers are applied in order on top of the base connection:
 * - { type = "tls", client_cert = X509?, client_key = PKey?,
 *     verify = string?, sni = string?, alpn = {string}? }
 * - { type = "socks4", host = string, port = integer, resolve = string? }
 * - { type = "socks5", host = string, port = integer, username = string?,
 *     password = string?, resolve = string? }
 * - { type = "http", host = string, port = integer, username = string?,
 *     password = string?, resolve = string? }
 * - { type = "websocket", host = string?, path = string?, origin = string?,
 *     subprotocols = {string}? }
 * A tls layer's `verify` is the name the certificate must match ("" disables
 * verification) and `sni` the server name sent. Either one, when given and
 * non-empty, is the default for the other; otherwise both default to the
 * host the layer runs over (the base host, or the host of the nearest proxy
 * layer before it). Over a local socket with no proxy in between, `verify`
 * is required.
 *
 * A proxy layer's `resolve` says where its `host` is resolved: "proxy" (the
 * default) sends the name, using SOCKS4a for socks4; "client" resolves it
 * here and sends one address, of the family the proxy was reached over when
 * that is known (IPv4 only for socks4). IP literals are sent as addresses
 * either way. socks4 sends an empty user ID and takes no credentials.
 *
 * A websocket layer carries one IRC line per message, with the IRCv3
 * subprotocol binary.ircv3.net or text.ircv3.net, so it must be the last
 * layer. CR as well as LF ends a line sent over it. `host` is the Host header
 * and defaults to the host and port the layer runs over; over a local socket
 * with no proxy in between it is required. `path` defaults to "/", and an
 * Origin header is sent only when `origin` is given. None of them may hold
 * spaces or control characters. `subprotocols` lists those offered, by
 * default both with binary first; an empty list offers none, for servers
 * that predate IRCv3, and uses text.
 *
 * A missing or unknown `type`, or a bad field, raises a Lua error before any
 * connection is started.
 *
 * Callback events:
 * - cb("PROGRESS", "start", text), then cb("PROGRESS", "done", text, info),
 *   for the TCP or local connection and then each layer in turn. `text` is
 *   for the user. `info` has `layer`, 0 for the first and then the index in
 *   `layers`; `type`, "tcp", "local" or the layer's type; and
 *   - tcp, socks4, socks5: `endpoint`, the address connected to, or that the proxy
 *     reported
 *   - socks4, socks5, http: `target`, the address and port sent to the proxy,
 *     only when `resolve` is "client" and `host` was a name resolved here
 *   - tls: `server_cert`, the certificate the server presented, and
 *     `client_cert`, the layer's client certificate when it has one, both
 *     DER encoded
 *   - websocket: `subprotocol`, absent when the server chose none
 *   Closing the connection in a "done" callback keeps the next layer from
 *   sending anything.
 * - cb("CON")
 * - cb("MSG", ircmsg, redraw)
 * - cb("END", error_message)
 *
 * error_message is nil when the session ended because the connection was
 * closed locally.
 *
 * Callback sequence: PROGRESS* (CON MSG*)? END. Nothing but END is delivered
 * after the callback that closed the connection returns.
 *
 * The returned handle has methods send(line) and close(). Each returns true,
 * or nil and "connection closed" once the connection has been closed, by
 * Lua or because the session ended. Dropping the handle doesn't end the
 * session: it runs, delivering events, until the server closes it. A client
 * may rely on this to send QUIT and let the server hang up.
 *
 * @param L Lua state
 * @return int 1: the connection handle
 */
auto l_start_irc(lua_State* const L) -> int
{
    auto const host = check_c_string(L, 1);
    auto const port = luaL_checkinteger(L, 2);
    luaL_argcheck(L, 0 <= port && port <= 65535, 2, "port out of range");
    luaL_checktype(L, 3, LUA_TTABLE); // layers
    luaL_checkany(L, 4); // callback
    lua_settop(L, 4);

    // Raw length: a __len metamethod could change its answer between passes
    auto const layers_n = static_cast<lua_Integer>(lua_rawlen(L, 3));
    validate_layers(L, 3, layers_n, port == 0);

    std::variant<IpLayer, LocalLayer> base;

    if (port == 0)
    {
        base = LocalLayer{
            .path = std::string{host}
        };
    }
    else
    {
        base = IpLayer{
            .host = std::string{host},
            .port = static_cast<std::uint16_t>(port)
        };
    }

    std::vector<AnyLayer> layers;
    layers.reserve(layers_n);

    // The host and port the next layer runs over; empty over a local socket
    std::string hop_host = port == 0 ? "" : std::string{host};
    auto hop_port = static_cast<std::uint16_t>(port);

    // Read the proxy layer table at index 5, already validated: host, port
    // and resolve, and the credentials of a layer that takes them
    auto const read_proxy_layer = [L, &hop_host, &hop_port](auto& layer) {
        raw_field(L, 5, "host"); // 7
        layer.host = *to_string_view(L, -1);
        hop_host = layer.host;
        lua_pop(L, 1);

        raw_field(L, 5, "port"); // 7
        layer.port = lua_tointeger(L, -1);
        hop_port = layer.port;
        lua_pop(L, 1);

        raw_field(L, 5, "resolve"); // 7
        layer.resolve = *to_resolve(L, -1);
        lua_pop(L, 1);

        if constexpr (requires { layer.auth; })
        {
            raw_field(L, 5, "username"); // 7
            raw_field(L, 5, "password"); // 8
            auto const username = to_string_view(L, -2);
            auto const password = to_string_view(L, -1);
            if (username && password)
            {
                layer.auth = proxy::UsernamePasswordCredential{
                    .username = std::string{*username},
                    .password = std::string{*password},
                };
            }
            else
            {
                layer.auth = proxy::NoCredential{};
            }
            lua_pop(L, 2);
        }
    };

    for (lua_Integer i{0}; i < layers_n; ++i)
    {
        lua_rawgeti(L, 3, i + 1); // 5 - layer table
        raw_field(L, 5, "type"); // 6 - layer type
        // Validated above, so these reads can't fail
        auto const layer_type = *to_string_view(L, 6);
        if (layer_type == "tls"sv)
        {

            TlsLayer layer;

            raw_field(L, 5, "client_cert"); // 7
            // Lua keeps its own reference; the layer takes another
            layer.client_cert = decltype(layer.client_cert){luaL_opt(L, myopenssl::check_x509, 7, nullptr)};
            lua_pop(L, 1);

            raw_field(L, 5, "client_key"); // 7
            layer.client_key = decltype(layer.client_key){luaL_opt(L, myopenssl::check_pkey, 7, nullptr)};
            lua_pop(L, 1);

            raw_field(L, 5, "verify"); // 7
            raw_field(L, 5, "sni"); // 8
            auto names = tls_names::resolve(to_string_view(L, 7), to_string_view(L, 8), hop_host);
            layer.verify = std::move(names.verify);
            layer.sni = std::move(names.sni);
            lua_pop(L, 2);

            if (raw_field(L, 5, "alpn") == LUA_TTABLE) // 7
            {
                auto const len = static_cast<lua_Integer>(lua_rawlen(L, 7));
                for (lua_Integer j = 1; j <= len; j++)
                {
                    lua_rawgeti(L, 7, j);
                    layer.alpn.emplace_back(*to_string_view(L, -1));
                    lua_pop(L, 1);
                }
            }
            lua_pop(L, 1);

            layers.emplace_back(std::move(layer));
        }
        else if (layer_type == "socks4"sv)
        {
            Socks4Layer layer;
            read_proxy_layer(layer);
            layers.emplace_back(std::move(layer));
        }
        else if (layer_type == "socks5"sv)
        {
            Socks5Layer layer;
            read_proxy_layer(layer);
            layers.emplace_back(std::move(layer));
        }
        else if (layer_type == "http"sv)
        {
            HttpLayer layer;
            read_proxy_layer(layer);
            layers.emplace_back(std::move(layer));
        }
        else if (layer_type == "websocket"sv)
        {
            WebSocketLayer layer;

            raw_field(L, 5, "host"); // 7
            auto const ws_host = to_string_view(L, 7);
            layer.host = ws_host ? std::string{*ws_host} : httpconnect::detail::authority(hop_host, hop_port);
            lua_pop(L, 1);

            raw_field(L, 5, "path"); // 7
            layer.path = to_string_view(L, 7).value_or("/"sv);
            lua_pop(L, 1);

            raw_field(L, 5, "origin"); // 7
            layer.origin = to_string_view(L, 7).value_or(""sv);
            lua_pop(L, 1);

            if (raw_field(L, 5, "subprotocols") == LUA_TTABLE) // 7
            {
                layer.subprotocols.clear();
                auto const len = static_cast<lua_Integer>(lua_rawlen(L, 7));
                for (lua_Integer j = 1; j <= len; j++)
                {
                    lua_rawgeti(L, 7, j);
                    layer.subprotocols.emplace_back(*to_string_view(L, -1));
                    lua_pop(L, 1);
                }
            }
            lua_pop(L, 1);

            layers.emplace_back(std::move(layer));
        }
        else
        {
            luaL_error(L, "unknown layer type"); // unreachable: validated above
        }

        lua_pop(L, 2); // layer table, layer type
    }

    Settings settings{
        .base = base,
        .layers = std::move(layers),
    };

    auto const app = App::from_lua(L);
    auto& io_context = app->get_context();
    auto const LMain = app->get_lua();

    auto const irc = connection::create(io_context);
    auto const irc_cb = luaL_ref(L, LUA_REGISTRYINDEX);
    boost::asio::co_spawn(
        io_context, session_thread(LMain, irc_cb, irc, std::move(settings)),
        [L = LMain, irc_cb](std::exception_ptr const e) {
            lua_rawgeti(L, LUA_REGISTRYINDEX, irc_cb);
            luaL_unref(L, LUA_REGISTRYINDEX, irc_cb);
            push_string(L, "END"sv);

            try
            {
                if (e)
                {
                    std::rethrow_exception(e);
                }
                lua_pushnil(L); // ended without error (closed locally)
            }
            catch (connection_error const& ex)
            {
                push_string(L, ex.what());
            }
            catch (boost::system::system_error const& ex)
            {
                push_string(L, describe_error(ex.code()));
            }
            catch (std::exception const& ex)
            {
                push_string(L, ex.what());
            }
            catch (...)
            {
                push_string(L, "unknown error"sv);
            }

            safecall(L, "end of connection", 2);
        }
    );

    pushirc(L, irc);
    return 1;
}

auto pushircmsg(lua_State* const L, ircmsg const& msg) -> void
{
    lua_createtable(L, msg.args.size(), 3);
    pushtags(L, msg.tags);
    lua_setfield(L, -2, "tags");

    if (not msg.source.empty())
    {
        push_string(L, msg.source);
        lua_setfield(L, -2, "source");
    }

    lua_Integer code;
    auto const [last, ec] = std::from_chars(msg.command.begin(), msg.command.end(), code);
    if (ec == std::errc{} && last == msg.command.end())
    {
        lua_pushinteger(L, code);
    }
    else
    {
        push_string(L, msg.command);
    }
    lua_setfield(L, -2, "command");

    int argix = 1;
    for (auto const arg : msg.args)
    {
        push_string(L, arg);
        lua_rawseti(L, -2, argix++);
    }
}

auto pushtags(lua_State* const L, std::vector<irctag> const& tags) -> void
{
    lua_createtable(L, 0, tags.size());
    for (auto&& tag : tags)
    {
        push_string(L, tag.key);
        push_string(L, tag.val);
        lua_settable(L, -3);
    }
}
