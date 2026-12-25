#include "net/tls.hpp"

#include "net/errors.hpp"

#include <boost/asio/ip/address.hpp>
#include <boost/asio/redirect_error.hpp>
#include <boost/asio/ssl.hpp>
#include <boost/asio/use_awaitable.hpp>

#include <openssl/err.h>
#include <openssl/ssl.h>

#include <array>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

/**
 * @brief Throws a connection_error for the failed OpenSSL call.
 *
 * Reports the most recently queued OpenSSL error, the one the failed call
 * added, then clears the queue so nothing stale is reported later. A call
 * that failed without queueing anything is reported as a generic failure
 * rather than as error 0.
 *
 * @param prefix Name of the failed call
 * @throws connection_error Always, or std::runtime_error when nothing was
 * queued
 */
[[noreturn]] auto openssl_error(char const* const prefix) -> void
{
    auto const code = ::ERR_peek_last_error();
    ::ERR_clear_error();

    if (code == 0)
    {
        throw std::runtime_error{std::string{prefix} + ": failed"};
    }

    boost::system::error_code const ec{
        static_cast<int>(code),
        boost::asio::error::get_ssl_category()
    };
    throw connection_error{ec, std::string{prefix} + ": " + describe_error(ec)};
}

/// The certificate DER encoded, or empty for none
auto der_encode(X509 const* const cert) -> std::string
{
    if (not cert)
    {
        return {};
    }
    auto const len = i2d_X509(cert, nullptr);
    if (len <= 0)
    {
        openssl_error("i2d_X509");
    }
    std::string der(static_cast<std::size_t>(len), '\0');
    auto out = reinterpret_cast<unsigned char*>(der.data());
    if (len != i2d_X509(cert, &out))
    {
        openssl_error("i2d_X509");
    }
    return der;
}

/// The cipher suite's IANA name, or OpenSSL's when it has none
auto cipher_name(SSL_CIPHER const* const cipher) -> std::string
{
    if (not cipher)
    {
        return {};
    }
    if (auto const name = SSL_CIPHER_standard_name(cipher))
    {
        return name;
    }
    return SSL_CIPHER_get_name(cipher);
}

/// The group the handshake's key exchange used. TLS 1.2's finite-field DHE
/// names none, as the server sends its own parameters, so then the group
/// OpenSSL recognizes them as (ffdhe2048), or else the server's key share's
/// type and size (DH 2048). Empty when the key exchange had no key share
/// (TLS 1.2's RSA key transport).
auto group_name(SSL* const ssl) -> std::string
{
    if (auto const id = SSL_get_negotiated_group(ssl); id != NID_undef)
    {
        auto const name = SSL_group_to_name(ssl, id);
        return name ? name : std::string{};
    }
    EVP_PKEY* raw = nullptr;
    if (not SSL_get_peer_tmp_key(ssl, &raw) || not raw)
    {
        return {};
    }
    std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> const key{raw, EVP_PKEY_free};
    std::array<char, 64> group{};
    if (EVP_PKEY_get_group_name(key.get(), group.data(), group.size(), nullptr))
    {
        return group.data();
    }
    auto const type = EVP_PKEY_get0_type_name(key.get());
    if (not type)
    {
        return {};
    }
    return std::string{type} + " " + std::to_string(EVP_PKEY_get_bits(key.get()));
}

/// The signature scheme the peer signed the handshake with, by its IANA
/// name, or empty when it signed nothing; OpenSSL names it only from 3.5,
/// so empty before
auto peer_signature_name([[maybe_unused]] SSL* const ssl) -> std::string
{
#ifdef SSL_get0_peer_signature_name
    char const* name = nullptr;
    if (SSL_get0_peer_signature_name(ssl, &name) && name)
    {
        return name;
    }
#endif
    return {};
}

/// The signature scheme this side signed the handshake with, as
/// peer_signature_name
auto own_signature_name([[maybe_unused]] SSL* const ssl) -> std::string
{
#ifdef SSL_get0_signature_name
    char const* name = nullptr;
    if (SSL_get0_signature_name(ssl, &name) && name)
    {
        return name;
    }
#endif
    return {};
}

/**
 * @brief Builds the wire format of the ALPN extension: each name prefixed
 * with its length byte
 *
 * @param protocols names, each 1 to 255 bytes
 * @return encoded protocol names
 */
auto alpn_encode(std::vector<std::string> const& protocols) -> std::vector<unsigned char>
{
    std::vector<unsigned char> result;
    for (auto const& protocol : protocols)
    {
        result.push_back(static_cast<unsigned char>(protocol.size()));
        result.insert(result.end(), protocol.begin(), protocol.end());
    }
    return result;
}

} // namespace

