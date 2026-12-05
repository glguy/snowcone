#pragma once

#include "net/proxyauth.hpp"
#include "net/stream.hpp"

#include <boost/asio.hpp>

#include <cstdint>
#include <string>
#include <string_view>

namespace httpconnect {

/// The Proxy-Authorization value for HTTP Basic authentication:
/// "Basic " followed by base64 of "username:password"
auto encode_basic_auth(proxy::UsernamePasswordCredential const& auth) -> std::string;

/// The category of errors whose value is the HTTP status of a refused
/// CONNECT: named "httpconnect", with the message "HTTP " and the status
auto http_category() noexcept -> boost::system::error_category const&;

namespace detail {
    /// The error_code for an HTTP status, in http_category()
    auto make_http_error(int status) -> boost::system::error_code;

    /// host:port in authority-form; IPv6 literals are bracketed, and a zone
    /// separator is percent-encoded as RFC 6874 requires
    auto authority(std::string_view host, std::uint16_t port) -> std::string;
}

/**
 * @brief Open a tunnel to host:port through the HTTP proxy at the end of
 * stream with CONNECT, sending Basic credentials when auth has them.
 *
 * The response is read one byte at a time through its blank line, so no
 * byte after the header is taken from the tunnel; a header block over 8 KiB
 * is an error.
 *
 * @param host Target host; an IPv6 literal is bracketed in the request
 * @throws boost::system::system_error with an http_category() error for a
 * status other than 2xx, a parse error, or the stream's error
 */
auto connect(Stream& stream, std::string host, std::uint16_t port, proxy::Auth auth) -> boost::asio::awaitable<void>;

}
