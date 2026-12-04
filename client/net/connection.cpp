#include "connection.hpp"

#include "cloexec.hpp"
#include "errors.hpp"
#include "happy_eyeballs.hpp"
#include "httpconnect.hpp"
#include "socks.hpp"
#include "websocket.hpp"

#include <boost/beast/http/field.hpp>
#include <boost/beast/websocket/error.hpp>
#include <boost/beast/websocket/rfc6455.hpp>
#include <boost/beast/websocket/stream_base.hpp>

#include <algorithm>
#include <array>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

connection::connection(boost::asio::io_context& io_context)
    : stream_{io_context}
{
}

auto connection::write(std::string_view const cmd) -> void
{
    if (not closed_ && not cmd.empty())
    {
        send_.insert(end(send_), begin(cmd), end(cmd));
        if (connected_ && sending_.empty())
        {
            write_actual();
        }
    }
}

auto connection::write_actual() -> void
{
    std::swap(send_, sending_);
    boost::asio::async_write(
        stream_,
        boost::asio::buffer(sending_),
        [self = shared_from_this()](boost::system::error_code const& error, std::size_t) {
            self->sending_.clear();
            if (not error && not self->send_.empty())
            {
                self->write_actual();
            }
        }
    );
}

auto connection::close() -> void
{
    if (std::exchange(closed_, true))
    {
        return;
    }
    cancel_.emit(boost::asio::cancellation_type::terminal);
    stream_.close();
}

namespace {

/**
 * @brief Throws a connection_error for the failed OpenSSL call.
 *
 * Reports the most recently queued OpenSSL error, the one the failed call
 * added, then clears the queue so nothing stale is reported later. A call
 * that failed without queueing anything is reported as a generic failure
 * rather than as error 0.
 *
 * @param prefix Name of the failed call
 * @throws connection_error Always, or std::runtime_error when nothing was
 * queued
 */
[[noreturn]] auto openssl_error(char const* const prefix) -> void
{
    auto const code = ::ERR_peek_last_error();
    ::ERR_clear_error();

    if (code == 0)
    {
        throw std::runtime_error{std::string{prefix} + ": failed"};
    }

    boost::system::error_code const ec{
        static_cast<int>(code),
        boost::asio::error::get_ssl_category()
    };
    throw connection_error{ec, std::string{prefix} + ": " + describe_error(ec)};
}

/// address:port, with an IPv6 address bracketed
auto endpoint_text(boost::asio::ip::tcp::endpoint const& endpoint) -> std::string
{
    std::ostringstream os;
    os << endpoint;
    return os.str();
}

/// The certificate DER encoded, or empty for none
auto der_encode(X509 const* const cert) -> std::string
{
    if (not cert)
    {
        return {};
    }
    auto const len = i2d_X509(cert, nullptr);
    if (len <= 0)
    {
        openssl_error("i2d_X509");
    }
    std::string der(static_cast<std::size_t>(len), '\0');
    auto out = reinterpret_cast<unsigned char*>(der.data());
    if (len != i2d_X509(cert, &out))
    {
        openssl_error("i2d_X509");
    }
    return der;
}

/// The cipher suite's IANA name, or OpenSSL's when it has none
auto cipher_name(SSL_CIPHER const* const cipher) -> std::string
{
    if (not cipher)
    {
        return {};
    }
    if (auto const name = SSL_CIPHER_standard_name(cipher))
    {
        return name;
    }
    return SSL_CIPHER_get_name(cipher);
}

/// The group the handshake's key exchange used. TLS 1.2's finite-field DHE
/// names none, as the server sends its own parameters, so then the group
/// OpenSSL recognizes them as (ffdhe2048), or else the server's key share's
/// type and size (DH 2048). Empty when the key exchange had no key share
/// (TLS 1.2's RSA key transport).
auto group_name(SSL* const ssl) -> std::string
{
    if (auto const id = SSL_get_negotiated_group(ssl); id != NID_undef)
    {
        auto const name = SSL_group_to_name(ssl, id);
        return name ? name : std::string{};
    }
    EVP_PKEY* raw = nullptr;
    if (not SSL_get_peer_tmp_key(ssl, &raw) || not raw)
    {
        return {};
    }
    std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> const key{raw, EVP_PKEY_free};
    std::array<char, 64> group{};
    if (EVP_PKEY_get_group_name(key.get(), group.data(), group.size(), nullptr))
    {
        return group.data();
    }
    auto const type = EVP_PKEY_get0_type_name(key.get());
    if (not type)
    {
        return {};
    }
    return std::string{type} + " " + std::to_string(EVP_PKEY_get_bits(key.get()));
}

/// The signature scheme the peer signed the handshake with, by its IANA
/// name, or empty when it signed nothing; OpenSSL names it only from 3.5,
/// so empty before
auto peer_signature_name([[maybe_unused]] SSL* const ssl) -> std::string
{
#ifdef SSL_get0_peer_signature_name
    char const* name = nullptr;
    if (SSL_get0_peer_signature_name(ssl, &name) && name)
    {
        return name;
    }
#endif
    return {};
}

/// The signature scheme this side signed the handshake with, as
/// peer_signature_name
auto own_signature_name([[maybe_unused]] SSL* const ssl) -> std::string
{
#ifdef SSL_get0_signature_name
    char const* name = nullptr;
    if (SSL_get0_signature_name(ssl, &name) && name)
    {
        return name;
    }
#endif
    return {};
}

/**
 * @brief Request a size for the kernel send and receive buffers of a socket.
 *
 * This is a tuning hint: if the OS rejects the value the defaults are kept
 * and the connection proceeds.
 *
 * @param socket Connected socket
 * @param n buffer size in bytes
 */
template <typename Socket>
auto set_buffer_size(Socket& socket, std::size_t const n) -> void
{
    boost::system::error_code ignored;
    socket.set_option(typename Socket::send_buffer_size{static_cast<int>(n)}, ignored);
    socket.set_option(typename Socket::receive_buffer_size{static_cast<int>(n)}, ignored);
}

/**
 * @brief Builds the wire format of the ALPN extension: each name prefixed
 * with its length byte
 *
 * @param protocols names, each 1 to 255 bytes
 * @return encoded protocol names
 */
auto alpn_encode(std::vector<std::string> const& protocols) -> std::vector<unsigned char>
{
    std::vector<unsigned char> result;
    for (auto const& protocol : protocols)
    {
        result.push_back(static_cast<unsigned char>(protocol.size()));
        result.insert(result.end(), protocol.begin(), protocol.end());
    }
    return result;
}

/**
 * @brief State shared by every layer while a connection is being established.
 */
struct ConnectContext
{
    /// The stream that each layer replaces or wraps
    Stream& stream;

