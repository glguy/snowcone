#include "irc/layers.hpp"

#include "net/httpconnect.hpp"
#include "net/tls.hpp"

#include <luahelpers/strings.hpp>

#include <pkey.hpp>
#include <x509.hpp>

#include <openssl/err.h>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <algorithm>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

namespace {

using namespace std::literals::string_view_literals;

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

/// Whether the value at the top of the stack is nil/absent or a list of
/// strings that each pass `valid`. Pops the value. Raw access only.
template <typename Valid>
auto pop_string_list(lua_State* const L, Valid const valid) -> bool
{
    if (lua_type(L, -1) <= LUA_TNIL)
    {
        lua_pop(L, 1);
        return true;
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
            auto const str = to_string_view(L, -1);
            ok = str && valid(*str);
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);
    return ok;
}

/// Raise a Lua error unless the value at the top of the stack is nil/absent
/// or a list of ALPN protocol names, each a string of 1 to 255 bytes (the
/// wire format's length byte). Pops the value. Raw access only.
auto check_layer_alpn(lua_State* const L, lua_Integer const n) -> void
{
    if (not pop_string_list(L, [](std::string_view const name) { return not name.empty() && name.size() <= 255; }))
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
    if (not pop_string_list(L, [](std::string_view const name) {
            return name == websocket::binary_subprotocol || name == websocket::text_subprotocol;
        }))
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
            // An http proxy is sent it in a request, and a tls layer that
            // follows checks the certificate for it
            raw_field(L, layer, "host");
            if (not check_layer_http_string(L, i, "host", false))
            {
                luaL_error(L, "layer %d: 'host' must be a string", n);
            }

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

/// A socket table, checked but not yet copied. The views point into strings
/// the table holds, so they last while it stays unchanged on the stack.
struct SocketArg
{
    /// The local socket's path; empty for a host and port
    std::string_view path;
    std::string_view host;
    std::uint16_t port = 0;
    /// The address to connect to the host from, if given
    std::optional<boost::asio::ip::address> local_address{};
    /// SCTP to host and port, not TCP
    bool sctp = false;
};

/// Raise a Lua argument error unless the value at the absolute stack index
/// arg is a socket table: {type = "tcp" or "sctp", host = string, port =
/// integer, local_address = string?}, or {type = "unix", path = string} for
/// a local socket. "sctp" is accepted where SCTP isn't built: connecting then
/// fails. A missing or unknown type is an error, as it is for a layer. A
/// local_address must be an IP address, not a name. Strings must be non-empty
/// and free of NUL bytes, since the resolver and the socket API stop at one.
/// Raw access only.
auto check_socket(lua_State* const L, int const arg) -> SocketArg
{
    luaL_checktype(L, arg, LUA_TTABLE);

    raw_field(L, arg, "type");
    auto const type = to_string_view(L, -1);
    lua_pop(L, 1);
    auto const is_unix = type == "unix"sv;
    auto const is_sctp = type == "sctp"sv;
    luaL_argcheck(L, is_unix || is_sctp || type == "tcp"sv, arg, "'type' must be \"tcp\", \"sctp\" or \"unix\"");

    raw_field(L, arg, "path");
    raw_field(L, arg, "host");
    raw_field(L, arg, "port");
    raw_field(L, arg, "local_address");
    auto const path_given = lua_type(L, -4) > LUA_TNIL;
    auto const path = to_string_view(L, -4);
    auto const host_given = lua_type(L, -3) > LUA_TNIL;
    auto const host = to_string_view(L, -3);
    auto const port_given = lua_type(L, -2) > LUA_TNIL;
    int isinteger;
    auto const port = lua_tointegerx(L, -2, &isinteger);
    auto const local_given = lua_type(L, -1) > LUA_TNIL;
    auto const local = to_string_view(L, -1);
    lua_pop(L, 4);

    auto const good = [](std::optional<std::string_view> const str) {
        return str && not str->empty() && not has_nul(*str);
    };

    if (is_unix)
    {
        luaL_argcheck(L, good(path), arg, "'path' must be a non-empty string without NUL bytes");
        luaL_argcheck(L, not host_given && not port_given, arg, "a socket of type unix takes no 'host' or 'port'");
        luaL_argcheck(L, not local_given, arg, "a socket of type unix takes no 'local_address'");
        return SocketArg{.path = *path};
    }

    if (path_given)
    {
        luaL_argerror(L, arg, lua_pushfstring(L, "a socket of type %s takes no 'path'", is_sctp ? "sctp" : "tcp"));
    }
    luaL_argcheck(L, good(host), arg, "'host' must be a non-empty string without NUL bytes");
    luaL_argcheck(L, isinteger && 1 <= port && port <= 65535, arg, "'port' must be an integer from 1 to 65535");

    std::optional<boost::asio::ip::address> local_address;
    if (local_given)
    {
        boost::system::error_code ec;
        if (good(local))
        {
            local_address = boost::asio::ip::make_address(*local, ec);
        }
        luaL_argcheck(L, local_address && not ec, arg, "'local_address' must be an IP address");
    }
    return SocketArg{
        .host = *host,
        .port = static_cast<std::uint16_t>(port),
        .local_address = local_address,
        .sctp = is_sctp,
    };
}

} // namespace

auto check_settings(lua_State* const L, int const socket_arg, int const layers_arg) -> Settings
{
    auto const socket = check_socket(L, socket_arg);
    auto const local = not socket.path.empty();

    // Raw length: a __len metamethod could change its answer between passes
    auto const layers_n = static_cast<lua_Integer>(lua_rawlen(L, layers_arg));
    validate_layers(L, layers_arg, layers_n, local);

    decltype(Settings::base) base;

    if (local)
    {
        base = LocalLayer{
            .path = std::string{socket.path}
        };
    }
    else if (socket.sctp)
    {
        base = SctpLayer{
            .host = std::string{socket.host},
            .port = socket.port,
            .local_address = socket.local_address,
        };
    }
    else
    {
        base = IpLayer{
            .host = std::string{socket.host},
            .port = socket.port,
            .local_address = socket.local_address,
        };
    }

    std::vector<AnyLayer> layers;
    layers.reserve(layers_n);

    // The host and port the next layer runs over; empty over a local socket
    std::string hop_host = local ? "" : std::string{socket.host};
    auto hop_port = socket.port;

    // Read the proxy layer table at index t, already validated: host, port
    // and resolve, and the credentials of a layer that takes them
    auto const read_proxy_layer = [L, &hop_host, &hop_port](int const t, auto& layer) {
        raw_field(L, t, "host");
        layer.host = *to_string_view(L, -1);
        hop_host = layer.host;
        lua_pop(L, 1);

        raw_field(L, t, "port");
        layer.port = lua_tointeger(L, -1);
        hop_port = layer.port;
        lua_pop(L, 1);

        raw_field(L, t, "resolve");
        layer.resolve = *to_resolve(L, -1);
        lua_pop(L, 1);

        if constexpr (requires { layer.auth; })
        {
            raw_field(L, t, "username");
            raw_field(L, t, "password");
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
        lua_rawgeti(L, layers_arg, i + 1);
        auto const t = lua_gettop(L);
        raw_field(L, t, "type");
        // Validated above, so these reads can't fail
        auto const layer_type = *to_string_view(L, t + 1);
        if (layer_type == "tls"sv)
        {
            TlsLayer layer;

            raw_field(L, t, "client_cert");
            // Lua keeps its own reference; the layer takes another
            layer.client_cert = decltype(layer.client_cert){luaL_opt(L, myopenssl::check_x509, t + 2, nullptr)};
            lua_pop(L, 1);

            raw_field(L, t, "client_key");
            layer.client_key = decltype(layer.client_key){luaL_opt(L, myopenssl::check_pkey, t + 2, nullptr)};
            lua_pop(L, 1);

            raw_field(L, t, "verify");
            raw_field(L, t, "sni");
            auto names = tls_names::resolve(to_string_view(L, t + 2), to_string_view(L, t + 3), hop_host);
            layer.verify = std::move(names.verify);
            layer.sni = std::move(names.sni);
            lua_pop(L, 2);

            if (raw_field(L, t, "alpn") == LUA_TTABLE)
            {
                auto const len = static_cast<lua_Integer>(lua_rawlen(L, t + 2));
                for (lua_Integer j = 1; j <= len; j++)
                {
                    lua_rawgeti(L, t + 2, j);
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
            read_proxy_layer(t, layer);
            layers.emplace_back(std::move(layer));
        }
        else if (layer_type == "socks5"sv)
        {
            Socks5Layer layer;
            read_proxy_layer(t, layer);
            layers.emplace_back(std::move(layer));
        }
        else if (layer_type == "http"sv)
        {
            HttpLayer layer;
            read_proxy_layer(t, layer);
            layers.emplace_back(std::move(layer));
        }
        else if (layer_type == "websocket"sv)
        {
            WebSocketLayer layer;

            raw_field(L, t, "host");
            auto const ws_host = to_string_view(L, t + 2);
            layer.host = ws_host ? std::string{*ws_host} : httpconnect::detail::authority(hop_host, hop_port);
            lua_pop(L, 1);

            raw_field(L, t, "path");
            layer.path = to_string_view(L, t + 2).value_or("/"sv);
            lua_pop(L, 1);

            raw_field(L, t, "origin");
            layer.origin = to_string_view(L, t + 2).value_or(""sv);
            lua_pop(L, 1);

            if (raw_field(L, t, "subprotocols") == LUA_TTABLE)
            {
                layer.subprotocols.clear();
                auto const len = static_cast<lua_Integer>(lua_rawlen(L, t + 2));
                for (lua_Integer j = 1; j <= len; j++)
                {
                    lua_rawgeti(L, t + 2, j);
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

    return Settings{
        .base = base,
        .layers = std::move(layers),
    };
}
