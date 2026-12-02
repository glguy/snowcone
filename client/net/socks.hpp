#pragma once

#include <boost/asio.hpp>
#include <boost/endian.hpp>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "proxyauth.hpp"

namespace socks {

using proxy::Auth;
using proxy::NoCredential;
using proxy::UsernamePasswordCredential;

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

/// The protocol version spoken to the proxy
enum class Version : std::uint8_t
{
    /// SOCKS4, with the SOCKS4a extension for hostnames; IPv4 only, and no
    /// authentication
    Socks4 = 4,
    /// SOCKS5 (RFC 1928), with RFC 1929 username/password authentication
    Socks5 = 5,
};

namespace detail {
    template <typename T>
    concept RecvState = requires {
        {  T::READ } -> std::convertible_to<std::size_t>;
    };

    /// A visitor made of several lambdas, one per alternative
    template <class... Ts>
    struct overloaded : Ts...
    {
        using Ts::operator()...;
    };
    template <class... Ts>
    overloaded(Ts...) -> overloaded<Ts...>;

    /// The wire byte of an enumeration whose values are single bytes
    template <typename E>
    requires std::same_as<std::underlying_type_t<E>, std::uint8_t>
    constexpr auto to_byte(E const e) -> std::uint8_t
    {
        return static_cast<std::uint8_t>(e);
    }

    /// The version byte of SOCKS5 requests and replies
    inline constexpr std::uint8_t socks5_version = to_byte(Version::Socks5);
    /// The version byte of SOCKS5 username/password authentication (RFC 1929)
    inline constexpr std::uint8_t socks5_auth_version = 1;

    /// The version byte of SOCKS4 requests
    inline constexpr std::uint8_t socks4_version = to_byte(Version::Socks4);
    /// SOCKS4 replies carry version 0; some servers send socks4_version instead
    inline constexpr std::uint8_t socks4_reply_version = 0;
    /// The SOCKS4 reply code for a granted request
    inline constexpr std::uint8_t socks4_granted = 90;

    enum class AuthMethod : std::uint8_t
    {
        NoAuth = 0,
        Gssapi = 1,
        UsernamePassword = 2,
        NoAcceptableMethods = 255,
    };

    enum class Command : std::uint8_t
    {
        Connect = 1,
        Bind = 2,
        UdpAssociate = 3,
    };

    enum class AddressType : std::uint8_t
    {
        IPv4 = 1,
        DomainName = 3,
        IPv6 = 4,
    };

    template <typename AsyncStream>
    struct SocksImplementation
    {
        /// @brief Socket to SOCKS server
        AsyncStream& socket_;

        // Not const: the operation is moved at every step, and const members
        // would be copied instead

        /// @brief Protocol version spoken to the server
        Version version_;

        /// @brief Target hostname
        Host host_;

        /// @brief Target port number
        boost::endian::big_uint16_t port_;

        /// @brief SOCKS server authentication parameters
        Auth auth_;

        /// buffer used to back async read/write operations
        std::vector<uint8_t> buffer_;

        // Representations of states in the protocol
        struct Start
        {
        };
        struct HelloRecvd
        {
            static constexpr std::size_t READ = 2; // version, method
        };
        struct AuthRecvd
        {
            static constexpr std::size_t READ = 2; // subversion, status
        };
        struct ReplyRecvd
        {
            static constexpr std::size_t READ = 4; // version, reply, reserved, address-tag
        };
        struct FinishIpv4
        {
            static constexpr std::size_t READ = 6; // ipv4 + port = 6 bytes
        };
        struct FinishIpv6
        {
            static constexpr std::size_t READ = 18; // ipv6 + port = 18 bytes
        };
        struct Reply4Recvd
        {
            static constexpr std::size_t READ = 8; // version, reply, port, ipv4
        };

        /// @brief State when the application needs to receive some bytes
        /// @tparam Next State to transistion to after read is successful
        template <RecvState Next>
        struct Sent
        {
        };

