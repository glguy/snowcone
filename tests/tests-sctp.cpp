// net::sctp (client/net/sctp.hpp): the protocol class with Asio's sockets,
// and the options an IRC connection sets. Tests that need the kernel's SCTP
// skip where it has none, and fail instead with SNOWCONE_REQUIRE_SCTP set,
// as in CI, where a skip would go unnoticed.

#include "net/cloexec.hpp"
#include "net/connection.hpp"
#include "net/happy_eyeballs.hpp"
#include "net/stream.hpp"
#include "net/sctp.hpp"

#include <gtest/gtest.h>

#include <boost/asio.hpp>
#include <boost/asio/ssl.hpp>

#include <openssl/evp.h>
#include <openssl/x509.h>

#include <array>
#include <cstdlib>
#include <chrono>
#include <memory>
#include <string>
#include <vector>
#include <string_view>

namespace {

namespace asio = boost::asio;
using net::sctp;

/// Whether open failed because this kernel has no SCTP
auto no_kernel_sctp(boost::system::error_code const& ec) -> bool
{
    return ec == asio::error::operation_not_supported
        || ec == boost::system::errc::protocol_not_supported
        || ec == boost::system::error_code{ESOCKTNOSUPPORT, boost::system::system_category()};
}

/// Whether a kernel without SCTP fails the tests, not skips them
auto sctp_required() -> bool
{
    return std::getenv("SNOWCONE_REQUIRE_SCTP") != nullptr;
}

/// Skip the test, or fail it where SCTP is required
#define SKIP_WITHOUT_SCTP(why)                                                 \
    do {                                                                       \
        if (sctp_required()) FAIL() << "SNOWCONE_REQUIRE_SCTP: " << why;       \
        GTEST_SKIP() << why;                                                   \
    } while (false)

/// Open socket as close-on-exec SCTP over IPv4, or skip the test where the
/// kernel has none
#define OPEN_OR_SKIP(socket)                                                   \
    do {                                                                       \
        boost::system::error_code open_error_;                                 \
        open_cloexec((socket), sctp::v4(), open_error_);                       \
        if (no_kernel_sctp(open_error_))                                       \
            SKIP_WITHOUT_SCTP("no SCTP in this kernel: " << open_error_.message()); \
        ASSERT_FALSE(open_error_) << open_error_.message();                    \
    } while (false)

TEST(Sctp, IrcOptionsReadBackAsSet)
{
    asio::io_context io;
    sctp::socket socket{io};
    OPEN_OR_SKIP(socket);

    boost::system::error_code ec;
    net::set_irc_options(socket, ec);
    ASSERT_FALSE(ec) << ec.message();

    sctp::nodelay nodelay;
    socket.get_option(nodelay);
    EXPECT_NE(nodelay.value(), 0);

    sctp::initmsg init;
    socket.get_option(init);
    EXPECT_EQ(init.value().sinit_num_ostreams, 1);
    EXPECT_EQ(init.value().sinit_max_instreams, 1);

    sctp::rtoinfo rto;
    socket.get_option(rto);
    EXPECT_EQ(rto.value().srto_initial, 3000u);
    EXPECT_EQ(rto.value().srto_min, 1000u);
    EXPECT_EQ(rto.value().srto_max, 10000u);

    // getsockopt reads which association and path from the struct
    sctp_paddrparams query{};
    query.spp_assoc_id = SCTP_FUTURE_ASSOC;
    sctp::peer_addr_params paths{query};
    socket.get_option(paths);
    EXPECT_EQ(paths.value().spp_hbinterval, 5000u);
    EXPECT_EQ(paths.value().spp_pathmaxrxt, 50);
    EXPECT_TRUE(paths.value().spp_flags & SPP_HB_ENABLE);

    sctp_assocparams assoc_query{};
    assoc_query.sasoc_assoc_id = SCTP_FUTURE_ASSOC;
    sctp::assocparams assoc{assoc_query};
    socket.get_option(assoc);
    EXPECT_EQ(assoc.value().sasoc_asocmaxrxt, 50);

    for (int type = SCTP_SN_TYPE_BASE; type <= SCTP_SN_TYPE_MAX; type++)
    {
        sctp_event event_query{};
        event_query.se_assoc_id = SCTP_FUTURE_ASSOC;
        event_query.se_type = static_cast<decltype(event_query.se_type)>(type);
        sctp::event event{event_query};
        socket.get_option(event, ec);
        if (ec == boost::system::errc::invalid_argument) continue; // newer than the kernel
        ASSERT_FALSE(ec) << "type " << type << ": " << ec.message();
        EXPECT_EQ(event.value().se_on, 0) << "type " << type;
    }
}

// Bytes go both ways over loopback, and nothing but them arrives: no
// notification reads as data
TEST(Sctp, LoopbackCarriesBytesBothWays)
{
    asio::io_context io;

    sctp::socket client{io};
    OPEN_OR_SKIP(client);
    boost::system::error_code ec;
    net::set_irc_options(client, ec);
    ASSERT_FALSE(ec) << ec.message();

    sctp::acceptor acceptor{io, sctp::endpoint{asio::ip::make_address("127.0.0.1"), 0}};
    sctp::socket server{io};

    std::string received_by_server;
    std::string received_by_client;

    acceptor.async_accept(server, [&](boost::system::error_code const& accept_error) {
        ASSERT_FALSE(accept_error) << accept_error.message();
        asio::async_read_until(server, asio::dynamic_buffer(received_by_server), "\r\n",
            [&](boost::system::error_code const& read_error, std::size_t) {
                ASSERT_FALSE(read_error) << read_error.message();
                asio::async_write(server, asio::buffer(std::string_view{":srv PONG :x\r\n"}), asio::detached);
            });
    });

    client.async_connect(acceptor.local_endpoint(), [&](boost::system::error_code const& connect_error) {
        ASSERT_FALSE(connect_error) << connect_error.message();
        asio::async_write(client, asio::buffer(std::string_view{"PING :x\r\n"}), asio::detached);
        asio::async_read_until(client, asio::dynamic_buffer(received_by_client), "\r\n",
            [&](boost::system::error_code const& read_error, std::size_t) {
                ASSERT_FALSE(read_error) << read_error.message();
            });
    });

    io.run_for(std::chrono::seconds{5});
    EXPECT_EQ(received_by_server, "PING :x\r\n");
    EXPECT_EQ(received_by_client, ":srv PONG :x\r\n");
}

// Happy eyeballs connects over SCTP as over TCP, and its setup gives every
// attempt the IRC options
TEST(Sctp, HappyEyeballsConnectsWithIrcOptions)
{
    asio::io_context io;
    {
        sctp::socket probe{io};
        OPEN_OR_SKIP(probe);
    }

    sctp::acceptor acceptor{io, sctp::endpoint{asio::ip::make_address("127.0.0.1"), 0}};
    sctp::socket server{io};
    acceptor.async_accept(server, asio::detached);

    sctp::socket socket{io};
    auto result = asio::co_spawn(
        io,
        happy_eyeballs::async_connect(socket, "localhost", std::to_string(acceptor.local_endpoint().port()),
            net::set_irc_options),
        asio::use_future
    );
    io.run_for(std::chrono::seconds{5});

    auto const endpoint = result.get();
    EXPECT_EQ(endpoint, acceptor.local_endpoint());
    EXPECT_EQ(endpoint.protocol(), sctp::v4());
    ASSERT_TRUE(socket.is_open());

    sctp::initmsg init;
    socket.get_option(init);
    EXPECT_EQ(init.value().sinit_num_ostreams, 1);
}

/// Whether this kernel opens SCTP sockets
auto kernel_has_sctp() -> bool
{
    asio::io_context io;
    sctp::socket socket{io};
    boost::system::error_code ec;
    socket.open(sctp::v4(), ec);
    return not no_kernel_sctp(ec);
}

// A connection over SCTP reports its progress, and a write far larger than
// the send buffer arrives whole: the stream hands SCTP one bounded message
// at a time
TEST(Sctp, ConnectionCarriesLargeWritesWhole)
{
    if (not kernel_has_sctp()) SKIP_WITHOUT_SCTP("no SCTP in this kernel");

    asio::io_context io;
    sctp::acceptor acceptor{io, sctp::endpoint{asio::ip::make_address("127.0.0.1"), 0}};
    auto const port = acceptor.local_endpoint().port();
    auto const big = std::string(1'000'000, 'x') + "\r\n";

    std::string received;
    auto server = asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        auto socket = co_await acceptor.async_accept(asio::use_awaitable);
        std::vector<char> chunk(65536);
        while (received.size() < big.size())
        {
            auto const n = co_await socket.async_read_some(asio::buffer(chunk), asio::use_awaitable);
            received.append(chunk.data(), n);
        }
        co_await asio::async_write(socket, asio::buffer(std::string_view{"PING :x\r\n"}), asio::use_awaitable);
    }, asio::use_future);

    std::vector<std::string> progress;
    LayerInfo base_info;
    std::string line;
    auto conn = connection::create(io);
    auto client = asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        auto settings = Settings{.base = SctpLayer{"127.0.0.1", port}, .layers = {}};
        co_await conn->connect(std::move(settings),
            [&](std::string const& text, LayerInfo const* const established) {
                progress.push_back(text);
                if (established) base_info = *established;
            });
        conn->write(big);
        co_await asio::async_read_until(conn->get_stream(), asio::dynamic_buffer(line), "\r\n", asio::use_awaitable);
        conn->close();
    }, asio::use_future);

    io.run_for(std::chrono::seconds{10});
    ASSERT_TRUE(io.stopped()) << "timed out";
    client.get();
    server.get();

    auto const where = "127.0.0.1:" + std::to_string(port);
    EXPECT_EQ(progress, (std::vector<std::string>{"connecting to " + where + " over SCTP", "SCTP connected to " + where}));
    EXPECT_EQ(base_info.type, "sctp");
    EXPECT_EQ(base_info.endpoint, where);
    EXPECT_EQ(received.size(), big.size());
    EXPECT_EQ(received, big);
    EXPECT_EQ(line, "PING :x\r\n");
}

