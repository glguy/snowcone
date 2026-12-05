#pragma once
/**
 * @file tls.hpp
 * @brief The TLS layer: its handshake, and the names it presents
 */

#include "net/settings.hpp"
#include "net/stream.hpp"

#include <boost/asio/awaitable.hpp>

#include <optional>
#include <string>
#include <string_view>

namespace tls {

/// Wrap the stream in TLS 1.2 or later and handshake: with the client
/// certificate and ALPN when given, verifying the server against `verify`
/// unless it is empty, and sending `sni` when it is a hostname. A failed
/// verification is reported by its reason. Returns the server's
/// certificate and the layer's client certificate, if it has one, whether
/// or not the server asked for it, and what the handshake agreed.
/// @throws connection_error for a failed handshake or OpenSSL call, else
/// std::runtime_error
auto connect(Stream& stream, TlsLayer const& layer) -> boost::asio::awaitable<LayerInfo>;

} // namespace tls

/// How a TLS layer's hostname is presented in the handshake
namespace tls_names {
    /// The name the server certificate is checked against. An IPv6 zone
    /// (fe80::1%en0) is dropped: certificates hold only the address, and
    /// OpenSSL rejects a literal that includes one.
    auto verification(std::string const& host) -> std::string;

    /// The server_name to send, if any. RFC 6066 forbids IP literals there,
    /// so those, and an empty name, send none.
    auto server_name(std::string const& host) -> std::optional<std::string>;

    struct Names
    {
        std::string verify;
        std::string sni;
    };

    /// Fill in the names a TLS layer leaves unset. A name given for either
    /// is the default for the other, then the host the layer runs over. An
    /// empty name turns off only its own use and is never a default.
    auto resolve(
        std::optional<std::string_view> verify,
        std::optional<std::string_view> sni,
        std::string_view host
    ) -> Names;
}