        /// @brief intermediate completion callback: completes with the error
        /// if the last read or write failed, else runs the state's step
        /// @tparam Self type of enclosing intermediate completion handler
        /// @tparam State protocol state tag type
        /// @param self enclosing intermediate completion handler
        /// @param state protocol state tag value
        /// @param error error code of read/write operation
        /// @param size bytes read or written (unused)
        template <typename Self, typename State = Start>
        auto operator()(
            Self& self,
            State state = {},
            boost::system::error_code const error = {},
            std::size_t = 0
        ) -> void
        {
            if (error)
            {
                self.complete(error, {});
            }
            else
            {
                step(self, state);
            }
        }

        /// @brief Write the buffer to the socket and then read Next::READ
        /// bytes back into the buffer
        /// @tparam Next state to resume after read
        /// @tparam Self type of enclosing intermediate completion handler
        /// @param self enclosing intermediate completion handler
        template <RecvState Next, typename Self>
        auto transact(Self& self) -> void
        {
            // buffer_ lives in self: take the view before self is moved, since
            // the order arguments are evaluated in is unspecified
            auto const buffer = boost::asio::buffer(buffer_);
            boost::asio::async_write(
                socket_,
                buffer,
                boost::asio::prepend(std::move(self), Sent<Next>{})
            );
        }

        /// @brief Notify the caller of a failure and terminate the protocol
        /// @param self intermediate completion handler
        /// @param err error code to return to the caller
        static auto failure(auto& self, SocksErrc const err) -> void
        {
            self.complete(err, {});
        }

        /// @brief Append thing to the buffer after a one-byte length; the
        /// caller ensures it is under 256 bytes
        auto push_size_prefixed(std::string_view const thing) -> void
        {
            buffer_.push_back(static_cast<std::uint8_t>(thing.size()));
            buffer_.insert(buffer_.end(), thing.begin(), thing.end());
        }

        /// @brief Encode the target host (address type and address) at the
        /// end of the buffer. A hostname must already be checked to be
        /// under 256 bytes.
        /// @throws std::logic_error for an address neither v4 nor v6
        auto push_host() -> void
        {
            std::visit(overloaded {
                [this](std::string const& hostname) {
                    buffer_.push_back(to_byte(AddressType::DomainName));
                    push_size_prefixed(hostname);
                },
                // Addresses are fixed-length, so they have no length prefix
                [this](boost::asio::ip::address const& address) {
                    if (address.is_v4())
                    {
                        auto const bytes = address.to_v4().to_bytes();
                        buffer_.push_back(to_byte(AddressType::IPv4));
                        buffer_.insert(buffer_.end(), bytes.begin(), bytes.end());
                    }
                    else if (address.is_v6())
                    {
                        auto const bytes = address.to_v6().to_bytes();
                        buffer_.push_back(to_byte(AddressType::IPv6));
                        buffer_.insert(buffer_.end(), bytes.begin(), bytes.end());
                    }
                    else
                    {
                        throw std::logic_error{"unexpected address type"};
                    }
                }},
                host_);
        }

        /// @brief Push the configured port number into the send buffer
        auto push_port() -> void
        {
            buffer_.insert(buffer_.end(), port_.data(), port_.data() + 2);
        }

        /// @brief Read bytes needed by Next state from the socket and then proceed to Next state
        /// @tparam Self type of enclosing intermediate completion handler
        /// @tparam Next state to transition to after read
        /// @param self enclosing intermediate completion handler
        template <typename Self, RecvState Next>
        auto step(Self& self, Sent<Next>) -> void
        {
            buffer_.resize(Next::READ);
            auto const buffer = boost::asio::buffer(buffer_); // before self is moved
            boost::asio::async_read(
                socket_,
                buffer,
                boost::asio::prepend(std::move(self), Next{})
            );
        }

        /// Begin the version's exchange
        template <typename Self>
        auto step(Self& self, Start) -> void
        {
            switch (version_)
            {
            case Version::Socks4:
                return start_socks4(self);
            case Version::Socks5:
                return start_socks5(self);
            }
        }