    /// The address family of the host the next layer talks to, when known:
    /// the TCP peer, or the address the last proxy was asked to connect to.
    /// Unknown over a local socket or after a proxy was sent a name.
    std::optional<boost::asio::ip::tcp> hop_protocol{};
};

/// Reset the stream to TCP and connect to the host with happy eyeballs,
/// then set TCP_NODELAY and the buffer sizes
auto connect_layer(ConnectContext& ctx, IpLayer& layer) -> boost::asio::awaitable<LayerInfo>
{
    auto& socket = ctx.stream.reset_ip();
    auto const endpoint = co_await happy_eyeballs::async_connect(
        socket,
        layer.host,
        std::to_string(layer.port)
    );

    // The socket was opened close-on-exec by happy_eyeballs.
    boost::system::error_code ignored;
    socket.set_option(boost::asio::ip::tcp::no_delay{true}, ignored);
    set_buffer_size(socket, connection::irc_buffer_size);
    ctx.hop_protocol = endpoint.protocol();
    co_return LayerInfo{.type = "tcp", .endpoint = endpoint_text(endpoint)};
}

/// Reset the stream to a Unix domain socket and connect to the path
auto connect_layer(ConnectContext& ctx, LocalLayer& layer) -> boost::asio::awaitable<LayerInfo>
{
    auto& socket = ctx.stream.reset_local();

    // Open close-on-exec so the descriptor can't leak into spawned processes
    boost::system::error_code open_error;
    open_cloexec(socket, boost::asio::local::stream_protocol{}, open_error);
    if (open_error)
    {
        throw boost::system::system_error{open_error};
    }

    boost::asio::local::stream_protocol::endpoint entry{layer.path};
    co_await socket.async_connect(entry, boost::asio::use_awaitable);
    set_buffer_size(socket, connection::irc_buffer_size);
    co_return LayerInfo{.type = "local"};
}

/// Wrap the stream in TLS 1.2 or later and handshake: with the client
/// certificate and ALPN when given, verifying the server against `verify`
/// unless it is empty, and sending `sni` when it is a hostname. A failed
/// verification is reported by its reason. Returns the server's
/// certificate and the layer's client certificate, if it has one, whether
/// or not the server asked for it.
auto connect_layer(ConnectContext& ctx, TlsLayer& tls_layer) -> boost::asio::awaitable<LayerInfo>
{
    auto& stream = ctx.stream;

    boost::asio::ssl::context ssl_context{boost::asio::ssl::context::method::tls_client};
    ssl_context.set_default_verify_paths();

    // Refuse anything older than TLS 1.2 regardless of the OpenSSL build's defaults
    if (1 != SSL_CTX_set_min_proto_version(ssl_context.native_handle(), TLS1_2_VERSION))
    {
        openssl_error("SSL_CTX_set_min_proto_version");
    }

    // Upgrade stream_ to use TLS and invalidate socket
    auto& tls = stream.upgrade(ssl_context);

    // Set the client certificate, if specified
    if (auto const client_cert = tls_layer.client_cert.get())
    {
        if (1 != SSL_use_certificate(tls.native_handle(), client_cert))
        {
            openssl_error("SSL_use_certificate");
        }
    }

    // Set the client private key, if specified
    if (auto const client_key = tls_layer.client_key.get())
    {
        if (1 != SSL_use_PrivateKey(tls.native_handle(), client_key))
        {
            openssl_error("SSL_use_PrivateKey");
        }
    }

    // Configure ALPN, only when asked: an unexpected protocol name can make a
    // server or proxy refuse the handshake
    if (not tls_layer.alpn.empty())
    {
        auto const protos = alpn_encode(tls_layer.alpn);
        // non-standard return behavior
        if (0 != SSL_set_alpn_protos(tls.native_handle(), protos.data(), protos.size()))
        {
            // not documented to set an error code
            throw std::runtime_error{"could not set the ALPN protocols"};
        }
    }

    // Configure server certificate verification
    // OpenSSL checks the name itself, so a mismatch is recorded as the
    // verify result and can be reported
    if (not tls_layer.verify.empty())
    {
        tls.set_verify_mode(boost::asio::ssl::verify_peer);
        auto const name = tls_names::verification(tls_layer.verify);
        auto const param = SSL_get0_param(tls.native_handle());
        boost::system::error_code not_ip;
        static_cast<void>(boost::asio::ip::make_address(name, not_ip));
        if (not_ip)
        {
            if (1 != X509_VERIFY_PARAM_set1_host(param, name.data(), name.size()))
            {
                openssl_error("X509_VERIFY_PARAM_set1_host");
            }
        }
        else if (1 != X509_VERIFY_PARAM_set1_ip_asc(param, name.c_str()))
        {
            openssl_error("X509_VERIFY_PARAM_set1_ip_asc");
        }
    }

    // Set the SNI hostname, if specified
    if (auto const sni = tls_names::server_name(tls_layer.sni))
    {
        if (1 != SSL_set_tlsext_host_name(tls.native_handle(), sni->c_str()))
        {
            // not documented to set an error code
            throw std::runtime_error{"could not set the server name"};
        }
    }

    // Configuration complete, initiate the handshake
    boost::system::error_code handshake_error;
    co_await tls.async_handshake(tls.client, boost::asio::redirect_error(boost::asio::use_awaitable, handshake_error));
    if (handshake_error)
    {
        // OpenSSL computes a verify result even with verification off, so
        // it explains the failure only when verification was on
        auto const result = SSL_get_verify_result(tls.native_handle());
        if (not tls_layer.verify.empty() && result != X509_V_OK)
        {
            throw connection_error{handshake_error, X509_verify_cert_error_string(result)};
        }
        throw boost::system::system_error{handshake_error};
    }

    auto const ssl = tls.native_handle();
    // Only anonymous ciphers, which aren't enabled, go without a server
    // certificate
    auto const server_cert = SSL_get0_peer_certificate(ssl);
    if (not server_cert)
    {
        throw std::runtime_error{"server sent no certificate"};
    }
    co_return LayerInfo{
        .type = "tls",
        .server_cert = der_encode(server_cert),
        .client_cert = der_encode(SSL_get_certificate(ssl)),
        .tls_version = SSL_get_version(ssl),
        .cipher = cipher_name(SSL_get_current_cipher(ssl)),
        .group = group_name(ssl),
        .server_signature = peer_signature_name(ssl),
        .client_signature = own_signature_name(ssl),
    };
}

using ResolveSignature = void(boost::system::error_code, boost::asio::ip::tcp::resolver::results_type);

/// A lookup that completes once: with the resolver's answer, or with
/// operation_aborted as soon as it is canceled. A resolver can't stop a
/// getaddrinfo already under way, so a cancel doesn't wait for it.
struct PendingLookup
{
    explicit PendingLookup(boost::asio::any_io_executor const& executor)
        : resolver{executor}
    {
    }