// The association comes from the socket's local address
TEST(Sctp, ConnectsFromLocalAddress)
{
    if (not kernel_has_sctp()) SKIP_WITHOUT_SCTP("no SCTP in this kernel");

    asio::io_context io;
    sctp::acceptor acceptor{io, sctp::endpoint{asio::ip::make_address("127.0.0.1"), 0}};
    sctp::socket server{io};
    acceptor.async_accept(server, asio::detached);
    auto const local = asio::ip::make_address("127.0.0.2");
    auto conn = connection::create(io);
    auto result = asio::co_spawn(io,
        conn->connect(Settings{.base = SctpLayer{"127.0.0.1", acceptor.local_endpoint().port(), local}, .layers = {}}),
        asio::use_future);
    io.run_for(std::chrono::seconds{10});
    ASSERT_TRUE(io.stopped()) << "timed out";
    result.get();
    EXPECT_EQ(server.remote_endpoint().address(), local);
}

// One write_some through the stream takes at most max_write bytes: handed
// to the socket whole, a buffer larger than its send buffer is refused
// (EMSGSIZE), and one of Asio's 64 KiB chunks stalls on acknowledgements
TEST(Sctp, StreamWritesAtMostMaxWrite)
{
    if (not kernel_has_sctp()) SKIP_WITHOUT_SCTP("no SCTP in this kernel");

    asio::io_context io;
    sctp::acceptor acceptor{io, sctp::endpoint{asio::ip::make_address("127.0.0.1"), 0}};
    sctp::socket server{io};
    acceptor.async_accept(server, asio::detached);

    Stream stream{io};
    auto& socket = stream.reset_sctp();
    socket.connect(acceptor.local_endpoint());

    std::vector<char> const big(1 << 20, 'x');
    boost::system::error_code write_error;
    std::size_t written = 0;
    stream.async_write_some(asio::buffer(big), [&](boost::system::error_code const ec, std::size_t const n) {
        write_error = ec;
        written = n;
    });
    io.run_for(std::chrono::seconds{5});
    EXPECT_FALSE(write_error) << write_error.message();
    EXPECT_EQ(written, sctp::max_write);
}