auto tls::connect(Stream& stream, TlsLayer const& tls_layer) -> boost::asio::awaitable<LayerInfo>
{
    boost::asio::ssl::context ssl_context{boost::asio::ssl::context::method::tls_client};
    ssl_context.set_default_verify_paths();

    // Refuse anything older than TLS 1.2 regardless of the OpenSSL build's defaults
    if (1 != SSL_CTX_set_min_proto_version(ssl_context.native_handle(), TLS1_2_VERSION))
    {
        openssl_error("SSL_CTX_set_min_proto_version");
    }

    // From here on the stream reads and writes through TLS
    auto& tls = stream.upgrade(ssl_context);

    // Set the client certificate, if specified
    if (auto const client_cert = tls_layer.client_cert.get())
    {
        if (1 != SSL_use_certificate(tls.native_handle(), client_cert))
        {
            openssl_error("SSL_use_certificate");
        }
    }

    // Set the client private key, if specified
    if (auto const client_key = tls_layer.client_key.get())
    {
        if (1 != SSL_use_PrivateKey(tls.native_handle(), client_key))
        {
            openssl_error("SSL_use_PrivateKey");
        }
    }

    // Configure ALPN, only when asked: an unexpected protocol name can make a
    // server or proxy refuse the handshake
    if (not tls_layer.alpn.empty())
    {
        auto const protos = alpn_encode(tls_layer.alpn);
        // non-standard return behavior
        if (0 != SSL_set_alpn_protos(tls.native_handle(), protos.data(), protos.size()))
        {
            // not documented to set an error code
            throw std::runtime_error{"could not set the ALPN protocols"};
        }
    }

    // Configure server certificate verification
    // OpenSSL checks the name itself, so a mismatch is recorded as the
    // verify result and can be reported
    if (not tls_layer.verify.empty())
    {
        tls.set_verify_mode(boost::asio::ssl::verify_peer);
        auto const name = tls_names::verification(tls_layer.verify);
        auto const param = SSL_get0_param(tls.native_handle());
        boost::system::error_code not_ip;
        static_cast<void>(boost::asio::ip::make_address(name, not_ip));
        if (not_ip)
        {
            if (1 != X509_VERIFY_PARAM_set1_host(param, name.data(), name.size()))
            {
                openssl_error("X509_VERIFY_PARAM_set1_host");
            }
        }
        else if (1 != X509_VERIFY_PARAM_set1_ip_asc(param, name.c_str()))
        {
            openssl_error("X509_VERIFY_PARAM_set1_ip_asc");
        }
    }

    // Set the SNI hostname, if specified
    if (auto const sni = tls_names::server_name(tls_layer.sni))
    {
        if (1 != SSL_set_tlsext_host_name(tls.native_handle(), sni->c_str()))
        {
            // not documented to set an error code
            throw std::runtime_error{"could not set the server name"};
        }
    }

    // Configuration complete, initiate the handshake
    boost::system::error_code handshake_error;
    co_await tls.async_handshake(tls.client, boost::asio::redirect_error(boost::asio::use_awaitable, handshake_error));
    if (handshake_error)
    {
        // OpenSSL computes a verify result even with verification off, so
        // it explains the failure only when verification was on
        auto const result = SSL_get_verify_result(tls.native_handle());
        if (not tls_layer.verify.empty() && result != X509_V_OK)
        {
            throw connection_error{handshake_error, X509_verify_cert_error_string(result)};
        }
        throw boost::system::system_error{handshake_error};
    }

    auto const ssl = tls.native_handle();
    // Only anonymous ciphers, which aren't enabled, go without a server
    // certificate
    auto const server_cert = SSL_get0_peer_certificate(ssl);
    if (not server_cert)
    {
        throw std::runtime_error{"server sent no certificate"};
    }
    co_return LayerInfo{
        .type = "tls",
        .server_cert = der_encode(server_cert),
        .client_cert = der_encode(SSL_get_certificate(ssl)),
        .tls_version = SSL_get_version(ssl),
        .cipher = cipher_name(SSL_get_current_cipher(ssl)),
        .group = group_name(ssl),
        .server_signature = peer_signature_name(ssl),
        .client_signature = own_signature_name(ssl),
    };
}

auto tls_names::verification(std::string const& host) -> std::string
{
    boost::system::error_code ec;
    auto const address = boost::asio::ip::make_address(host, ec);
    if (ec or not address.is_v6())
    {
        return host;
    }
    return boost::asio::ip::address_v6{address.to_v6().to_bytes()}.to_string();
}

auto tls_names::server_name(std::string const& host) -> std::optional<std::string>
{
    boost::system::error_code ec;
    static_cast<void>(boost::asio::ip::make_address(host, ec));
    if (host.empty() or not ec)
    {
        return std::nullopt;
    }
    return host;
}

auto tls_names::resolve(
    std::optional<std::string_view> const verify,
    std::optional<std::string_view> const sni,
    std::string_view const host
) -> Names
{
    // Whether a non-empty name was given
    auto const named = [](std::optional<std::string_view> const name) {
        return name && not name->empty();
    };
    return Names{
        .verify = std::string{verify ? *verify : named(sni) ? *sni : host},
        .sni = std::string{sni ? *sni : named(verify) ? *verify : host},
    };
}