    boost::asio::ip::tcp::resolver resolver;
    boost::asio::any_completion_handler<ResolveSignature> handler;

    /// Complete the lookup, unless it already has been. The handler is
    /// posted, never run inline: a cancel arrives from inside close().
    auto finish(boost::system::error_code const error, boost::asio::ip::tcp::resolver::results_type results) -> void
    {
        if (handler)
        {
            boost::asio::post(resolver.get_executor(), boost::asio::append(std::exchange(handler, nullptr), error, std::move(results)));
        }
    }
};

/**
 * @brief Resolve a proxy's target here and pick the one address to send
 * (proxy_address::pick).
 *
 * Every family is asked for, whatever this host is configured for, since
 * the proxy makes the connection. Cancelling the coroutine (closing the
 * connection) ends the lookup at once, even while getaddrinfo still runs.
 *
 * @param ipv4_only Consider only IPv4 addresses (SOCKS4)
 * @throws boost::system::system_error for a failed lookup, operation_aborted
 * for one ended by closing the connection, or NoIpv4Address
 * @throws std::runtime_error when no address can be sent
 */
auto resolve_target(
    ConnectContext& ctx,
    std::string const& host,
    std::uint16_t const port,
    bool const ipv4_only
) -> boost::asio::awaitable<boost::asio::ip::address>
{
    using boost::asio::ip::tcp;

    auto const lookup = std::make_shared<PendingLookup>(co_await boost::asio::this_coro::executor);
    auto const service = std::to_string(port);

    // lookup, host and service are captured by reference: the initiation
    // runs synchronously inside co_await, while this frame is alive. (Plain
    // captures: GCC 11 miscompiles init-captures in coroutines.)
    auto const results = co_await boost::asio::async_initiate<decltype(boost::asio::use_awaitable), ResolveSignature>(
        [&lookup, &host, &service](auto handler) {
            auto slot = boost::asio::get_associated_cancellation_slot(handler);
            lookup->handler = std::move(handler);
            if (slot.is_connected())
            {
                // Weak, so the slot never extends the lookup's life;
                // use_awaitable clears it when the lookup completes
                std::weak_ptr<PendingLookup> const weak{lookup};
                slot.assign([weak](boost::asio::cancellation_type const type) {
                    if (auto const pending = weak.lock(); pending && type != boost::asio::cancellation_type::none)
                    {
                        pending->resolver.cancel();
                        pending->finish(boost::asio::error::operation_aborted, {});
                    }
                });
            }
            lookup->resolver.async_resolve(
                host, service, tcp::resolver::numeric_service,
                [lookup](boost::system::error_code const error, tcp::resolver::results_type results) {
                    lookup->finish(error, std::move(results));
                });
        },
        boost::asio::use_awaitable
    );

    // An answer that was already queued when the connection closed
    if ((co_await boost::asio::this_coro::cancellation_state).cancelled() != boost::asio::cancellation_type::none)
    {
        throw boost::system::system_error{boost::asio::error::operation_aborted};
    }

    std::vector<boost::asio::ip::address> addresses;
    for (auto const& entry : results)
    {
        addresses.push_back(entry.endpoint().address());
    }
    co_return proxy_address::pick(addresses, ctx.hop_protocol, ipv4_only);
}

/// What to send a proxy for its target host
struct ProxyTarget
{
    socks::Host host;
    /// Whether host is an address this client resolved the name to
    bool resolved = false;