/// A TLS server context with a fresh self-signed Ed25519 certificate
auto self_signed_server() -> asio::ssl::context
{
    asio::ssl::context ctx{asio::ssl::context::tls_server};
    std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> key{EVP_PKEY_Q_keygen(nullptr, nullptr, "ED25519"), EVP_PKEY_free};
    std::unique_ptr<X509, decltype(&X509_free)> cert{X509_new(), X509_free};
    X509_set_version(cert.get(), X509_VERSION_3);
    ASN1_INTEGER_set(X509_get_serialNumber(cert.get()), 1);
    X509_gmtime_adj(X509_getm_notBefore(cert.get()), 0);
    X509_gmtime_adj(X509_getm_notAfter(cert.get()), 3600);
    X509_NAME_add_entry_by_txt(X509_get_subject_name(cert.get()), "CN", MBSTRING_ASC,
        reinterpret_cast<unsigned char const*>("irc.example"), -1, -1, 0);
    X509_set_issuer_name(cert.get(), X509_get_subject_name(cert.get()));
    X509_set_pubkey(cert.get(), key.get());
    X509_sign(cert.get(), key.get(), nullptr);
    SSL_CTX_use_certificate(ctx.native_handle(), cert.get());
    SSL_CTX_use_PrivateKey(ctx.native_handle(), key.get());
    return ctx;
}