        /// SOCKS5: check the lengths that must fit in a byte, then send hello
        /// offering the one authentication method the credentials call for
        template <typename Self>
        auto start_socks5(Self& self) -> void
        {
            if (auto const* const host = std::get_if<std::string>(&host_))
            {
                if (host->size() >= 256)
                {
                    return failure(self, SocksErrc::DomainTooLong);
                }
            }
            if (auto const* const plain = std::get_if<UsernamePasswordCredential>(&auth_))
            {
                if (plain->username.size() >= 256)
                {
                    return failure(self, SocksErrc::UsernameTooLong);
                }
                if (plain->password.size() >= 256)
                {
                    return failure(self, SocksErrc::PasswordTooLong);
                }
            }

            // +----+----------+----------+
            // |VER | NMETHODS | METHODS  |
            // +----+----------+----------+
            // | 1  |    1     | 1 to 255 |
            // +----+----------+----------+

            buffer_ = {socks5_version, 1 /* number of methods */, to_byte(method_wanted())};
            transact<HelloRecvd>(self);
        }

        /// Check the server's choice of method, then authenticate or send
        /// the connect request
        template <typename Self>
        auto step(Self& self, HelloRecvd) -> void
        {
            // +----+--------+
            // |VER | METHOD |
            // +----+--------+
            // | 1  |   1    |
            // +----+--------+

            if (socks5_version != buffer_[0])
            {
                return failure(self, SocksErrc::WrongVersion);
            }

            auto const wanted = method_wanted();
            auto const selected = static_cast<AuthMethod>(buffer_[1]);

            if (AuthMethod::NoAuth == wanted && wanted == selected)
            {
                send_connect(self);
            }
            else if (AuthMethod::UsernamePassword == wanted && wanted == selected)
            {
                send_usernamepassword(self);
            }
            else
            {
                failure(self, SocksErrc::NoAcceptableMethods);
            }
        }

        /// @brief Transmit the username and password to the server
        /// @tparam Self type of enclosing intermediate completion handler
        /// @param self enclosing intermediate completion handler
        template <typename Self>
        auto send_usernamepassword(Self& self) -> void
        {
            // +----+------+----------+------+----------+
            // |VER | ULEN |  UNAME   | PLEN |  PASSWD  |
            // +----+------+----------+------+----------+
            // | 1  |  1   | 1 to 255 |  1   | 1 to 255 |
            // +----+------+----------+------+----------+

            buffer_ = {
                socks5_auth_version,
            };
            auto const& [username, password] = std::get<UsernamePasswordCredential>(auth_);
            push_size_prefixed(username);
            push_size_prefixed(password);
            transact<AuthRecvd>(self);
        }

        /// Check the authentication status, then send the connect request
        template <typename Self>
        auto step(Self& self, AuthRecvd) -> void
        {
            // +----+--------+
            // |VER | STATUS |
            // +----+--------+
            // | 1  |   1    |
            // +----+--------+

            if (socks5_auth_version != buffer_[0])
            {
                return failure(self, SocksErrc::WrongVersion);
            }

            // STATUS zero is success, non-zero is failure
            if (0 != buffer_[1])
            {
                return failure(self, SocksErrc::AuthenticationFailed);
            }

            send_connect(self);
        }

        /// @brief Send the CONNECT request for the target host and port
        template <typename Self>
        auto send_connect(Self& self) -> void
        {
            // +----+-----+-------+------+----------+----------+
            // |VER | CMD |  RSV  | ATYP | DST.ADDR | DST.PORT |
            // +----+-----+-------+------+----------+----------+
            // | 1  |  1  | X'00' |  1   | Variable |    2     |
            // +----+-----+-------+------+----------+----------+

            buffer_ = {
                socks5_version,
                to_byte(Command::Connect),
                0 /* reserved */,
            };
            push_host();
            push_port();
            transact<ReplyRecvd>(self);
        }

