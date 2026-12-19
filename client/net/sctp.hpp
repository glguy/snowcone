#pragma once
/**
 * @file sctp.hpp
 * @brief SCTP for Asio, over the Linux kernel's one-to-one sockets
 *
 * A one-to-one SCTP socket (SOCK_STREAM, IPPROTO_SCTP) connects, reads and
 * writes as a TCP socket does, so Asio's basic_stream_socket drives it once
 * it has a protocol class. Only the socket options here are SCTP's own.
 *
 * Available where SNOWCONE_HAVE_KERNEL_SCTP is defined: Linux, built with
 * the kernel's <linux/sctp.h>. A kernel without SCTP still fails to open a
 * socket, with protocol_not_supported or socket_type_not_supported.
 */

#ifdef SNOWCONE_HAVE_KERNEL_SCTP

#include <boost/asio/basic_socket_acceptor.hpp>
#include <boost/asio/basic_stream_socket.hpp>
#include <boost/asio/ip/basic_endpoint.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/system/error_code.hpp>

#include <cstddef>
#include <stdexcept>

#include <netinet/in.h>
#include <sys/socket.h>
// after sys/socket.h, for struct sockaddr_storage
#include <linux/sctp.h>

namespace net {

/// SCTP as an Asio protocol: one-to-one sockets, IPv4 or IPv6
class sctp
{
public:
    using endpoint = boost::asio::ip::basic_endpoint<sctp>;
    using socket = boost::asio::basic_stream_socket<sctp>;
    using acceptor = boost::asio::basic_socket_acceptor<sctp>;

    static auto v4() noexcept -> sctp { return sctp{AF_INET}; }
    static auto v6() noexcept -> sctp { return sctp{AF_INET6}; }

    auto family() const noexcept -> int { return family_; }
    auto type() const noexcept -> int { return SOCK_STREAM; }
    auto protocol() const noexcept -> int { return IPPROTO_SCTP; }

    friend auto operator==(sctp, sctp) -> bool = default;

    /// The most bytes to hand one write. Each write is one SCTP message:
    /// Linux refuses a message larger than the send buffer whole (EMSGSIZE),
    /// where TCP would take part of it, and a large one stalls a bulk send
    /// on acknowledgements (1 MB over loopback in 64 KiB messages takes
    /// seconds, in 16 KiB ones milliseconds).
    static std::size_t constexpr max_write = 16384;

    /// An SCTP endpoint at a TCP endpoint's address and port: the two
    /// protocols share port numbers, so a name resolved for TCP serves
    static auto to_endpoint(boost::asio::ip::tcp::endpoint const& e) -> endpoint
    {
        return endpoint{e.address(), e.port()};
    }

    /**
     * @brief A socket option at level IPPROTO_SCTP holding a T, settable
     * and gettable with Asio's set_option and get_option
     *
     * @tparam Name the option's name, as SCTP_NODELAY
     * @tparam T the option's value: int for a flag, else the kernel's struct
     */
    template <int Name, typename T>
    class option
    {
        T value_{};

    public:
        option() = default;
        explicit option(T const& value) : value_{value} {}

        auto value() const noexcept -> T const& { return value_; }

        template <typename Protocol>
        auto level(Protocol const&) const noexcept -> int { return IPPROTO_SCTP; }
        template <typename Protocol>
        auto name(Protocol const&) const noexcept -> int { return Name; }
        template <typename Protocol>
        auto data(Protocol const&) noexcept -> void* { return &value_; }
        template <typename Protocol>
        auto data(Protocol const&) const noexcept -> void const* { return &value_; }
        template <typename Protocol>
        auto size(Protocol const&) const noexcept -> std::size_t { return sizeof value_; }

        /// For get_option: the kernel wrote size bytes
        template <typename Protocol>
        auto resize(Protocol const&, std::size_t const size) -> void
        {
            if (size != sizeof value_)
            {
                throw std::length_error{"SCTP socket option of an unexpected size"};
            }
        }
    };

    /// Send each message at once, not held to be bundled with the next
    using nodelay = option<SCTP_NODELAY, int>;
    /// Streams asked for, and the retries and timeout of INIT
    using initmsg = option<SCTP_INITMSG, sctp_initmsg>;
    /// Retransmission timeouts, in milliseconds
    using rtoinfo = option<SCTP_RTOINFO, sctp_rtoinfo>;
    /// Heartbeats and retransmissions of a path, or of all of them
    using peer_addr_params = option<SCTP_PEER_ADDR_PARAMS, sctp_paddrparams>;
    /// Retransmissions of the association as a whole
    using assocparams = option<SCTP_ASSOCINFO, sctp_assocparams>;
    /// One kind of notification, on or off
    using event = option<SCTP_EVENT, sctp_event>;

private:
    explicit sctp(int const family) noexcept : family_{family} {}
    int family_;
};

/**
 * @brief Set the options an IRC connection uses on an open SCTP socket,
 * before it connects. They match solanum's, so both ends give up on a dead
 * path or association at about the same time:
 *
 * - nodelay
 * - one stream each way
 * - retransmission timeout from 3 s, between 1 s and 10 s
 * - a heartbeat every 5 s on every path, and up to 50 retransmissions on a
 *   path and on the association before they are given up
 * - every notification off: a read on a one-to-one socket can't tell one
 *   from data
 *
 * @param socket an open socket, not yet connected
 * @param ec set on the first option the kernel refused
 */
auto set_irc_options(sctp::socket& socket, boost::system::error_code& ec) -> void;

} // namespace net

#endif
