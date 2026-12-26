#pragma once
/**
 * @file settings.hpp
 * @brief What a connection is asked to establish, layer by layer, and what
 * each layer found out
 */

#include "net/socks.hpp"
#include "net/websocket.hpp"

#include <boost/asio/ip/address.hpp>

#include <openssl/evp.h>
#include <openssl/x509.h>

#include <cassert>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

/// A counted reference to an OpenSSL object that someone else also owns,
/// such as the Lua userdata it came from. Construction takes a reference,
/// so it is explicit: a pointer the caller already owns would leak one.
template <typename T, auto UpRef(T *) -> int, auto Free(T *) -> void>
class Ref {
    struct Deleter { auto operator()(T * const ptr) -> void { Free(ptr); }};
    std::unique_ptr<T, Deleter> obj;
public:
    /// Holds nothing
    Ref() = default;
    /// Take a new reference to t, which may be null
    explicit Ref(T* t) : obj{t}
    {
        if (t)
        {
            // Fails only without atomic counters or for an object already
            // freed, so this checks a use-after-free rather than handling it
            [[maybe_unused]] auto const ok = UpRef(t);
            assert(ok == 1);
        }
    }
    /// The object, still owned by this Ref; null if empty
    auto get() const noexcept -> T* { return obj.get(); }
};

struct TlsLayer {
    Ref<X509, X509_up_ref, X509_free> client_cert;
    Ref<EVP_PKEY, EVP_PKEY_up_ref, EVP_PKEY_free> client_key;
    /// Name the server certificate must match; empty disables verification
    std::string verify;
    /// Server name sent in the handshake; empty or an IP literal sends none
    std::string sni;
    /// ALPN protocol names offered in order, each 1 to 255 bytes; empty sends
    /// no ALPN extension
    std::vector<std::string> alpn;
};

/// Where a proxy layer's target hostname is resolved. IP literals are sent
/// as addresses either way, and a scoped IPv6 literal (fe80::1%eth0) as a
/// name, since its scope means something only on the proxy host.
enum class Resolve {
    /// Send the name for the proxy to resolve
    Proxy,
    /// Resolve the name here and send one address, preferring the family of
    /// the address the proxy itself was reached at, when that is known
    Client,
};

/// A SOCKS4 proxy tunnel to host:port, set up over the stream so far. A name
/// sent to the proxy uses SOCKS4a.
struct Socks4Layer {
    std::string host;
    std::uint16_t port;
    Resolve resolve = Resolve::Proxy;
};

/// A SOCKS5 proxy tunnel to host:port, set up over the stream so far
struct Socks5Layer {
    std::string host;
    std::uint16_t port;
    proxy::Auth auth;
    Resolve resolve = Resolve::Proxy;
};

/// An HTTP CONNECT proxy tunnel to host:port, set up over the stream so far
struct HttpLayer {
    std::string host;
    std::uint16_t port;
    proxy::Auth auth;
    Resolve resolve = Resolve::Proxy;
};

struct WebSocketLayer {
    /// Host header value, an authority such as irc.example.net:443
    std::string host;
    /// Request target, starting with '/'
    std::string path;
    /// Origin header value; empty sends none
    std::string origin;
    /// IRCv3 subprotocols offered in order, each binary.ircv3.net or
    /// text.ircv3.net; empty offers none and expects none, using text
    std::vector<std::string> subprotocols{websocket::binary_subprotocol, websocket::text_subprotocol};
};

/// The base connection: TCP to host:port, resolved with happy eyeballs
struct IpLayer {
    std::string host;
    std::uint16_t port;
    /// The address to connect from; only the host's addresses of its family
    /// are tried. Without one, the system picks.
    std::optional<boost::asio::ip::address> local_address{};
};

/// The base connection: SCTP to host:port, resolved with happy eyeballs.
/// Only where SCTP is built (net/sctp.hpp); elsewhere connecting fails.
struct SctpLayer {
    std::string host;
    std::uint16_t port;
    /// The address to connect from; only the host's addresses of its family
    /// are tried. Without one, the system picks.
    std::optional<boost::asio::ip::address> local_address{};
};

/// The base connection: a Unix domain socket at path
struct LocalLayer {
    std::string path;
};

using AnyLayer = std::variant<TlsLayer, Socks4Layer, Socks5Layer, HttpLayer, WebSocketLayer>;

struct Settings
{
    std::variant<IpLayer, SctpLayer, LocalLayer> base;
    std::vector<AnyLayer> layers;
};

/// What establishing a layer found out
struct LayerInfo
{
    /// 0 for the base, then the layers from 1
    std::size_t layer = 0;
    /// tcp, sctp, local, tls, socks4, socks5, http or websocket
    std::string_view type{};
    /// tcp, sctp: the address connected to; socks4, socks5: the address the
    /// proxy reported
    std::string endpoint{};
    /// socks4, socks5, http: the address and port sent to the proxy, when
    /// the host's name was resolved here (Resolve::Client); else empty
    std::string target{};
    /// tls: the certificate the server presented, DER encoded
    std::string server_cert{};
    /// tls: the client certificate the layer offers, DER encoded; empty
    /// when it has none
    std::string client_cert{};
    /// tls: the protocol version negotiated, as OpenSSL names it (TLSv1.3)
    std::string tls_version{};
    /// tls: the cipher suite negotiated, by its IANA name
    /// (TLS_AES_256_GCM_SHA384)
    std::string cipher{};
    /// tls: the group the session key was agreed with (X25519MLKEM768,
    /// secp256r1); TLS 1.2's finite-field DHE names none, so the group its
    /// prime is known as (ffdhe2048), or else the type and size of the
    /// server's key share (DH 2048); empty for TLS 1.2's RSA key transport
    std::string group{};
    /// tls: the scheme the server signed the handshake with, by its IANA
    /// name (ecdsa_secp256r1_sha256); empty for TLS 1.2's RSA key
    /// transport, and before OpenSSL 3.5. In TLS 1.2 an ecdsa name fixes
    /// only the hash: the curve is the certificate key's.
    std::string server_signature{};
    /// tls: the scheme this side signed the handshake with, proving the
    /// client certificate; empty when the server didn't ask for one, and
    /// before OpenSSL 3.5
    std::string client_signature{};
    /// websocket: the subprotocol chosen, empty for none
    std::string subprotocol{};
};