    /// The resolved address and port, or empty when nothing was resolved
    auto resolved_text(std::uint16_t const port) const -> std::string
    {
        if (not resolved)
        {
            return {};
        }
        return endpoint_text({std::get<boost::asio::ip::address>(host), port});
    }
};

/**
 * @brief The target to send a proxy for host.
 *
 * An IP literal is sent as an address. A scoped IPv6 literal (fe80::1%eth0)
 * is sent as a name, since its scope names an interface on the proxy host
 * and a SOCKS address can't carry one. Any other name is sent as is when
 * the proxy resolves, or as the address resolve_target picks.
 */
auto proxy_target(
    ConnectContext& ctx,
    std::string const& host,
    std::uint16_t const port,
    Resolve const resolve,
    bool const ipv4_only
) -> boost::asio::awaitable<ProxyTarget>
{
    if (host.find('%') == std::string::npos)
    {
        boost::system::error_code ec;
        auto const address = boost::asio::ip::make_address(host, ec);
        if (not ec)
        {
            co_return ProxyTarget{.host = address};
        }
        if (Resolve::Client == resolve)
        {
            // Awaited on its own: GCC has mishandled co_await inside a braced
            // initializer
            auto const resolved = co_await resolve_target(ctx, host, port, ipv4_only);
            co_return ProxyTarget{.host = resolved, .resolved = true};
        }
    }
    co_return ProxyTarget{.host = host};
}

/// Record the family of the target a proxy now connects to, when it was
/// sent an address
auto set_hop(ConnectContext& ctx, socks::Host const& target) -> void
{
    if (auto const* const address = std::get_if<boost::asio::ip::address>(&target))
    {
        ctx.hop_protocol = address->is_v4() ? boost::asio::ip::tcp::v4() : boost::asio::ip::tcp::v6();
    }
    else
    {
        ctx.hop_protocol.reset();
    }
}

/// Ask the SOCKS4 proxy at the end of the stream for a tunnel to the layer's
/// host and port. Returns the bound address the proxy reported, and the
/// address the host was resolved to here, if it was.
auto connect_layer(ConnectContext& ctx, Socks4Layer& socks_layer) -> boost::asio::awaitable<LayerInfo>
{
    auto const target = co_await proxy_target(ctx, socks_layer.host, socks_layer.port, socks_layer.resolve, true);
    auto const endpoint = co_await socks::async_connect4(
        ctx.stream,
        target.host, socks_layer.port,
        boost::asio::use_awaitable
    );
    set_hop(ctx, target.host);
    co_return LayerInfo{
        .type = "socks4",
        .endpoint = endpoint_text(endpoint),
        .target = target.resolved_text(socks_layer.port),
    };
}

/// Ask the SOCKS5 proxy at the end of the stream for a tunnel to the layer's
/// host and port. Returns the bound address the proxy reported, and the
/// address the host was resolved to here, if it was.
auto connect_layer(ConnectContext& ctx, Socks5Layer& socks_layer) -> boost::asio::awaitable<LayerInfo>
{
    auto const target = co_await proxy_target(ctx, socks_layer.host, socks_layer.port, socks_layer.resolve, false);
    auto const endpoint = co_await socks::async_connect(
        ctx.stream,
        target.host, socks_layer.port,
        std::move(socks_layer.auth),
        boost::asio::use_awaitable
    );
    set_hop(ctx, target.host);
    co_return LayerInfo{
        .type = "socks5",
        .endpoint = endpoint_text(endpoint),
        .target = target.resolved_text(socks_layer.port),
    };
}

/// Ask the HTTP proxy at the end of the stream for a tunnel to the layer's
/// host and port with CONNECT. Returns the address the host was resolved
/// to here, if it was.
auto connect_layer(ConnectContext& ctx, HttpLayer& http_layer) -> boost::asio::awaitable<LayerInfo>
{
    auto const target = co_await proxy_target(ctx, http_layer.host, http_layer.port, http_layer.resolve, false);
    auto const* const address = std::get_if<boost::asio::ip::address>(&target.host);
    co_await httpconnect::async_connect(
        ctx.stream,
        address ? address->to_string() : std::get<std::string>(target.host),
        http_layer.port,
        http_layer.auth,
        boost::asio::use_awaitable
    );
    set_hop(ctx, target.host);
    co_return LayerInfo{.type = "http", .target = target.resolved_text(http_layer.port)};
}

/// Upgrade the stream to a WebSocket and handshake, offering the layer's
/// subprotocols, then switch to binary or text frames for the one chosen.
/// Fails if the server declines, or chooses none or one not offered (none
/// is accepted only when none was offered).
auto connect_layer(ConnectContext& ctx, WebSocketLayer& layer) -> boost::asio::awaitable<LayerInfo>
{
    namespace http = boost::beast::http;
    namespace ws = boost::beast::websocket;

    auto& ws_stream = ctx.stream.upgrade_websocket().ws();

    // A message and the "\n" added to it fill at most the line buffer
    ws_stream.read_message_max(connection::irc_buffer_size - 1);

    std::string offered;
    for (auto const& subprotocol : layer.subprotocols)
    {
        if (not offered.empty())
        {
            offered += ", ";
        }
        offered += subprotocol;
    }

    ws_stream.set_option(ws::stream_base::decorator(
        [origin = layer.origin, offered](ws::request_type& req) {
            req.set(http::field::user_agent, "snowcone");
            if (not offered.empty())
            {
                req.set(http::field::sec_websocket_protocol, offered);
            }
            if (not origin.empty())
            {
                req.set(http::field::origin, origin);
            }
        }
    ));

    ws::response_type response;
    boost::system::error_code handshake_error;
    co_await ws_stream.async_handshake(
        response, layer.host, layer.path,
        boost::asio::redirect_error(boost::asio::use_awaitable, handshake_error)
    );
    if (handshake_error)
    {
        // Only a refusal has a response to report the status of
        if (handshake_error == ws::error::upgrade_declined)
        {
            throw connection_error{handshake_error, "HTTP " + std::to_string(response.result_int())};
        }
        throw boost::system::system_error{handshake_error};
    }

    // IRCv3 leaves a connection without either subprotocol to fallbacks
    // for legacy servers. Text is the fallback, and only when asked for by
    // offering none: a server that ignores an offer isn't guessed at.
    auto const subprotocol = response[http::field::sec_websocket_protocol];
    auto const was_offered = std::ranges::find(layer.subprotocols, subprotocol) != layer.subprotocols.end();
    if (subprotocol.empty() && layer.subprotocols.empty())
    {
        ws_stream.text(true);
        co_return LayerInfo{.type = "websocket"};
    }
    if (subprotocol.empty())
    {
        throw std::runtime_error{"server chose no IRC subprotocol"};
    }
    if (not was_offered)
    {
        throw std::runtime_error{"server chose unrequested subprotocol " + std::string{subprotocol}};
    }

    if (subprotocol == websocket::binary_subprotocol)
    {
        ws_stream.binary(true);
    }
    else
    {
        ws_stream.text(true);
    }
    co_return LayerInfo{.type = "websocket", .subprotocol = std::string{subprotocol}};
}

/// host:port for display, with an IPv6 literal bracketed
auto host_port(std::string const& host, std::uint16_t const port) -> std::string
{
    // Hostnames can't contain ':', so this is an IPv6 literal
    auto const is_ipv6 = host.find(':') != std::string::npos;
    return (is_ipv6 ? "[" + host + "]" : host) + ":" + std::to_string(port);
}

/// Names the step that establishes a layer (each overload below). Shown to
/// the user, so it leaves out credentials and the WebSocket path, which can
/// hold a token.
auto describe_layer(IpLayer const& layer) -> std::string
{
    return "connecting to " + host_port(layer.host, layer.port);
}

auto describe_layer(LocalLayer const& layer) -> std::string
{
    return "connecting to " + layer.path;
}

auto describe_layer(TlsLayer const& layer) -> std::string
{
    auto const& name = layer.verify.empty() ? layer.sni : layer.verify;
    return name.empty() ? "TLS" : "TLS with " + name;
}

auto describe_layer(Socks4Layer const& layer) -> std::string
{
    return "SOCKS4 proxy to " + host_port(layer.host, layer.port);
}

auto describe_layer(Socks5Layer const& layer) -> std::string
{
    return "SOCKS5 proxy to " + host_port(layer.host, layer.port);
}

auto describe_layer(HttpLayer const& layer) -> std::string
{
    return "HTTP proxy to " + host_port(layer.host, layer.port);
}

auto describe_layer(WebSocketLayer const& layer) -> std::string
{
    return "WebSocket with " + layer.host;
}

/// Text for the user once a layer is established (each overload below)
auto describe_established(LayerInfo const& info, IpLayer const&) -> std::string
{
    return "TCP connected to " + info.endpoint;
}

auto describe_established(LayerInfo const&, LocalLayer const& layer) -> std::string
{
    return "socket connected to " + layer.path;
}

auto describe_established(LayerInfo const&, TlsLayer const& layer) -> std::string
{
    return describe_layer(layer) + " established";
}

auto describe_established(LayerInfo const&, Socks4Layer const& layer) -> std::string
{
    return "SOCKS4 proxy connected to " + host_port(layer.host, layer.port);
}

auto describe_established(LayerInfo const&, Socks5Layer const& layer) -> std::string
{
    return "SOCKS5 proxy connected to " + host_port(layer.host, layer.port);
}

auto describe_established(LayerInfo const&, HttpLayer const& layer) -> std::string
{
    return "HTTP proxy connected to " + host_port(layer.host, layer.port);
}

auto describe_established(LayerInfo const&, WebSocketLayer const& layer) -> std::string
{
    return describe_layer(layer) + " established";
}

} // namespace

