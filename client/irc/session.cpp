#include "irc/session.hpp"

#include "irc/layers.hpp"
#include "irc/message.hpp"
#include "net/connection.hpp"
#include "net/errors.hpp"
#include "net/linebuffer.hpp"
#include "runtime.hpp"
#include "safecall.hpp"

#include <luahelpers/boundary.hpp>
#include <luahelpers/callback.hpp>
#include <luahelpers/strings.hpp>
#include <luahelpers/userdata.hpp>

#include <ircmsg.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <algorithm>
#include <memory>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>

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
/// closed or has ended. A line that finds the send queue full closes the
/// connection, and returns nil and why.
auto l_send_irc(lua_State* const L) -> int
{
    check_udata<std::weak_ptr<connection>>(L, 1);
    auto const cmd = check_string_view(L, 2);

    // A connection that ended is closed, even when Lua didn't close it
    auto const irc = check_weak_handle<connection>(L, 1);
    if (irc && not irc->closed())
    {
        irc->write(cmd);
        if (irc->closed())
        {
            luaL_pushfail(L);
            push_string(L, irc->failure());
            return 2;
        }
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

luaL_Reg const Methods[]{
    {"send", boundary<l_send_irc>},
    {"close", boundary<l_close_irc>},
    {}
};

/// The next line in buff that holds more than spaces, null-terminated and
/// without its leading spaces, or nullopt when no such line is ready
auto get_nonempty_line(LineBuffer& buff) -> std::optional<std::span<char>>
{
    while (auto const line = buff.next_line())
    {
        auto const start = std::ranges::find_if(*line, [](char const c) { return ' ' != c; });
        if (start != line->end())
        {
            return std::span{start, line->end()};
        }
    }
    return std::nullopt;
}

/// Parse a null-terminated line. Throws when it isn't a message; a NUL in
/// it would hide what follows.
auto parse_line(std::span<char> const line) -> ircmsg
{
    if (std::ranges::find(line, '\0') != line.end())
    {
        throw std::runtime_error{"NUL in a line"};
    }
    return parse_irc_message(line.data());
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
/// @param cb The Lua callback, taken by the caller once the session ends.
/// @param irc The shared pointer to the IRC connection.
/// @param settings The settings for the IRC connection.
/// @throws boost::system::system_error or connection_error on a connect or
/// read failure, irc_parse_error for a malformed line, and
/// std::runtime_error if a line doesn't fit in the line buffer.
auto run_session(
    lua_State* const L,
    Callback const& cb,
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
        auto const progress = [L, &cb](std::string const& text, LayerInfo const* const established) {
            cb.push(L);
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

        cb.push(L);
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
        for (auto line = get_nonempty_line(buff); line; /* empty */)
        {
            auto const msg = parse_line(*line); // might throw
            line = get_nonempty_line(buff); // pre-load next line

            cb.push(L);
            push_string(L, "MSG"sv);
            pushircmsg(L, msg);
            lua_pushboolean(L, not line); // draw on last line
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
/// session normally instead of being reported as an error. The connection
/// closing itself, its send queue full, is reported as that.
///
/// @param L The main Lua state.
/// @param cb The Lua callback, shared with the completion handler.
/// @param irc The shared pointer to the IRC connection.
/// @param settings The settings for the IRC connection.
auto session_thread(
    lua_State* const L,
    std::shared_ptr<Callback> const cb,
    std::shared_ptr<connection> irc,
    Settings settings
) -> boost::asio::awaitable<void>
{
    std::exception_ptr failure;
    try
    {
        co_await run_session(L, *cb, irc, std::move(settings));
    }
    catch (...)
    {
        failure = std::current_exception();
    }

    // a connection that closed itself failed, whatever that close did
    auto const closed_locally = irc->closed() && irc->failure().empty();
    irc->close();

    if (not irc->failure().empty())
    {
        throw std::runtime_error{irc->failure()};
    }

    if (failure && not closed_locally)
    {
        std::rethrow_exception(failure);
    }
}

/**
 * @brief Start a new IRC session
 *
 * param:       table       Socket to connect: {type = "tcp" or "sctp",
 *                          host = string, port = integer, local_address =
 *                          string?}, or {type = "unix", path = string} for a
 *                          local socket
 * param:       table       Array of layers; each has a `type` of "tls", "socks4",
 *                          "socks5", "http" or "websocket"
 * param:       function    Callback function for events on IRC session
 *
 * A missing or unknown socket `type` raises a Lua error. The socket's `host`
 * and `path` must be non-empty and free of NUL bytes, and `port` an integer
 * from 1 to 65535. A tcp or sctp socket takes no `path`, and a unix socket
 * no `host`, `port` or `local_address`. `local_address` is the IP address to
 * connect from: only the host's addresses of its family are tried. "sctp"
 * connects only where snowcone.sctp is true: elsewhere the session ends with
 * an error saying so.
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
 *   `layers`; `type`, "tcp", "sctp", "local" or the layer's type; and
 *   - tcp, sctp, socks4, socks5: `endpoint`, the address connected to, or that
 *     the proxy reported
 *   - socks4, socks5, http: `target`, the address and port sent to the proxy,
 *     only when `resolve` is "client" and `host` was a name resolved here
 *   - tls: `server_cert`, the certificate the server presented, and
 *     `client_cert`, the layer's client certificate when it has one, both
 *     DER encoded; and what the handshake negotiated: `tls_version`,
 *     `cipher`, `group`, `server_signature` and `client_signature`, each
 *     absent when there is none (LayerInfo, net/settings.hpp)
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
 * Lua or because the session ended. A send that would leave more than 4 MiB
 * unsent, as when the server stops reading, closes the connection instead:
 * it returns nil and the reason, and END carries the same reason.
 *
 * Dropping the handle doesn't end the session: it runs, delivering events,
 * until the server closes it. A client may rely on this to send QUIT and
 * let the server hang up.
 *
 * @param L Lua state
 * @return int 1: the connection handle
 */
auto l_start_irc(lua_State* const L) -> int
{
    luaL_checktype(L, 1, LUA_TTABLE); // socket
    luaL_checktype(L, 2, LUA_TTABLE); // layers
    luaL_checkany(L, 3); // callback
    lua_settop(L, 3);

    auto settings = check_settings(L, 1, 2);

    auto& io_context = get_io_context(L);
    auto const LMain = main_thread(L);

    auto const irc = connection::create(io_context);
    push_weak_handle<connection>(L, irc, Methods);
    auto const cb = std::make_shared<Callback>();
    cb->arm(L, 3);
    boost::asio::co_spawn(
        io_context, session_thread(LMain, cb, irc, std::move(settings)),
        [L = LMain, cb](std::exception_ptr const e) {
            cb->take(L);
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

    return 1;
}

} // namespace

luaL_Reg const session_lib[]{
    {"connect", boundary<l_start_irc>},
    {}
};
