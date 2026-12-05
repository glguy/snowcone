#include "net/socks.hpp"

#include <boost/endian/conversion.hpp>

#include <algorithm>
#include <stdexcept>
#include <string_view>
#include <vector>

namespace socks {

namespace {

struct SocksErrCategory final : boost::system::error_category
{
    char const* name() const noexcept override;
    std::string message(int) const override;
};

char const* SocksErrCategory::name() const noexcept
{
    return "socks";
}

std::string SocksErrCategory::message(int ev) const
{
    switch (static_cast<SocksErrc>(ev))
    {
    case SocksErrc::Succeeded:
        return "succeeded";
    case SocksErrc::GeneralFailure:
        return "general SOCKS server failure";
    case SocksErrc::NotAllowed:
        return "connection not allowed by ruleset";
    case SocksErrc::NetworkUnreachable:
        return "network unreachable";
    case SocksErrc::HostUnreachable:
        return "host unreachable";
    case SocksErrc::ConnectionRefused:
        return "connection refused";
    case SocksErrc::TtlExpired:
        return "TTL expired";
    case SocksErrc::CommandNotSupported:
        return "command not supported";
    case SocksErrc::AddressNotSupported:
        return "address type not supported";
    case SocksErrc::WrongVersion:
        return "bad server protocol version";
    case SocksErrc::NoAcceptableMethods:
        return "server rejected authentication methods";
    case SocksErrc::AuthenticationFailed:
        return "server rejected authentication";
    case SocksErrc::UnsupportedEndpointAddress:
        return "server sent unknown endpoint address";
    case SocksErrc::DomainTooLong:
        return "domain name too long";
    case SocksErrc::UsernameTooLong:
        return "username too long";
    case SocksErrc::PasswordTooLong:
        return "password too long";
    case SocksErrc::RequestRejected:
        return "request rejected or failed";
    case SocksErrc::IdentdUnreachable:
        return "request rejected: the proxy could not reach identd on the client";
    case SocksErrc::IdentdMismatch:
        return "request rejected: identd reported a different user";
    case SocksErrc::Ipv6NotSupported:
        return "SOCKS4 cannot connect to an IPv6 address";
    case SocksErrc::DomainContainsNul:
        return "domain name contains a NUL byte";
    case SocksErrc::NoIpv4Address:
        return "no IPv4 address for SOCKS4";
    default:
        return "(unrecognized error)";
    }
}

} // namespace

auto socks_category() noexcept -> boost::system::error_category const&
{
    static SocksErrCategory const category;
    return category;
}

auto make_error_code(SocksErrc const err) noexcept -> boost::system::error_code
{
    return boost::system::error_code{static_cast<int>(err), socks_category()};
}

namespace {

using boost::asio::use_awaitable;
using Buffer = std::vector<std::uint8_t>;

/// A visitor made of several lambdas, one per alternative
template <class... Ts>
struct overloaded : Ts...
{
    using Ts::operator()...;
};

/// The version byte of SOCKS5 requests and replies
constexpr std::uint8_t socks5_version = 5;
/// The version byte of SOCKS5 username/password authentication (RFC 1929)
constexpr std::uint8_t socks5_auth_version = 1;
/// The version byte of SOCKS4 requests
constexpr std::uint8_t socks4_version = 4;
/// SOCKS4 replies carry version 0; some servers send socks4_version instead
constexpr std::uint8_t socks4_reply_version = 0;
/// The SOCKS4 reply code for a granted request
constexpr std::uint8_t socks4_granted = 90;

constexpr std::uint8_t command_connect = 1;

namespace auth_method {
    constexpr std::uint8_t none = 0;
    constexpr std::uint8_t username_password = 2;
}

namespace address_type {
    constexpr std::uint8_t ipv4 = 1;
    constexpr std::uint8_t domain_name = 3;
    constexpr std::uint8_t ipv6 = 4;
}

[[noreturn]] auto fail(SocksErrc const err) -> void
{
    throw boost::system::system_error{err};
}

/// Send buffer, then read exactly n bytes back into it
auto transact(Stream& stream, Buffer& buffer, std::size_t const n) -> boost::asio::awaitable<void>
{
    co_await boost::asio::async_write(stream, boost::asio::buffer(buffer), use_awaitable);
    buffer.resize(n);
    co_await boost::asio::async_read(stream, boost::asio::buffer(buffer), use_awaitable);
}

/// Read exactly n bytes into buffer
auto receive(Stream& stream, Buffer& buffer, std::size_t const n) -> boost::asio::awaitable<void>
{
    buffer.resize(n);
    co_await boost::asio::async_read(stream, boost::asio::buffer(buffer), use_awaitable);
}

/// Append thing after a one-byte length; the caller ensures it is under
/// 256 bytes
auto push_size_prefixed(Buffer& buffer, std::string_view const thing) -> void
{
    buffer.push_back(static_cast<std::uint8_t>(thing.size()));
    buffer.insert(buffer.end(), thing.begin(), thing.end());
}

/// Append the port, big-endian
auto push_port(Buffer& buffer, std::uint16_t const port) -> void
{
    buffer.push_back(static_cast<std::uint8_t>(port >> 8));
    buffer.push_back(static_cast<std::uint8_t>(port));
}

/// Append a SOCKS5 address: its type, then a length-prefixed hostname
/// (already checked to be under 256 bytes) or a fixed-length address
auto push_host(Buffer& buffer, Host const& host) -> void
{
    std::visit(overloaded{
        [&buffer](std::string const& hostname) {
            buffer.push_back(address_type::domain_name);
            push_size_prefixed(buffer, hostname);
        },
        [&buffer](boost::asio::ip::address const& address) {
            if (address.is_v4())
            {
                auto const bytes = address.to_v4().to_bytes();
                buffer.push_back(address_type::ipv4);
                buffer.insert(buffer.end(), bytes.begin(), bytes.end());
            }
            else if (address.is_v6())
            {
                auto const bytes = address.to_v6().to_bytes();
                buffer.push_back(address_type::ipv6);
                buffer.insert(buffer.end(), bytes.begin(), bytes.end());
            }
            else
            {
                throw std::logic_error{"unexpected address type"};
            }
        },
    }, host);
}

/// The address in bytes, then a big-endian port
template <typename Address>
auto read_endpoint(Buffer const& buffer) -> boost::asio::ip::tcp::endpoint
{
    typename Address::bytes_type bytes;
    std::copy_n(buffer.begin(), bytes.size(), bytes.begin());
    auto const port = boost::endian::load_big_u16(&buffer[bytes.size()]);
    return {Address{bytes}, port};
}

} // namespace

auto connect5(Stream& stream, Host const host, std::uint16_t const port, proxy::Auth const auth)
    -> boost::asio::awaitable<boost::asio::ip::tcp::endpoint>
{
    // Lengths that must fit in a byte are checked before anything is sent
    auto const* const hostname = std::get_if<std::string>(&host);
    if (hostname && hostname->size() >= 256)
    {
        fail(SocksErrc::DomainTooLong);
    }
    auto const* const plain = std::get_if<proxy::UsernamePasswordCredential>(&auth);
    if (plain && plain->username.size() >= 256)
    {
        fail(SocksErrc::UsernameTooLong);
    }
    if (plain && plain->password.size() >= 256)
    {
        fail(SocksErrc::PasswordTooLong);
    }

    // Offer the one method the credentials call for
    // +----+----------+----------+      +----+--------+
    // |VER | NMETHODS | METHODS  |  ->  |VER | METHOD |
    // +----+----------+----------+      +----+--------+
    auto const wanted = plain ? auth_method::username_password : auth_method::none;
    Buffer buffer{socks5_version, 1, wanted};
    co_await transact(stream, buffer, 2);
    if (socks5_version != buffer[0])
    {
        fail(SocksErrc::WrongVersion);
    }
    if (wanted != buffer[1])
    {
        fail(SocksErrc::NoAcceptableMethods);
    }

    if (plain)
    {
        // +----+------+----------+------+----------+      +----+--------+
        // |VER | ULEN |  UNAME   | PLEN |  PASSWD  |  ->  |VER | STATUS |
        // +----+------+----------+------+----------+      +----+--------+
        buffer = {socks5_auth_version};
        push_size_prefixed(buffer, plain->username);
        push_size_prefixed(buffer, plain->password);
        co_await transact(stream, buffer, 2);
        if (socks5_auth_version != buffer[0])
        {
            fail(SocksErrc::WrongVersion);
        }
        if (0 != buffer[1]) // any other status is a failure
        {
            fail(SocksErrc::AuthenticationFailed);
        }
    }

    // +----+-----+-------+------+----------+----------+
    // |VER | CMD |  RSV  | ATYP | DST.ADDR | DST.PORT |
    // +----+-----+-------+------+----------+----------+
    // and the reply, with REP for CMD and BND for DST
    buffer = {socks5_version, command_connect, 0};
    push_host(buffer, host);
    push_port(buffer, port);
    co_await transact(stream, buffer, 4);
    if (socks5_version != buffer[0])
    {
        fail(SocksErrc::WrongVersion);
    }
    // RFC 1928 assigns 1 to 8; anything else is reported as a general
    // failure, rather than as a SOCKS4 code that shares its value
    if (auto const reply = buffer[1]; reply != 0)
    {
        fail(reply <= static_cast<std::uint8_t>(SocksErrc::AddressNotSupported)
            ? static_cast<SocksErrc>(reply)
            : SocksErrc::GeneralFailure);
    }
    if (0 != buffer[2])
    {
        fail(SocksErrc::GeneralFailure);
    }

    // The bound address; a domain name is rejected
    switch (buffer[3])
    {
    case address_type::ipv4:
        co_await receive(stream, buffer, 4 + 2);
        co_return read_endpoint<boost::asio::ip::address_v4>(buffer);
    case address_type::ipv6:
        co_await receive(stream, buffer, 16 + 2);
        co_return read_endpoint<boost::asio::ip::address_v6>(buffer);
    default:
        fail(SocksErrc::UnsupportedEndpointAddress);
    }
}

auto connect4(Stream& stream, Host const host, std::uint16_t const port)
    -> boost::asio::awaitable<boost::asio::ip::tcp::endpoint>
{
    // +----+----+---------+---------+-----------+------------------+
    // | VN | CD | DSTPORT |  DSTIP  | USERID\0  | (4a) HOSTNAME\0  |
    // +----+----+---------+---------+-----------+------------------+
    auto const* const hostname = std::get_if<std::string>(&host);
    if (hostname && hostname->find('\0') != std::string::npos)
    {
        fail(SocksErrc::DomainContainsNul);
    }

    Buffer buffer{socks4_version, command_connect};
    push_port(buffer, port);
    if (hostname)
    {
        // SOCKS4a: the invalid address 0.0.0.1, then the name after the ID
        buffer.insert(buffer.end(), {0, 0, 0, 1});
    }
    else
    {
        auto const& address = std::get<boost::asio::ip::address>(host);
        boost::asio::ip::address_v4 v4;
        if (address.is_v4())
        {
            v4 = address.to_v4();
        }
        else if (address.to_v6().is_v4_mapped())
        {
            v4 = boost::asio::ip::make_address_v4(boost::asio::ip::v4_mapped, address.to_v6());
        }
        else
        {
            fail(SocksErrc::Ipv6NotSupported);
        }
        auto const bytes = v4.to_bytes();
        buffer.insert(buffer.end(), bytes.begin(), bytes.end());
    }
    buffer.push_back(0); // empty user ID
    if (hostname)
    {
        buffer.insert(buffer.end(), hostname->begin(), hostname->end());
        buffer.push_back(0);
    }

    // +----+----+---------+---------+
    // | VN | CD | DSTPORT |  DSTIP  |
    // +----+----+---------+---------+
    co_await transact(stream, buffer, 8);
    if (socks4_reply_version != buffer[0] && socks4_version != buffer[0])
    {
        fail(SocksErrc::WrongVersion);
    }
    switch (auto const reply = buffer[1])
    {
    case socks4_granted:
        break;
    case static_cast<std::uint8_t>(SocksErrc::RequestRejected):
    case static_cast<std::uint8_t>(SocksErrc::IdentdUnreachable):
    case static_cast<std::uint8_t>(SocksErrc::IdentdMismatch):
        fail(static_cast<SocksErrc>(reply));
    default:
        // Not passed through: a code such as 0 would read as success
        fail(SocksErrc::RequestRejected);
    }

    // The address comes after the port here
    boost::asio::ip::address_v4::bytes_type bytes;
    std::copy_n(buffer.begin() + 4, bytes.size(), bytes.begin());
    co_return boost::asio::ip::tcp::endpoint{boost::asio::ip::address_v4{bytes}, boost::endian::load_big_u16(&buffer[2])};
}

} // namespace socks