        /// Check the reply's version, code and reserved byte, then read the
        /// bound address it carries. A domain-name address is rejected.
        template <typename Self>
        auto step(Self& self, ReplyRecvd) -> void
        {
            // +----+-----+-------+------+----------+----------+
            // |VER | REP |  RSV  | ATYP | BND.ADDR | BND.PORT |
            // +----+-----+-------+------+----------+----------+
            // | 1  |  1  | X'00' |  1   | Variable |    2     |
            // +----+-----+-------+------+----------+----------+

            if (socks5_version != buffer_[0])
            {
                return failure(self, SocksErrc::WrongVersion);
            }
            // RFC 1928 assigns 1 to 8; anything else is reported as a general
            // failure, rather than as a SOCKS4 code that shares its value
            auto const reply = buffer_[1];
            if (static_cast<uint8_t>(SocksErrc::Succeeded) != reply)
            {
                return failure(self, reply <= static_cast<uint8_t>(SocksErrc::AddressNotSupported)
                    ? static_cast<SocksErrc>(reply)
                    : SocksErrc::GeneralFailure);
            }

            if (0 != buffer_[2]) {
                return failure(self, SocksErrc::GeneralFailure);
            }

            switch (static_cast<AddressType>(buffer_[3]))
            {
            case AddressType::IPv4:
                return step(self, Sent<FinishIpv4>{});
            case AddressType::IPv6:
                return step(self, Sent<FinishIpv6>{});
            default:
                return failure(self, SocksErrc::UnsupportedEndpointAddress);
            }
        }

        /// Protocol complete! Return the bound address the proxy reported
        template <typename Self>
        void step(Self& self, FinishIpv4)
        {
            boost::asio::ip::address_v4::bytes_type bytes;
            std::copy_n(buffer_.begin(), bytes.size(), bytes.begin());
            auto const port = boost::endian::load_big_u16(&buffer_[4]);
            self.complete({}, {boost::asio::ip::address_v4{bytes}, port});
        }

        /// Protocol complete! Return the bound address the proxy reported
        template <typename Self>
        void step(Self& self, FinishIpv6)
        {
            boost::asio::ip::address_v6::bytes_type bytes;
            std::copy_n(buffer_.begin(), bytes.size(), bytes.begin());
            auto const port = boost::endian::load_big_u16(&buffer_[16]);
            self.complete({}, {boost::asio::ip::address_v6{bytes}, port});
        }

        /// @brief SOCKS4: send the CONNECT request, with an empty user ID. A
        /// hostname is sent as SOCKS4a: the invalid address 0.0.0.1, then
        /// the name after the user ID. An IPv4-mapped IPv6 address is sent
        /// as the IPv4 address it holds.
        template <typename Self>
        auto start_socks4(Self& self) -> void
        {
            // +----+----+---------+---------+-----------+------------------+
            // | VN | CD | DSTPORT |  DSTIP  | USERID\0  | (4a) HOSTNAME\0  |
            // +----+----+---------+---------+-----------+------------------+
            // | 1  | 1  |    2    |    4    | variable  |     variable     |
            // +----+----+---------+---------+-----------+------------------+

            auto const* const hostname = std::get_if<std::string>(&host_);
            if (hostname && hostname->find('\0') != std::string::npos)
            {
                return failure(self, SocksErrc::DomainContainsNul);
            }

            buffer_ = {
                socks4_version,
                to_byte(Command::Connect),
            };
            push_port();

            if (hostname)
            {
                buffer_.insert(buffer_.end(), {0, 0, 0, 1});
            }
            else
            {
                auto const& address = std::get<boost::asio::ip::address>(host_);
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
                    return failure(self, SocksErrc::Ipv6NotSupported);
                }
                auto const bytes = v4.to_bytes();
                buffer_.insert(buffer_.end(), bytes.begin(), bytes.end());
            }

            buffer_.push_back(0); // empty user ID