auto proxy_address::pick(
    std::span<boost::asio::ip::address const> const addresses,
    std::optional<boost::asio::ip::tcp> const hop,
    bool const ipv4_only
) -> boost::asio::ip::address
{
    std::optional<boost::asio::ip::address> fallback;
    for (auto const& address : addresses)
    {
        if (address.is_v6() && address.to_v6().scope_id() != 0)
        {
            continue;
        }
        if (ipv4_only && not address.is_v4())
        {
            continue;
        }
        auto const family = address.is_v4() ? boost::asio::ip::tcp::v4() : boost::asio::ip::tcp::v6();
        if (not hop || family == *hop)
        {
            return address;
        }
        if (not fallback)
        {
            fallback = address;
        }
    }

    if (fallback)
    {
        return *fallback;
    }
    if (ipv4_only)
    {
        throw boost::system::system_error{socks::SocksErrc::NoIpv4Address};
    }
    throw std::runtime_error{"no address the proxy can use"};
}

auto tls_names::verification(std::string const& host) -> std::string
{
    boost::system::error_code ec;
    auto const address = boost::asio::ip::make_address(host, ec);
    if (ec or not address.is_v6())
    {
        return host;
    }
    return boost::asio::ip::address_v6{address.to_v6().to_bytes()}.to_string();
}

