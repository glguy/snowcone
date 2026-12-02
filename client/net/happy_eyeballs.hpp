#pragma once

#include <boost/asio.hpp>

#include <string>

namespace happy_eyeballs {

/**
 * @brief Resolve a host and connect using staggered IPv6/IPv4 attempts.
 *
 * The socket must be unopened; an open socket fails with
 * boost::asio::error::already_open. Attempts use fresh sockets, so options or
 * bindings set on socket before this call are not preserved. Every attempt
 * socket is created close-on-exec, so no descriptor opened here can leak into
 * a spawned process. On success, the winning socket is move-assigned into
 * socket on the caller's executor and its endpoint is returned.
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
auto async_connect(
    boost::asio::ip::tcp::socket& socket,
    std::string host,
    std::string service
) -> boost::asio::awaitable<boost::asio::ip::tcp::endpoint>;

}
