#include "socks.hpp"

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

} // namespace socks

