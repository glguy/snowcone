#include "net/connection.hpp"

#include "net/cloexec.hpp"
#include "net/describe.hpp"
#include "net/errors.hpp"
#include "net/happy_eyeballs.hpp"
#include "net/sctp.hpp"
#include "net/httpconnect.hpp"
#include "net/socks.hpp"
#include "net/tls.hpp"
#include "net/websocket.hpp"

#include <boost/beast/http/field.hpp>
#include <boost/beast/websocket/error.hpp>
#include <boost/beast/websocket/rfc6455.hpp>
#include <boost/beast/websocket/stream_base.hpp>

#include <algorithm>
#include <cerrno>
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
        if (send_.size() + sending_.size() + cmd.size() > send_limit)
        {
            failure_ = "send queue full: the server isn't reading";
            close();
            return;
        }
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

/// address:port, with an IPv6 address bracketed
auto endpoint_text(boost::asio::ip::tcp::endpoint const& endpoint) -> std::string
{
    std::ostringstream os;
    os << endpoint;
    return os.str();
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

/**
 * @brief Connect socket to the layer's host with happy eyeballs, from its
 * local address when it has one.
 *
 * @param socket Unopened socket
 * @param layer IpLayer or SctpLayer
 * @param setup Prepares each attempt, before it is bound; may be empty
 * @throws connection_error when the local address can't be used, or the host
 * has no address of its family; otherwise as happy_eyeballs::async_connect
 */
template <typename Protocol, typename Layer>
auto connect_host(
    boost::asio::basic_stream_socket<Protocol>& socket,
    Layer const& layer,
    happy_eyeballs::Setup<Protocol> setup
) -> boost::asio::awaitable<boost::asio::ip::basic_endpoint<Protocol>>
{
    using boost::asio::ip::tcp;

    auto const& local = layer.local_address;
    std::optional<tcp> family;
    if (local)
    {
        family = local->is_v4() ? tcp::v4() : tcp::v6();
    }

    boost::system::error_code bind_error;
    // By reference: no attempt is prepared once this has resumed
    happy_eyeballs::Setup<Protocol> const prepare =
        [&setup, &local, &bind_error](boost::asio::basic_stream_socket<Protocol>& attempt, boost::system::error_code& ec) {
            if (setup)
            {
                setup(attempt, ec);
            }
            if (local && not ec)
            {
                attempt.bind({*local, 0}, ec);
                if (ec)
                {
                    bind_error = ec;
                }
            }
        };

    try
    {
        co_return co_await happy_eyeballs::async_connect(socket, layer.host, std::to_string(layer.port), prepare, family);
    }
    catch (boost::system::system_error const& e)
    {
        if (bind_error && e.code() == bind_error)
        {
            throw connection_error{e.code(), "cannot use the local address: " + describe_error(e.code())};
        }
        if (local && (e.code() == boost::asio::error::host_not_found || e.code() == boost::asio::error::no_data))
        {
            throw connection_error{e.code(), local->is_v4()
                ? "no IPv4 address found for the host, and the local address is IPv4"
                : "no IPv6 address found for the host, and the local address is IPv6"};
        }
        throw;
    }
}

/// Reset the stream to TCP and connect to the host with happy eyeballs,
/// then set TCP_NODELAY and the buffer sizes
auto connect_layer(ConnectContext& ctx, IpLayer& layer) -> boost::asio::awaitable<LayerInfo>
{
    auto& socket = ctx.stream.reset_ip();
    auto const endpoint = co_await connect_host<boost::asio::ip::tcp>(socket, layer, {});

    // The socket was opened close-on-exec by happy_eyeballs.
    boost::system::error_code ignored;
    socket.set_option(boost::asio::ip::tcp::no_delay{true}, ignored);
    set_buffer_size(socket, connection::irc_buffer_size);
    ctx.hop_protocol = endpoint.protocol();
    co_return LayerInfo{.type = "tcp", .endpoint = endpoint_text(endpoint)};
}

/// Reset the stream to SCTP and connect to the host with happy eyeballs,
/// each attempt with the IRC options (net/sctp.hpp), then set the buffer
/// sizes. Where SCTP isn't built, fails.
auto connect_layer(ConnectContext& ctx, SctpLayer& layer) -> boost::asio::awaitable<LayerInfo>
{
#ifdef SNOWCONE_HAVE_KERNEL_SCTP
    auto& socket = ctx.stream.reset_sctp();
    net::sctp::endpoint endpoint;
    try
    {
        endpoint = co_await connect_host<net::sctp>(socket, layer, net::set_irc_options);
    }
    catch (boost::system::system_error const& e)
    {
        // what opening a socket says when the kernel has no SCTP
        if (e.code() == boost::system::errc::protocol_not_supported
            || e.code() == boost::system::error_code{ESOCKTNOSUPPORT, boost::system::system_category()})
        {
            throw connection_error{e.code(), "this system's kernel has no SCTP (is the sctp module loaded?)"};
        }
        throw;
    }

    set_buffer_size(socket, connection::irc_buffer_size);
    auto const address = endpoint.address();
    ctx.hop_protocol = address.is_v4() ? boost::asio::ip::tcp::v4() : boost::asio::ip::tcp::v6();
    co_return LayerInfo{.type = "sctp", .endpoint = endpoint_text({address, endpoint.port()})};
#else
    static_cast<void>(ctx);
    static_cast<void>(layer);
    throw std::runtime_error{"SCTP is supported only on Linux"};
    co_return LayerInfo{}; // a coroutine needs a co_return
#endif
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

/// Wrap the stream in TLS and handshake (tls.hpp)
auto connect_layer(ConnectContext& ctx, TlsLayer& layer) -> boost::asio::awaitable<LayerInfo>
{
    return tls::connect(ctx.stream, layer);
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
    auto const endpoint = co_await socks::connect4(ctx.stream, target.host, socks_layer.port);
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
    auto const endpoint = co_await socks::connect5(ctx.stream, target.host, socks_layer.port, std::move(socks_layer.auth));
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
    // Named: GCC 12 mishandles a conditional's temporary inside co_await
    auto const host = address ? address->to_string() : std::get<std::string>(target.host);
    co_await httpconnect::connect(ctx.stream, host, http_layer.port, http_layer.auth);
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