auto tls_names::server_name(std::string const& host) -> std::optional<std::string>
{
    boost::system::error_code ec;
    static_cast<void>(boost::asio::ip::make_address(host, ec));
    if (host.empty() or not ec)
    {
        return std::nullopt;
    }
    return host;
}

auto tls_names::resolve(
    std::optional<std::string_view> const verify,
    std::optional<std::string_view> const sni,
    std::string_view const host
) -> Names
{
    // Whether a non-empty name was given
    auto const named = [](std::optional<std::string_view> const name) {
        return name && not name->empty();
    };
    return Names{
        .verify = std::string{verify ? *verify : named(sni) ? *sni : host},
        .sni = std::string{sni ? *sni : named(verify) ? *verify : host},
    };
}

namespace {

/**
 * @brief Runs body, then lets co_spawn complete even though it was cancelled.
 *
 * After the spawned coroutine finishes, co_spawn co_awaits once more to post
 * its completion. Asio in Boost 1.83 (Debian and Ubuntu's) checks for
 * cancellation there, so a cancelled coroutine that never suspended throws
 * operation_aborted out of the io_context instead of completing its handler.
 * Turning the check off after body, which shares the setting with co_spawn's
 * own frame, keeps the completion; later Boost turns it off itself.
 */
auto completing_when_cancelled(boost::asio::awaitable<void> body) -> boost::asio::awaitable<void>
{
    std::exception_ptr failure;
    try
    {
        co_await std::move(body);
    }
    catch (...)
    {
        failure = std::current_exception();
    }
    co_await boost::asio::this_coro::throw_if_cancelled(false);
    if (failure)
    {
        std::rethrow_exception(failure);
    }
}

} // namespace