            if (hostname)
            {
                buffer_.insert(buffer_.end(), hostname->begin(), hostname->end());
                buffer_.push_back(0);
            }

            transact<Reply4Recvd>(self);
        }

        /// Check the SOCKS4 reply and return the address it carries
        template <typename Self>
        auto step(Self& self, Reply4Recvd) -> void
        {
            // +----+----+---------+---------+
            // | VN | CD | DSTPORT |  DSTIP  |
            // +----+----+---------+---------+
            // | 1  | 1  |    2    |    4    |
            // +----+----+---------+---------+

            if (socks4_reply_version != buffer_[0] && socks4_version != buffer_[0])
            {
                return failure(self, SocksErrc::WrongVersion);
            }

            switch (auto const reply = buffer_[1])
            {
            case socks4_granted:
                break;
            case static_cast<uint8_t>(SocksErrc::RequestRejected):
            case static_cast<uint8_t>(SocksErrc::IdentdUnreachable):
            case static_cast<uint8_t>(SocksErrc::IdentdMismatch):
                return failure(self, static_cast<SocksErrc>(reply));
            default:
                // Not passed through: a code such as 0 would read as success
                return failure(self, SocksErrc::RequestRejected);
            }

            auto const port = boost::endian::load_big_u16(&buffer_[2]);
            boost::asio::ip::address_v4::bytes_type bytes;
            std::copy_n(buffer_.begin() + 4, bytes.size(), bytes.begin());
            self.complete({}, {boost::asio::ip::address_v4{bytes}, port});
        }

        /// The method the credentials call for: none, or username/password
        auto method_wanted() const -> AuthMethod
        {
            return std::visit(
                overloaded{
                    [](NoCredential) { return AuthMethod::NoAuth; },
                    [](UsernamePasswordCredential) { return AuthMethod::UsernamePassword; },
                },
                auth_
            );
        }
    };

} // namespace detail

using Signature = void(boost::system::error_code, boost::asio::ip::tcp::endpoint);

/// @brief Asynchronous SOCKS5 connection request
/// @tparam AsyncStream Type of socket
/// @tparam CompletionToken Token accepting: error_code, and the tcp::endpoint
/// the proxy reported as bound for the connection
/// @param socket Established connection to SOCKS5 server
/// @param host Connection target host
/// @param port Connection target port
/// @param auth Credentials, or NoCredential; a username or password of 256
/// bytes or more fails with UsernameTooLong or PasswordTooLong
/// @param token Completion token
/// @return Behavior determined by completion token type
template <
    typename AsyncStream,
    boost::asio::completion_token_for<Signature> CompletionToken>
auto async_connect(
    AsyncStream& socket,
    Host host,
    uint16_t const port,
    Auth auth,
    CompletionToken&& token
)
{
    return boost::asio::async_compose<CompletionToken, Signature>(
        detail::SocksImplementation<AsyncStream>{socket, Version::Socks5, std::move(host), port, std::move(auth), {}}, token, socket);
}

/// @brief Asynchronous SOCKS4 connection request, SOCKS4a for a hostname,
/// with an empty user ID
/// @tparam AsyncStream Type of socket
/// @tparam CompletionToken Token accepting: error_code, and the tcp::endpoint
/// the proxy reported (often 0.0.0.0:0)
/// @param socket Established connection to SOCKS4 server
/// @param host Connection target host; an IPv6 address fails with
/// Ipv6NotSupported, and a hostname holding a NUL with DomainContainsNul
/// @param port Connection target port
/// @param token Completion token
/// @return Behavior determined by completion token type
template <
    typename AsyncStream,
    boost::asio::completion_token_for<Signature> CompletionToken>
auto async_connect4(
    AsyncStream& socket,
    Host host,
    uint16_t const port,
    CompletionToken&& token
)
{
    return boost::asio::async_compose<CompletionToken, Signature>(
        detail::SocksImplementation<AsyncStream>{socket, Version::Socks4, std::move(host), port, NoCredential{}, {}}, token, socket);
}

} // namespace socks
