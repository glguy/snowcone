#pragma once

#include <boost/asio.hpp>

#include <functional>
#include <optional>
#include <string>
#include <type_traits>

namespace happy_eyeballs {

/// Prepares each attempt's socket, once open and before it connects, as by
/// setting options; an error fails that attempt as a failed open would
template <typename Protocol>
using Setup = std::function<void(boost::asio::basic_stream_socket<Protocol>&, boost::system::error_code&)>;

/**
 * @brief Resolve a host and connect using staggered IPv6/IPv4 attempts.
 *
 * Instantiated for TCP and, where it is built, SCTP (net/sctp.hpp). Names
 * resolve as for TCP, whose addresses and ports serve any protocol.
 *
 * The socket must be unopened; an open socket fails with
 * boost::asio::error::already_open. Attempts use fresh sockets, so options or
 * bindings set on socket before this call are not preserved: setup is where
 * an attempt's options go. Every attempt socket is created close-on-exec, so
 * no descriptor opened here can leak into a spawned process. On success, the
 * winning socket is move-assigned into socket on the caller's executor and
 * its endpoint is returned.
 *
 * With family, only addresses of that family are looked up and tried, as
 * when setup binds each attempt to a local address of it.
 *
 * Errors are delivered through the awaitable and are thrown by co_await as
 * boost::system::system_error. Cancellation through the coroutine's
 * cancellation slot completes with operation_aborted. Every cancellation
 * type other than none (terminal, partial or total) is treated as terminal:
 * the whole operation is abandoned. That is safe because abandoning it has
 * no side effects beyond closing the attempt sockets.
 *
 * Cancellation completes the operation promptly, but an OS resolver blocked
 * in getaddrinfo may retain internal operation state until that call returns.
 */
template <typename Protocol>
auto async_connect(
    boost::asio::basic_stream_socket<Protocol>& socket,
    std::string host,
    std::string service,
    std::type_identity_t<Setup<Protocol>> setup = {},
    std::optional<boost::asio::ip::tcp> family = {}
) -> boost::asio::awaitable<boost::asio::ip::basic_endpoint<Protocol>>;

}