auto connection::connect(
    Settings settings,
    Progress progress
) -> boost::asio::awaitable<void>
{
    // A second call would replace the first's handler in cancel_'s slot,
    // freeing the cancellation state that coroutine still uses
    if (std::exchange(connect_called_, true))
    {
        throw std::logic_error{"connect called twice"};
    }
    if (closed_)
    {
        throw boost::system::system_error{boost::asio::error::operation_aborted};
    }

    // The layers run in their own coroutine, bound to cancel_, so close()
    // cancels it however the caller was spawned; the caller's own
    // cancellation is forwarded to cancel_ as well, as terminal, since that
    // coroutine lets only terminal through. Once cancelled, its next
    // co_await throws operation_aborted. settings and progress are moved
    // from during the initiation, which runs inside this co_await. (Plain
    // captures: GCC 11 miscompiles init-captures in coroutines.)
    auto const executor = co_await boost::asio::this_coro::executor;
    auto const weak = weak_from_this();
    co_await boost::asio::async_initiate<decltype(boost::asio::use_awaitable), void(std::exception_ptr)>(
        [this, weak, &executor, &settings, &progress](auto handler) {
            auto caller = boost::asio::get_associated_cancellation_slot(handler);
            if (caller.is_connected())
            {
                // Weak, so the caller's slot never keeps the connection
                // alive; use_awaitable clears it when the layers finish
                caller.assign([weak](boost::asio::cancellation_type const type) {
                    if (auto const self = weak.lock(); self && type != boost::asio::cancellation_type::none)
                    {
                        self->cancel_.emit(boost::asio::cancellation_type::terminal);
                    }
                });
            }
            boost::asio::co_spawn(
                executor,
                completing_when_cancelled(establish(std::move(settings), std::move(progress))),
                boost::asio::bind_cancellation_slot(cancel_.slot(), std::move(handler))
            );
        },
        boost::asio::use_awaitable
    );

    // close() may have come after the last layer, before this resumed
    if (closed_)
    {
        throw boost::system::system_error{boost::asio::error::operation_aborted};
    }

    connected_ = true;
    if (not send_.empty())
    {
        write_actual();
    }
}