// TLS runs over an SCTP base as over TCP: a byte stream either way
TEST(Sctp, TlsOverSctp)
{
    if (not kernel_has_sctp()) SKIP_WITHOUT_SCTP("no SCTP in this kernel");

    asio::io_context io;
    sctp::acceptor acceptor{io, sctp::endpoint{asio::ip::make_address("127.0.0.1"), 0}};
    auto server_ctx = self_signed_server();
    std::string received;
    auto server = asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        asio::ssl::stream<sctp::socket> tls{co_await acceptor.async_accept(asio::use_awaitable), server_ctx};
        co_await tls.async_handshake(asio::ssl::stream_base::server, asio::use_awaitable);
        co_await asio::async_read_until(tls, asio::dynamic_buffer(received), "\r\n", asio::use_awaitable);
        co_await asio::async_write(tls, asio::buffer(std::string_view{"PONG :x\r\n"}), asio::use_awaitable);
    }, asio::use_future);

    std::vector<std::string> types;
    std::string line;
    auto conn = connection::create(io);
    auto client = asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        Settings settings{.base = SctpLayer{"127.0.0.1", acceptor.local_endpoint().port()}, .layers = {}};
        settings.layers.emplace_back(TlsLayer{.verify = ""});
        co_await conn->connect(std::move(settings),
            [&](std::string const&, LayerInfo const* const established) {
                if (established) types.emplace_back(established->type);
            });
        conn->write("PING :x\r\n");
        co_await asio::async_read_until(conn->get_stream(), asio::dynamic_buffer(line), "\r\n", asio::use_awaitable);
        conn->close();
    }, asio::use_future);

    io.run_for(std::chrono::seconds{10});
    ASSERT_TRUE(io.stopped()) << "timed out";
    client.get();
    server.get();
    EXPECT_EQ(types, (std::vector<std::string>{"sctp", "tls"}));
    EXPECT_EQ(received, "PING :x\r\n");
    EXPECT_EQ(line, "PONG :x\r\n");
}

// A peer that aborts the association (SO_LINGER of 0, then close) reads as
// a reset, as a TCP RST does
TEST(Sctp, AbortReadsAsReset)
{
    if (not kernel_has_sctp()) SKIP_WITHOUT_SCTP("no SCTP in this kernel");

    asio::io_context io;
    sctp::acceptor acceptor{io, sctp::endpoint{asio::ip::make_address("127.0.0.1"), 0}};
    // aborts once the client is connected and has sent a line
    auto server = asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        auto socket = co_await acceptor.async_accept(asio::use_awaitable);
        std::string line;
        co_await asio::async_read_until(socket, asio::dynamic_buffer(line), "\r\n", asio::use_awaitable);
        socket.set_option(asio::socket_base::linger{true, 0});
        socket.close();
    }, asio::use_future);

    boost::system::error_code read_error;
    auto conn = connection::create(io);
    auto client = asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        auto settings = Settings{.base = SctpLayer{"127.0.0.1", acceptor.local_endpoint().port()}, .layers = {}};
        co_await conn->connect(std::move(settings));
        conn->write("PING :x\r\n");
        std::array<char, 64> buffer;
        auto [ec, n] = co_await conn->get_stream().async_read_some(asio::buffer(buffer), asio::as_tuple(asio::use_awaitable));
        read_error = ec;
        conn->close();
    }, asio::use_future);

    io.run_for(std::chrono::seconds{10});
    ASSERT_TRUE(io.stopped()) << "timed out";
    client.get();
    server.get();
    EXPECT_EQ(read_error, asio::error::connection_reset) << read_error.message();
}

// Where the kernel has no SCTP, the connection says so, naming the layer
TEST(Sctp, KernelWithoutSctpIsNamed)
{
    if (kernel_has_sctp()) GTEST_SKIP() << "this kernel has SCTP";

    asio::io_context io;
    auto conn = connection::create(io);
    std::string message;
    auto result = asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        try
        {
            // Named: GCC 12 mishandles a braced temporary inside co_await
            auto settings = Settings{.base = SctpLayer{"127.0.0.1", 6667}, .layers = {}};
            co_await conn->connect(std::move(settings));
        }
        catch (std::exception const& e)
        {
            message = e.what();
        }
        conn->close();
    }, asio::use_future);
    io.run();
    result.get();
    EXPECT_EQ(message,
        "connecting to 127.0.0.1:6667 over SCTP: this system's kernel has no SCTP (is the sctp module loaded?)");
}

} // namespace
