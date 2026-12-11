#pragma once
/**
 * @file connection.hpp
 * @brief One IRC connection, established through its layers
 */

#include "net/settings.hpp"
#include "net/stream.hpp"

#include <boost/asio.hpp>

#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace proxy_address {
    /**
     * @brief The one address to send a proxy for a name resolved here.
     *
     * Scoped IPv6 addresses (fe80::1%en0) are skipped: their scope names an
     * interface on this host, which means nothing on the proxy's. With
     * ipv4_only (SOCKS4), so are IPv6 addresses. Of the rest, the first of
     * the hop's family is picked, or else the first: a proxy reached over
     * IPv6 is the more likely to reach IPv6 targets.
     *
     * @param addresses the resolver's answer, in its order
     * @param hop the family the proxy was reached over, when known
     * @throws boost::system::system_error NoIpv4Address when ipv4_only finds
     * no IPv4 address
     * @throws std::runtime_error when no address is left
     */
    auto pick(
        std::span<boost::asio::ip::address const> addresses,
        std::optional<boost::asio::ip::tcp> hop,
        bool ipv4_only
    ) -> boost::asio::ip::address;
}

/// One IRC connection: the stream through its layers, and the outgoing
/// bytes queued until it is connected
class connection final : public std::enable_shared_from_this<connection>
{
public:
    static std::size_t constexpr irc_buffer_size = 131'072;

    /// The most bytes held unsent, those being written included. A server
    /// that stops reading while it keeps sending, PINGs say, would otherwise
    /// have every reply queued here without end.
    static std::size_t constexpr send_limit = 4 * 1024 * 1024;

private:
    Stream stream_;
    /// Emitted (terminal) by the first close(); bound to the coroutine that
    /// establishes the layers, so it aborts whatever that is waiting on
    boost::asio::cancellation_signal cancel_;
    bool closed_ = false;
    bool connected_ = false;
    bool connect_called_ = false;

    /// @brief The bytes held for async_write
    std::vector<char> sending_;

    /// @brief The bytes accumulated for the next write
    std::vector<char> send_;

    /// Why the connection closed itself, when it did; empty otherwise
    std::string failure_;

public:
    /// Told as each layer starts and, with what was found out, as it is
    /// established; the text is for the user. It may close the connection:
    /// then it isn't called again, and no later layer sends anything.
    using Progress = std::function<void(std::string const& text, LayerInfo const* established)>;

    /// An unconnected connection; use create(), since writes need
    /// shared_from_this
    connection(boost::asio::io_context&);

    auto operator=(connection const&) -> connection& = delete;
    auto operator=(connection&&) -> connection& = delete;
    connection(connection const&) = delete;
    connection(connection&&) = delete;

    /// A new, unconnected connection on io_context
    auto static create(boost::asio::io_context& io_context) -> std::shared_ptr<connection>
    {
        return std::make_shared<connection>(io_context);
    }

    /// The stream for reading, once connect() has returned
    auto get_stream() -> Stream&
    {
        return stream_;
    }

    // Queue messages for writing
    /**
     * @brief Write a message to the output stream
     *
     * The bytes are queued and sent once connect() has finished, in order
     * with every earlier write. Nothing is queued after close(), and an
     * empty message is ignored. A write error is not reported; it stops
     * sending until the next write. A message that would hold more than
     * send_limit bytes unsent isn't queued: the connection closes, with
     * failure() saying why.
     *
     * @param msg The string to write including any needed line-terminators
     */
    auto write(std::string_view msg) -> void;

    /**
     * @brief Abruptly close the connection.
     *
     * Safe to call more than once. Never invokes callbacks into Lua; pending
     * operations complete later via the io_context. Must be called on the
     * io_context's thread.
     */
    auto close() -> void;

    /**
     * @brief Has close() been called?
     *
     * Lets code that resumes after running a callback notice that the
     * callback closed the connection.
     */
    auto closed() const noexcept -> bool
    {
        return closed_;
    }

    /**
     * @brief Why the connection closed itself, or empty
     *
     * Set when a write found the send queue full; the session ends with it
     * as its error, not as a local close.
     */
    auto failure() const noexcept -> std::string const&
    {
        return failure_;
    }

    /**
     * @brief Initiate a connection to the IRC server
     * 
     * @param settings Parameters needed to establish a text stream with the server.
     * @param progress Called as each layer starts and finishes; may be empty
     * @throws connection_error when a layer fails with an error code, else
     * std::runtime_error; either way what() starts by naming the layer. If
     * the connection is or becomes closed, throws boost::system::system_error
     * with operation_aborted instead, as it does when the awaiting
     * coroutine is cancelled (any type) while it runs. Call at most once:
     * a second call throws std::logic_error.
     */
    auto connect(Settings settings, Progress progress = {}) -> boost::asio::awaitable<void>;

private:
    /// Establish each layer in turn, reporting progress (connect's work, run
    /// in its own coroutine bound to cancel_)
    auto establish(Settings settings, Progress progress) -> boost::asio::awaitable<void>;

    /// Move the queued bytes into sending_ and write them; on success, any
    /// bytes queued meanwhile are written next
    auto write_actual() -> void;
};
