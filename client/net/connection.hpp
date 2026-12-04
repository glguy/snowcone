#pragma once

#include "stream.hpp"
#include "websocket.hpp"

#include "socks.hpp"

#include <boost/asio.hpp>

#include <openssl/evp.h>
#include <openssl/x509.h>

#include <cassert>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

struct lua_State;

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
};

/// The base connection: a Unix domain socket at path
struct LocalLayer {
    std::string path;
};

using AnyLayer = std::variant<TlsLayer, Socks4Layer, Socks5Layer, HttpLayer, WebSocketLayer>;

struct Settings
{
    std::variant<IpLayer, LocalLayer> base;
    std::vector<AnyLayer> layers;
};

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

/// What establishing a layer found out
struct LayerInfo
{
    /// 0 for the base, then the layers from 1
    std::size_t layer = 0;
    /// tcp, local, tls, socks4, socks5, http or websocket
    std::string_view type{};
    /// tcp: the address connected to; socks4, socks5: the address the proxy
    /// reported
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

/// One IRC connection: the stream through its layers, and the outgoing
/// bytes queued until it is connected
class connection final : public std::enable_shared_from_this<connection>
{
public:
    static std::size_t constexpr irc_buffer_size = 131'072;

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
     * sending until the next write.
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
