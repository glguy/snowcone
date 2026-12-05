#pragma once

#include "net/proxyauth.hpp"
#include "net/stream.hpp"

#include <boost/asio.hpp>

#include <cstdint>
#include <string>
#include <type_traits>
#include <variant>

namespace socks {

/// Errors of a SOCKS4 or SOCKS5 connect: the server's reply codes and the
/// client's own protocol checks. Converts implicitly to error_code, in
/// socks_category().
enum class SocksErrc : int
{
    // Errors from a SOCKS5 server
    Succeeded = 0,
    GeneralFailure = 1,
    NotAllowed = 2,
    NetworkUnreachable = 3,
    HostUnreachable = 4,
    ConnectionRefused = 5,
    TtlExpired = 6,
    CommandNotSupported = 7,
    AddressNotSupported = 8,
    // Errors from a SOCKS4 server, its reply codes other than 90 (granted)
    RequestRejected = 91,
    IdentdUnreachable = 92,
    IdentdMismatch = 93,
    // Errors from the client
    WrongVersion = 256,
    NoAcceptableMethods,
    AuthenticationFailed,
    UnsupportedEndpointAddress,
    DomainTooLong,
    UsernameTooLong,
    PasswordTooLong,
    Ipv6NotSupported,
    DomainContainsNul,
    NoIpv4Address,
};

/// The category of SocksErrc: named "socks", with a description of each
/// value and "(unrecognized error)" for any other
auto socks_category() noexcept -> boost::system::error_category const&;

/// The error_code for a SocksErrc, in socks_category(); found by ADL for the
/// implicit conversion
auto make_error_code(SocksErrc) noexcept -> boost::system::error_code;

} // namespace socks

template <>
struct boost::system::is_error_code_enum<socks::SocksErrc> : std::true_type
{
};

namespace socks {

/// Either a hostname or an address. Hostnames are resolved by the proxy
/// server
using Host = std::variant<std::string, boost::asio::ip::address>;

/**
 * @brief Ask the SOCKS5 proxy at the end of stream for a tunnel to host:port
 * (RFC 1928), authenticating with a username and password (RFC 1929) when
 * auth has them.
 *
 * @return The address the proxy reported as bound for the connection
 * @throws boost::system::system_error with a SocksErrc for the proxy's
 * refusal or a protocol error, DomainTooLong, UsernameTooLong or
 * PasswordTooLong (before anything is sent) for a field of 256 bytes or
 * more, or the stream's error
 */
auto connect5(Stream& stream, Host host, std::uint16_t port, proxy::Auth auth)
    -> boost::asio::awaitable<boost::asio::ip::tcp::endpoint>;

/**
 * @brief Ask the SOCKS4 proxy at the end of stream for a tunnel to
 * host:port, with an empty user ID; a hostname is sent with SOCKS4a, and an
 * IPv4-mapped IPv6 address as the IPv4 address it holds.
 *
 * @return The address the proxy reported (often 0.0.0.0:0)
 * @throws boost::system::system_error with a SocksErrc for the proxy's
 * refusal or a protocol error, Ipv6NotSupported for any other IPv6 address,
 * DomainContainsNul for a hostname holding a NUL, or the stream's error
 */
auto connect4(Stream& stream, Host host, std::uint16_t port)
    -> boost::asio::awaitable<boost::asio::ip::tcp::endpoint>;

} // namespace socks