auto connection::establish(
    Settings settings,
    Progress progress
) -> boost::asio::awaitable<void>
{
    // close() can arrive while the coroutine is suspended, including in the
    // window after a layer's last operation completed but before this
    // coroutine resumed (e.g. a winning TCP attempt that was already posted).
    // Anything established after close() must be torn down, not returned.
    auto const throw_if_closed = [this] {
        if (closed_)
        {
            stream_.close();
            throw boost::system::system_error{boost::asio::error::operation_aborted};
        }
    };

    ConnectContext ctx{stream_};
    // Tell progress, if any, then stop if it closed the connection
    auto const report = [&](std::string const& text, LayerInfo const* const established) {
        if (progress)
        {
            progress(text, established);
            throw_if_closed();
        }
    };

    std::size_t position = 0;
    // Establish one layer, naming it in any failure, and report it
    auto const connect_one = [&](auto& layer) -> boost::asio::awaitable<void> {
        report(describe_layer(layer), nullptr);
        LayerInfo info;
        try
        {
            info = co_await connect_layer(ctx, layer);
        }
        catch (connection_error const& e)
        {
            throw connection_error{e.code(), describe_layer(layer) + ": " + e.what()};
        }
        catch (boost::system::system_error const& e)
        {
            throw connection_error{e.code(), describe_layer(layer) + ": " + describe_error(e.code())};
        }
        catch (std::runtime_error const& e)
        {
            throw std::runtime_error{describe_layer(layer) + ": " + e.what()};
        }
        throw_if_closed();
        info.layer = position++;
        report(describe_established(info, layer), &info);
    };

    co_await std::visit(connect_one, settings.base);

    for (auto& layer : settings.layers)
    {
        co_await std::visit(connect_one, layer);
    }
}
