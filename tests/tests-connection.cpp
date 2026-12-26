// The connection machinery without Lua (client/net): establishing a
// connection through its layers (TCP or a local socket, TLS, SOCKS, HTTP
// CONNECT, WebSocket), happy eyeballs, the address sent to a proxy, TLS's
// names and what it reports, streams, and error descriptions. Peers are
// local servers written in the tests.

#include "net/connection.hpp"

#include "net/cloexec.hpp"
#include "net/errors.hpp"
#include "net/happy_eyeballs.hpp"
#include "net/httpconnect.hpp"
#include "net/socks.hpp"
#include "net/tls.hpp"

#include <gtest/gtest.h>

#include <boost/asio/ssl.hpp>
#include <boost/beast/core.hpp>
#include <boost/beast/http.hpp>
#include <boost/beast/websocket.hpp>

#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509v3.h>

#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdio>
#include <cstdint>
#include <functional>
#include <future>
#include <memory>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace {

namespace asio = boost::asio;
using tcp = asio::ip::tcp;

auto loopback_acceptor(asio::io_context& io) -> tcp::acceptor
{
    tcp::acceptor acceptor{io, {asio::ip::address_v4::loopback(), 0}};
    return acceptor;
}

auto settings_for(tcp::acceptor const& acceptor) -> Settings
{
    return Settings{
        .base = IpLayer{
            .host = "127.0.0.1",
            .port = acceptor.local_endpoint().port(),
        },
        .layers = {},
    };
}

auto settings_for_host(std::string host, tcp::acceptor const& acceptor) -> Settings
{
    return Settings{
        .base = IpLayer{
            .host = std::move(host),
            .port = acceptor.local_endpoint().port(),
        },
        .layers = {},
    };
}

auto echo_server(
    tcp::acceptor& acceptor,
    std::size_t const request_size,
    std::string response
) -> asio::awaitable<std::string>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);

    std::string request(request_size, '\0');
    co_await asio::async_read(socket, asio::buffer(request), asio::use_awaitable);
    co_await asio::async_write(socket, asio::buffer(response), asio::use_awaitable);
    co_return request;
}

/// An HTTP proxy that records the request header and sends response; with
/// tunnel set it then exchanges PING for PONG
auto http_proxy_server(
    tcp::acceptor& acceptor,
    std::string response,
    bool const tunnel = true
) -> asio::awaitable<std::string>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);

    std::string request;
    co_await asio::async_read_until(
        socket,
        asio::dynamic_buffer(request),
        "\r\n\r\n",
        asio::use_awaitable
    );
    co_await asio::async_write(socket, asio::buffer(response), asio::use_awaitable);

    if (tunnel)
    {
        std::array<char, 4> payload{};
        co_await asio::async_read(socket, asio::buffer(payload), asio::use_awaitable);
        std::string const reply = "PONG";
        co_await asio::async_write(socket, asio::buffer(reply), asio::use_awaitable);
    }
    co_return request;
}

auto connect_and_read(
    std::shared_ptr<connection> const& conn,
    Settings settings,
    std::string post_connect_write,
    std::size_t const response_size
) -> asio::awaitable<std::string>
{
    co_await conn->connect(std::move(settings));
    conn->write(post_connect_write);

    std::string response(response_size, '\0');
    co_await asio::async_read(
        conn->get_stream(),
        asio::buffer(response),
        asio::use_awaitable
    );
    co_return response;
}

// A SOCKS5 proxy that accepts without authentication, records the CONNECT
// request (from VER through DST.PORT), then tunnels one PING/PONG exchange.
auto socks5_proxy_server(tcp::acceptor& acceptor) -> asio::awaitable<std::vector<std::uint8_t>>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);

    std::array<std::uint8_t, 3> hello{};
    co_await asio::async_read(socket, asio::buffer(hello), asio::use_awaitable);
    std::array<std::uint8_t, 2> const method{5, 0};
    co_await asio::async_write(socket, asio::buffer(method), asio::use_awaitable);

    std::vector<std::uint8_t> request(4);
    co_await asio::async_read(socket, asio::buffer(request), asio::use_awaitable);
    std::size_t address_size = 0;
    switch (request[3])
    {
    case 1: address_size = 4; break;
    case 4: address_size = 16; break;
    case 3: {
        request.resize(5);
        co_await asio::async_read(socket, asio::buffer(&request[4], 1), asio::use_awaitable);
        address_size = request[4];
        break;
    }
    default: throw std::runtime_error{"bad ATYP"};
    }
    auto const offset = request.size();
    request.resize(offset + address_size + 2);
    co_await asio::async_read(socket, asio::buffer(&request[offset], address_size + 2), asio::use_awaitable);

    // Succeeded, bound to 192.0.2.1:4321
    std::array<std::uint8_t, 10> const reply{5, 0, 0, 1, 192, 0, 2, 1, 0x10, 0xe1};
    co_await asio::async_write(socket, asio::buffer(reply), asio::use_awaitable);

    std::array<char, 4> payload{};
    co_await asio::async_read(socket, asio::buffer(payload), asio::use_awaitable);
    std::string const pong = "PONG";
    co_await asio::async_write(socket, asio::buffer(pong), asio::use_awaitable);
    co_return request;
}

auto connect_through_socks5_proxy(
    std::shared_ptr<connection> const& conn,
    tcp::acceptor const& acceptor,
    std::string target
) -> asio::awaitable<std::string>
{
    Settings settings{
        .base = IpLayer{
            .host = "127.0.0.1",
            .port = acceptor.local_endpoint().port(),
        },
    };
    settings.layers.emplace_back(Socks5Layer{
        .host = std::move(target),
        .port = 6667,
        .auth = proxy::NoCredential{},
    });
    co_await conn->connect(std::move(settings));
    conn->write("PING");

    std::string response(4, '\0');
    co_await asio::async_read(
        conn->get_stream(),
        asio::buffer(response),
        asio::use_awaitable
    );
    co_return response;
}

auto socks5_request_for(std::string target) -> std::vector<std::uint8_t>
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(io, socks5_proxy_server(acceptor), asio::use_future);
    auto client_result = asio::co_spawn(
        io,
        connect_through_socks5_proxy(conn, acceptor, std::move(target)),
        asio::use_future
    );
    io.run();

    EXPECT_EQ(client_result.get(), "PONG");
    return server_result.get();
}

// A proxy that sends headers without ever ending them, then waits for the
// client to hang up. Returns how many header bytes it sent.
auto endless_http_proxy_server(tcp::acceptor& acceptor) -> asio::awaitable<std::size_t>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);

    std::string request;
    co_await asio::async_read_until(
        socket,
        asio::dynamic_buffer(request),
        "\r\n\r\n",
        asio::use_awaitable
    );

    std::string response = "HTTP/1.1 200 Connection Established\r\n";
    while (response.size() < 64 * 1024)
    {
        response += "X-Filler: 0123456789abcdef0123456789abcdef\r\n";
    }
    co_await asio::async_write(socket, asio::buffer(response), asio::use_awaitable);

    std::array<char, 1> byte{};
    auto const [ec, n] = co_await asio::async_read(socket, asio::buffer(byte), asio::as_tuple(asio::use_awaitable));
    static_cast<void>(ec);
    static_cast<void>(n);
    co_return response.size();
}

auto connect_through_http_proxy_expecting_error(
    std::shared_ptr<connection> const& conn,
    tcp::acceptor const& acceptor
) -> asio::awaitable<boost::system::error_code>
{
    Settings settings{
        .base = IpLayer{
            .host = "127.0.0.1",
            .port = acceptor.local_endpoint().port(),
        },
    };
    settings.layers.emplace_back(HttpLayer{
        .host = "irc.example",
        .port = 6667,
        .auth = proxy::NoCredential{},
    });

    boost::system::error_code result;
    try
    {
        co_await conn->connect(std::move(settings));
    }
    catch (boost::system::system_error const& error)
    {
        result = error.code();
    }
    conn->close();
    co_return result;
}

auto connect_through_http_proxy(
    std::shared_ptr<connection> const& conn,
    tcp::acceptor const& acceptor,
    std::string target = "irc.example"
) -> asio::awaitable<std::string>
{
    Settings settings{
        .base = IpLayer{
            .host = "127.0.0.1",
            .port = acceptor.local_endpoint().port(),
        },
    };
    settings.layers.emplace_back(HttpLayer{
        .host = std::move(target),
        .port = 6667,
        .auth = proxy::NoCredential{},
    });
    co_await conn->connect(std::move(settings));
    conn->write("PING");

    std::string response(4, '\0');
    co_await asio::async_read(
        conn->get_stream(),
        asio::buffer(response),
        asio::use_awaitable
    );
    co_return response;
}

auto connect_then_close_during_read(
    asio::io_context& io,
    std::shared_ptr<connection> const& conn,
    Settings settings
) -> asio::awaitable<boost::system::error_code>
{
    co_await conn->connect(std::move(settings));

    asio::post(io, [conn] { conn->close(); });

    std::array<char, 1> byte{};
    boost::system::error_code error;
    co_await conn->get_stream().async_read_some(
        asio::buffer(byte),
        asio::redirect_error(asio::use_awaitable, error)
    );
    co_return error;
}

TEST(Connection, QueuesEarlyAndConnectedWritesAndReceivesResponse)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);
    std::string const early_request = "NICK test\r\n";
    std::string const connected_request = "USER test 0 * :Test User\r\n";
    std::string const request = early_request + connected_request;
    std::string const response = ":server 001 test :welcome\r\n";

    auto server_result = asio::co_spawn(
        io,
        echo_server(acceptor, request.size(), response),
        asio::use_future
    );

    conn->write(early_request);
    auto client_result = asio::co_spawn(
        io,
        connect_and_read(conn, settings_for(acceptor), connected_request, response.size()),
        asio::use_future
    );

    io.run();

    EXPECT_EQ(client_result.get(), response);
    EXPECT_EQ(server_result.get(), request);
}

TEST(Connection, ConnectsToIpv4ListenerUsingLocalhost)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);
    std::string const request = "HELLO";
    std::string const response = "WELCOME";

    auto server_result = asio::co_spawn(
        io,
        echo_server(acceptor, request.size(), response),
        asio::use_future
    );
    auto client_result = asio::co_spawn(
        io,
        connect_and_read(conn, settings_for_host("localhost", acceptor), request, response.size()),
        asio::use_future
    );

    io.run();

    EXPECT_EQ(client_result.get(), response);
    EXPECT_EQ(server_result.get(), request);
}

TEST(Connection, HttpConnectAcceptsHeaderOnly200AndTransfersTunnelData)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(
        io,
        http_proxy_server(acceptor, "HTTP/1.1 200 Connection Established\r\n\r\n"),
        asio::use_future
    );
    auto client_result = asio::co_spawn(
        io,
        connect_through_http_proxy(conn, acceptor),
        asio::use_future
    );

    io.run();

    EXPECT_EQ(client_result.get(), "PONG");
    EXPECT_TRUE(server_result.get().starts_with("CONNECT irc.example:6667 HTTP/1.1\r\n"));
}

TEST(Connection, HttpConnectAcceptsOther2xxStatus)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(
        io,
        http_proxy_server(acceptor, "HTTP/1.1 201 Created\r\n\r\n"),
        asio::use_future
    );
    auto client_result = asio::co_spawn(
        io,
        connect_through_http_proxy(conn, acceptor),
        asio::use_future
    );

    io.run();

    EXPECT_EQ(client_result.get(), "PONG");
    EXPECT_TRUE(server_result.get().starts_with("CONNECT irc.example:6667 HTTP/1.1\r\n"));
}

TEST(Connection, Socks5SendsIpv4LiteralAsAddress)
{
    std::vector<std::uint8_t> const expected{5, 1, 0, 1, 192, 0, 2, 7, 0x1a, 0x0b};
    EXPECT_EQ(socks5_request_for("192.0.2.7"), expected);
}

TEST(Connection, Socks5SendsIpv6LiteralAsAddress)
{
    std::vector<std::uint8_t> const expected{
        5, 1, 0, 4,
        0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
        0x1a, 0x0b,
    };
    EXPECT_EQ(socks5_request_for("2001:db8::1"), expected);
}

TEST(Connection, Socks5SendsHostnameAsDomainName)
{
    std::vector<std::uint8_t> const expected{
        5, 1, 0, 3, 11, 'i', 'r', 'c', '.', 'e', 'x', 'a', 'm', 'p', 'l', 'e', 0x1a, 0x0b,
    };
    EXPECT_EQ(socks5_request_for("irc.example"), expected);
}

TEST(Connection, Socks5SendsScopedIpv6LiteralAsDomainName)
{
    std::vector<std::uint8_t> const expected{
        5, 1, 0, 3, 12, 'f', 'e', '8', '0', ':', ':', '1', '%', 'e', 't', 'h', '0', 0x1a, 0x0b,
    };
    EXPECT_EQ(socks5_request_for("fe80::1%eth0"), expected);
}

// A SOCKS4 proxy that records the request (through the user ID, and the
// SOCKS4a hostname when there is one) and replies with reply_code. When
// that grants the request, it tunnels one PING/PONG exchange.
auto socks4_proxy_server(tcp::acceptor& acceptor, std::uint8_t const reply_code = 90, std::uint8_t const version = 0)
    -> asio::awaitable<std::vector<std::uint8_t>>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);

    std::vector<std::uint8_t> request(8);
    co_await asio::async_read(socket, asio::buffer(request), asio::use_awaitable);

    // The user ID, then for 0.0.0.x (x nonzero) the hostname, each ending in NUL
    auto const socks4a = request[4] == 0 && request[5] == 0 && request[6] == 0 && request[7] != 0;
    for (auto strings = socks4a ? 2 : 1; strings > 0;)
    {
        std::uint8_t byte;
        co_await asio::async_read(socket, asio::buffer(&byte, 1), asio::use_awaitable);
        request.push_back(byte);
        if (byte == 0)
        {
            --strings;
        }
    }

    // Bound to 192.0.2.1:4321
    std::array<std::uint8_t, 8> const reply{version, reply_code, 0x10, 0xe1, 192, 0, 2, 1};
    co_await asio::async_write(socket, asio::buffer(reply), asio::use_awaitable);

    if (reply_code == 90 && (version == 0 || version == 4))
    {
        std::array<char, 4> payload{};
        co_await asio::async_read(socket, asio::buffer(payload), asio::use_awaitable);
        std::string const pong = "PONG";
        co_await asio::async_write(socket, asio::buffer(pong), asio::use_awaitable);
    }
    co_return request;
}

// Run the proxy server and connect through settings to it, exchanging PING
// for PONG. Returns what the server recorded.
template <typename Request>
auto proxy_exchange(
    asio::io_context& io,
    asio::awaitable<Request> server,
    Settings settings,
    connection::Progress progress = {}
) -> Request
{
    auto conn = connection::create(io);
    auto server_result = asio::co_spawn(io, std::move(server), asio::use_future);
    auto client_result = asio::co_spawn(io, [&]() -> asio::awaitable<std::string> {
        co_await conn->connect(std::move(settings), std::move(progress));
        conn->write("PING");
        std::string response(4, '\0');
        co_await asio::async_read(conn->get_stream(), asio::buffer(response), asio::use_awaitable);
        co_return response;
    }, asio::use_future);
    io.run();

    EXPECT_EQ(client_result.get(), "PONG");
    return server_result.get();
}

// Collects the target of each layer established
auto collect_targets(std::vector<std::string>& targets) -> connection::Progress
{
    return [&targets](std::string const&, LayerInfo const* const info) {
        if (info)
        {
            targets.push_back(info->target);
        }
    };
}

// Connect through settings, which must fail, and return the error's code
// and text
auto connect_failure(asio::io_context& io, Settings settings) -> std::pair<boost::system::error_code, std::string>
{
    auto conn = connection::create(io);
    auto result = asio::co_spawn(io, conn->connect(std::move(settings)), asio::use_future);
    io.run();
    try
    {
        result.get();
    }
    catch (boost::system::system_error const& error)
    {
        return {error.code(), error.what()};
    }
    ADD_FAILURE() << "connect should fail";
    return {};
}

// A local address is what the server sees the connection come from. Only
// Linux has all of 127.0.0.0/8 on its loopback to tell that by.
TEST(Connection, ConnectsFromLocalAddress)
{
    asio::io_context io;
    auto const local = asio::ip::make_address("127.0.0.2");
    {
        tcp::socket probe{io, tcp::v4()};
        boost::system::error_code ec;
        probe.bind({local, 0}, ec);
        if (ec) GTEST_SKIP() << "no 127.0.0.2 here: " << ec.message();
    }

    auto acceptor = loopback_acceptor(io);
    tcp::socket server{io};
    acceptor.async_accept(server, asio::detached);
    auto const port = acceptor.local_endpoint().port();
    auto conn = connection::create(io);
    std::vector<std::string> progress;
    auto result = asio::co_spawn(io,
        conn->connect(Settings{.base = IpLayer{"127.0.0.1", port, local}, .layers = {}},
            [&](std::string const& text, LayerInfo const*) { progress.push_back(text); }),
        asio::use_future);
    io.run();
    result.get();
    EXPECT_EQ(server.remote_endpoint().address(), local);
    auto const where = "127.0.0.1:" + std::to_string(port);
    EXPECT_EQ(progress, (std::vector<std::string>{"connecting to " + where + " from 127.0.0.2", "TCP connected to " + where}));
}

// The local address's family is the only one tried: localhost, which may
// be ::1 first, is reached over IPv4
TEST(Connection, LocalAddressPicksTheFamily)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    tcp::socket server{io};
    acceptor.async_accept(server, asio::detached);
    auto conn = connection::create(io);
    auto result = asio::co_spawn(io,
        conn->connect(Settings{
            .base = IpLayer{"localhost", acceptor.local_endpoint().port(), asio::ip::make_address("127.0.0.1")},
            .layers = {}}),
        asio::use_future);
    io.run();
    result.get();
    EXPECT_TRUE(server.is_open());
}

TEST(Connection, LocalAddressNeedsAHostAddressOfItsFamily)
{
    for (auto const& [host, local, message] : std::vector<std::array<std::string, 3>>{
        {"::1", "127.0.0.1", "connecting to [::1]:6667 from 127.0.0.1: "
            "no IPv4 address found for the host, and the local address is IPv4"},
        {"127.0.0.1", "::1", "connecting to 127.0.0.1:6667 from ::1: "
            "no IPv6 address found for the host, and the local address is IPv6"}})
    {
        asio::io_context io;
        auto const failure = connect_failure(io,
            Settings{.base = IpLayer{host, 6667, asio::ip::make_address(local)}, .layers = {}});
        EXPECT_EQ(failure.second, message);
    }
}

TEST(Connection, ReportsALocalAddressThisHostLacks)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto const port = acceptor.local_endpoint().port();
    auto const [code, text] = connect_failure(io,
        Settings{.base = IpLayer{"127.0.0.1", port, asio::ip::make_address("192.0.2.1")}, .layers = {}});
    EXPECT_EQ(code, boost::system::errc::address_not_available);
    EXPECT_EQ(text, "connecting to 127.0.0.1:" + std::to_string(port)
        + " from 192.0.2.1: cannot use the local address: " + code.message());
}

auto socks4_request_for(std::string target, Resolve const resolve = Resolve::Proxy) -> std::vector<std::uint8_t>
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks4Layer{.host = std::move(target), .port = 6667, .resolve = resolve});
    return proxy_exchange(io, socks4_proxy_server(acceptor), std::move(settings));
}

TEST(Connection, Socks4SendsIpv4LiteralAsAddress)
{
    std::vector<std::uint8_t> const expected{4, 1, 0x1a, 0x0b, 192, 0, 2, 7, 0};
    EXPECT_EQ(socks4_request_for("192.0.2.7"), expected);
}

TEST(Connection, Socks4SendsHostnameWithSocks4a)
{
    std::vector<std::uint8_t> const expected{
        4, 1, 0x1a, 0x0b, 0, 0, 0, 1, 0, 'i', 'r', 'c', '.', 'e', 'x', 'a', 'm', 'p', 'l', 'e', 0,
    };
    EXPECT_EQ(socks4_request_for("irc.example"), expected);
}

TEST(Connection, Socks4ClientResolvesToIpv4)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks4Layer{.host = "localhost", .port = 6667, .resolve = Resolve::Client});

    std::vector<std::string> targets;
    std::vector<std::uint8_t> const expected{4, 1, 0x1a, 0x0b, 127, 0, 0, 1, 0};
    EXPECT_EQ(proxy_exchange(io, socks4_proxy_server(acceptor), std::move(settings), collect_targets(targets)), expected);
    EXPECT_EQ(targets, (std::vector<std::string>{"", "127.0.0.1:6667"}));
}

TEST(Connection, Socks4RefusesIpv6Literal)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks4Layer{.host = "2001:db8::1", .port = 6667});

    tcp::socket socket{io};
    acceptor.async_accept(socket, [](boost::system::error_code) {});
    auto const [code, text] = connect_failure(io, std::move(settings));
    EXPECT_EQ(code, socks::SocksErrc::Ipv6NotSupported);
    EXPECT_EQ(text, "SOCKS4 proxy to [2001:db8::1]:6667: SOCKS4 cannot connect to an IPv6 address");
}

TEST(Connection, Socks4ReportsRejection)
{
    // 0 isn't a SOCKS4 reply code, and must not be taken as success
    for (std::uint8_t const code : {91, 92, 93, 0})
    {
        asio::io_context io;
        auto acceptor = loopback_acceptor(io);
        auto settings = settings_for(acceptor);
        settings.layers.emplace_back(Socks4Layer{.host = "irc.example", .port = 6667});

        asio::co_spawn(io, socks4_proxy_server(acceptor, code), asio::detached);
        auto const expected = code == 0 ? socks::SocksErrc::RequestRejected : static_cast<socks::SocksErrc>(code);
        EXPECT_EQ(connect_failure(io, std::move(settings)).first, expected) << int{code};
    }
}

TEST(Connection, Socks5ClientResolvePrefersIpv4Hop)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{
        .host = "localhost", .port = 6667, .auth = proxy::NoCredential{}, .resolve = Resolve::Client});

    std::vector<std::string> targets;
    std::vector<std::uint8_t> const expected{5, 1, 0, 1, 127, 0, 0, 1, 0x1a, 0x0b};
    EXPECT_EQ(proxy_exchange(io, socks5_proxy_server(acceptor), std::move(settings), collect_targets(targets)), expected);
    EXPECT_EQ(targets, (std::vector<std::string>{"", "127.0.0.1:6667"})) << "the resolved address is reported";
}

TEST(Connection, ProxyTargetIsReportedOnlyWhenResolvedHere)
{
    // A name the proxy resolves, an address given as such, and a scoped
    // literal sent as a name: nothing was resolved here
    for (auto const& [host, resolve] : std::vector<std::pair<std::string, Resolve>>{
             {"localhost", Resolve::Proxy},
             {"192.0.2.7", Resolve::Client},
             {"fe80::1%eth0", Resolve::Client},
         })
    {
        asio::io_context io;
        auto acceptor = loopback_acceptor(io);
        auto settings = settings_for(acceptor);
        settings.layers.emplace_back(Socks5Layer{
            .host = host, .port = 6667, .auth = proxy::NoCredential{}, .resolve = resolve});

        std::vector<std::string> targets;
        proxy_exchange(io, socks5_proxy_server(acceptor), std::move(settings), collect_targets(targets));
        EXPECT_EQ(targets, (std::vector<std::string>{"", ""})) << host;
    }
}

// An acceptor on ::1, when there is IPv6 loopback and localhost resolves
// to ::1 as well as 127.0.0.1; else nullopt, with why set
auto ipv6_loopback_acceptor(asio::io_context& io, std::string& why) -> std::optional<tcp::acceptor>
{
    boost::system::error_code ec;
    tcp::resolver resolver{io};
    auto const results = resolver.resolve("localhost", "6667", tcp::resolver::numeric_service, ec);
    auto const has = [&](auto const& address) {
        return std::ranges::any_of(results, [&](auto const& entry) { return entry.endpoint().address() == address; });
    };
    if (ec || not has(asio::ip::address{asio::ip::address_v6::loopback()}) || not has(asio::ip::address{asio::ip::address_v4::loopback()}))
    {
        why = "localhost doesn't resolve to both ::1 and 127.0.0.1";
        return std::nullopt;
    }
    tcp::acceptor acceptor{io};
    acceptor.open(tcp::v6(), ec);
    if (not ec) acceptor.bind({asio::ip::address_v6::loopback(), 0}, ec);
    if (not ec) acceptor.listen(asio::socket_base::max_listen_connections, ec);
    if (ec)
    {
        why = "no IPv6 loopback: " + ec.message();
        return std::nullopt;
    }
    return acceptor;
}

TEST(Connection, Socks5ClientResolvePrefersIpv6Hop)
{
    asio::io_context io;
    std::string why;
    auto maybe_acceptor = ipv6_loopback_acceptor(io, why);
    if (not maybe_acceptor)
    {
        GTEST_SKIP() << why;
    }
    auto& acceptor = *maybe_acceptor;

    auto settings = settings_for_host("::1", acceptor);
    settings.layers.emplace_back(Socks5Layer{
        .host = "localhost", .port = 6667, .auth = proxy::NoCredential{}, .resolve = Resolve::Client});

    std::vector<std::string> targets;
    std::vector<std::uint8_t> const expected{
        5, 1, 0, 4,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
        0x1a, 0x0b,
    };
    EXPECT_EQ(proxy_exchange(io, socks5_proxy_server(acceptor), std::move(settings), collect_targets(targets)), expected);
    EXPECT_EQ(targets, (std::vector<std::string>{"", "[::1]:6667"})) << "bracketed";
}

TEST(Connection, Socks4ClientResolveTakesIpv4OverAnIpv6Hop)
{
    asio::io_context io;
    std::string why;
    auto maybe_acceptor = ipv6_loopback_acceptor(io, why);
    if (not maybe_acceptor)
    {
        GTEST_SKIP() << why;
    }
    auto& acceptor = *maybe_acceptor;

    auto settings = settings_for_host("::1", acceptor);
    settings.layers.emplace_back(Socks4Layer{.host = "localhost", .port = 6667, .resolve = Resolve::Client});

    std::vector<std::uint8_t> const expected{4, 1, 0x1a, 0x0b, 127, 0, 0, 1, 0};
    EXPECT_EQ(proxy_exchange(io, socks4_proxy_server(acceptor), std::move(settings)), expected);
}

TEST(Connection, Socks4SendsScopedIpv6LiteralWithSocks4a)
{
    std::vector<std::uint8_t> const expected{
        4, 1, 0x1a, 0x0b, 0, 0, 0, 1, 0, 'f', 'e', '8', '0', ':', ':', '1', '%', 'e', 't', 'h', '0', 0,
    };
    EXPECT_EQ(socks4_request_for("fe80::1%eth0", Resolve::Client), expected);
}

TEST(Connection, Socks4SendsIpv4MappedAddressAsIpv4)
{
    std::vector<std::uint8_t> const expected{4, 1, 0x1a, 0x0b, 192, 0, 2, 7, 0};
    EXPECT_EQ(socks4_request_for("::ffff:192.0.2.7"), expected);
}

TEST(Connection, Socks4AcceptsReplyVersionFour)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks4Layer{.host = "irc.example", .port = 6667});
    proxy_exchange(io, socks4_proxy_server(acceptor, 90, 4), std::move(settings));
}

TEST(Connection, Socks4RefusesOtherReplyVersions)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks4Layer{.host = "irc.example", .port = 6667});

    asio::co_spawn(io, socks4_proxy_server(acceptor, 90, 5), asio::detached);
    EXPECT_EQ(connect_failure(io, std::move(settings)).first, socks::SocksErrc::WrongVersion);
}

TEST(Connection, Socks5ReportsUnassignedReplyAsGeneralFailure)
{
    // 91 is a SOCKS4 code, and unassigned in SOCKS5
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::NoCredential{}});

    asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        tcp::socket socket{io};
        co_await acceptor.async_accept(socket, asio::use_awaitable);
        std::array<std::uint8_t, 3> hello{};
        co_await asio::async_read(socket, asio::buffer(hello), asio::use_awaitable);
        std::array<std::uint8_t, 2> const method{5, 0};
        co_await asio::async_write(socket, asio::buffer(method), asio::use_awaitable);
        std::array<std::uint8_t, 18> request{};
        co_await asio::async_read(socket, asio::buffer(request), asio::use_awaitable);
        std::array<std::uint8_t, 10> const reply{5, 91, 0, 1, 0, 0, 0, 0, 0, 0};
        co_await asio::async_write(socket, asio::buffer(reply), asio::use_awaitable);
    }, asio::detached);

    EXPECT_EQ(connect_failure(io, std::move(settings)).first, socks::SocksErrc::GeneralFailure);
}

TEST(Connection, ClientLookupFailureNamesTheLayer)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{
        .host = "name.invalid", .port = 6667, .auth = proxy::NoCredential{}, .resolve = Resolve::Client});

    tcp::socket socket{io};
    acceptor.async_accept(socket, [](boost::system::error_code) {});
    auto const [code, text] = connect_failure(io, std::move(settings));
    EXPECT_TRUE(code) << "fails";
    EXPECT_TRUE(text.starts_with("SOCKS5 proxy to name.invalid:6667: ")) << text;
}

TEST(Connection, CloseDuringClientLookupAbortsBeforeTheProxyHearsAnything)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{
        .host = "localhost", .port = 6667, .auth = proxy::NoCredential{}, .resolve = Resolve::Client});

    // The proxy counts the bytes it receives before the client hangs up
    std::size_t received = 0;
    asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        tcp::socket socket{io};
        co_await acceptor.async_accept(socket, asio::use_awaitable);
        std::array<char, 64> buffer{};
        auto const [error, n] = co_await socket.async_read_some(asio::buffer(buffer), asio::as_tuple(asio::use_awaitable));
        static_cast<void>(error);
        received = n;
    }, asio::detached);

    // Posted from the TCP layer's report, the close runs once the lookup has
    // started, whether or not it has answered yet
    auto conn = connection::create(io);
    auto result = asio::co_spawn(
        io,
        conn->connect(std::move(settings), [&io, conn](std::string const&, LayerInfo const* const info) {
            if (info && info->type == "tcp")
            {
                asio::post(io, [conn] { conn->close(); });
            }
        }),
        asio::use_future
    );
    io.run_for(std::chrono::seconds{10});
    ASSERT_TRUE(io.stopped()) << "timed out";

    try
    {
        result.get();
        FAIL() << "connect should fail after close";
    }
    catch (boost::system::system_error const& error)
    {
        EXPECT_EQ(error.code(), asio::error::operation_aborted);
    }
    EXPECT_EQ(received, 0u) << "nothing sent to the proxy";
}

using asio::ip::make_address;

TEST(ProxyAddress, PicksTheFirstWithoutAHop)
{
    std::vector const addresses{make_address("2001:db8::1"), make_address("192.0.2.1")};
    EXPECT_EQ(proxy_address::pick(addresses, std::nullopt, false), make_address("2001:db8::1"));
}

TEST(ProxyAddress, PrefersTheHopsFamily)
{
    std::vector const addresses{make_address("192.0.2.1"), make_address("2001:db8::1"), make_address("192.0.2.2")};
    EXPECT_EQ(proxy_address::pick(addresses, tcp::v6(), false), make_address("2001:db8::1"));
    EXPECT_EQ(proxy_address::pick(addresses, tcp::v4(), false), make_address("192.0.2.1"));
}

TEST(ProxyAddress, FallsBackToTheFirstOfTheOtherFamily)
{
    std::vector const addresses{make_address("192.0.2.1"), make_address("192.0.2.2")};
    EXPECT_EQ(proxy_address::pick(addresses, tcp::v6(), false), make_address("192.0.2.1"));
}

TEST(ProxyAddress, Ipv4OnlyTakesIpv4OverAnIpv6Hop)
{
    std::vector const addresses{make_address("2001:db8::1"), make_address("192.0.2.1")};
    EXPECT_EQ(proxy_address::pick(addresses, tcp::v6(), true), make_address("192.0.2.1"));
}

TEST(ProxyAddress, Ipv4OnlyWithNoneFails)
{
    std::vector const addresses{make_address("2001:db8::1")};
    try
    {
        proxy_address::pick(addresses, std::nullopt, true);
        FAIL() << "should fail";
    }
    catch (boost::system::system_error const& error)
    {
        EXPECT_EQ(error.code(), socks::SocksErrc::NoIpv4Address);
    }
}

TEST(ProxyAddress, SkipsScopedAddresses)
{
    std::vector const addresses{make_address("fe80::1%1"), make_address("2001:db8::1")};
    EXPECT_EQ(proxy_address::pick(addresses, tcp::v6(), false), make_address("2001:db8::1"));

    std::vector const only_scoped{make_address("fe80::1%1")};
    EXPECT_THROW(proxy_address::pick(only_scoped, std::nullopt, false), std::runtime_error);
}

TEST(Connection, Socks5ProxyResolveSendsName)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{
        .host = "localhost", .port = 6667, .auth = proxy::NoCredential{}, .resolve = Resolve::Proxy});

    std::vector<std::uint8_t> const expected{
        5, 1, 0, 3, 9, 'l', 'o', 'c', 'a', 'l', 'h', 'o', 's', 't', 0x1a, 0x0b,
    };
    EXPECT_EQ(proxy_exchange(io, socks5_proxy_server(acceptor), std::move(settings)), expected);
}

TEST(Connection, HttpConnectClientResolveSendsAddress)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(HttpLayer{
        .host = "localhost", .port = 6667, .auth = proxy::NoCredential{}, .resolve = Resolve::Client});

    std::vector<std::string> targets;
    auto const request = proxy_exchange(
        io, http_proxy_server(acceptor, "HTTP/1.1 200 Connection Established\r\n\r\n"), std::move(settings),
        collect_targets(targets));
    EXPECT_TRUE(request.starts_with("CONNECT 127.0.0.1:6667 HTTP/1.1\r\n")) << request;
    EXPECT_EQ(targets, (std::vector<std::string>{"", "127.0.0.1:6667"}));
}

auto http_connect_request_for(std::string target) -> std::string
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(
        io,
        http_proxy_server(acceptor, "HTTP/1.1 200 Connection Established\r\n\r\n"),
        asio::use_future
    );
    auto client_result = asio::co_spawn(
        io,
        connect_through_http_proxy(conn, acceptor, std::move(target)),
        asio::use_future
    );
    io.run();

    EXPECT_EQ(client_result.get(), "PONG");
    return server_result.get();
}

TEST(Connection, HttpConnectBracketsIpv6Literal)
{
    auto const request = http_connect_request_for("2001:db8::1");
    EXPECT_TRUE(request.starts_with("CONNECT [2001:db8::1]:6667 HTTP/1.1\r\n")) << request;
    EXPECT_NE(request.find("\r\nHost: [2001:db8::1]:6667\r\n"), std::string::npos) << request;
}

TEST(Connection, HttpConnectEncodesIpv6Zone)
{
    auto const request = http_connect_request_for("fe80::1%eth0");
    EXPECT_TRUE(request.starts_with("CONNECT [fe80::1%25eth0]:6667 HTTP/1.1\r\n")) << request;
}

TEST(Connection, HttpConnectLeavesIpv4LiteralBare)
{
    auto const request = http_connect_request_for("192.0.2.7");
    EXPECT_TRUE(request.starts_with("CONNECT 192.0.2.7:6667 HTTP/1.1\r\n")) << request;
}

TEST(TlsNames, VerifiesHostnamesAndAddressesAsGiven)
{
    EXPECT_EQ(tls_names::verification("irc.example"), "irc.example");
    EXPECT_EQ(tls_names::verification("192.0.2.7"), "192.0.2.7");
    EXPECT_EQ(tls_names::verification("2001:db8::1"), "2001:db8::1");
}

TEST(TlsNames, VerifiesScopedIpv6LiteralWithoutZone)
{
    EXPECT_EQ(tls_names::verification("fe80::1%eth0"), "fe80::1");
    EXPECT_EQ(tls_names::verification("fe80::1%7"), "fe80::1");
}

TEST(TlsNames, SendsHostnameAsServerName)
{
    EXPECT_EQ(tls_names::server_name("irc.example"), "irc.example");
}

TEST(TlsNames, SendsNoServerNameForIpLiteralsOrEmpty)
{
    EXPECT_EQ(tls_names::server_name("192.0.2.7"), std::nullopt);
    EXPECT_EQ(tls_names::server_name("2001:db8::1"), std::nullopt);
    EXPECT_EQ(tls_names::server_name("fe80::1%eth0"), std::nullopt);
    EXPECT_EQ(tls_names::server_name(""), std::nullopt);
}

auto resolved(
    std::optional<std::string_view> const verify,
    std::optional<std::string_view> const sni,
    std::string_view const host
) -> std::pair<std::string, std::string>
{
    auto names = tls_names::resolve(verify, sni, host);
    return {std::move(names.verify), std::move(names.sni)};
}

using Names = std::pair<std::string, std::string>;

TEST(TlsNames, BothDefaultToHost)
{
    EXPECT_EQ(resolved({}, {}, "irc.example"), (Names{"irc.example", "irc.example"}));
}

TEST(TlsNames, VerifyIsTheDefaultServerName)
{
    // Connecting by address while checking the certificate's name
    EXPECT_EQ(resolved("irc.example", {}, "192.0.2.7"), (Names{"irc.example", "irc.example"}));
}

TEST(TlsNames, ServerNameIsTheDefaultVerify)
{
    EXPECT_EQ(resolved({}, "irc.example", "localhost"), (Names{"irc.example", "irc.example"}));
}

TEST(TlsNames, BothGivenAreKept)
{
    EXPECT_EQ(resolved("cert.example", "front.example", "host"), (Names{"cert.example", "front.example"}));
}

TEST(TlsNames, EmptyNameTurnsOffOnlyItsOwnUse)
{
    EXPECT_EQ(resolved("", {}, "irc.example"), (Names{"", "irc.example"}));
    EXPECT_EQ(resolved({}, "", "irc.example"), (Names{"irc.example", ""}));
    EXPECT_EQ(resolved("", "", "irc.example"), (Names{"", ""}));
}

TEST(TlsNames, LocalSocketHasNoHostDefault)
{
    EXPECT_EQ(resolved("", {}, ""), (Names{"", ""}));
    EXPECT_EQ(resolved("irc.example", {}, ""), (Names{"irc.example", "irc.example"}));
}

TEST(Connection, HttpConnectRejectsOversizedResponse)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(
        io,
        endless_http_proxy_server(acceptor),
        asio::use_future
    );
    auto client_result = asio::co_spawn(
        io,
        connect_through_http_proxy_expecting_error(conn, acceptor),
        asio::use_future
    );

    io.run();

    EXPECT_TRUE(client_result.get().failed());
    EXPECT_GT(server_result.get(), 8u * 1024u);
}

TEST(Connection, ClosingBeforeConnectAbortsConnect)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);
    conn->close();

    auto result = asio::co_spawn(
        io,
        conn->connect(settings_for(acceptor)),
        asio::use_future
    );
    io.run();

    try
    {
        static_cast<void>(result.get());
        FAIL() << "connect should fail after close";
    }
    catch (boost::system::system_error const& error)
    {
        EXPECT_EQ(error.code(), asio::error::operation_aborted);
    }
}

// A caller that accepts total cancellation can abort a connect mid-handshake
// with it, not only with terminal
TEST(Connection, TotalCancellationDuringHandshakeAbortsConnect)
{
    asio::io_context io;
    // Never accepts: the kernel completes the TCP connect, and the "proxy"
    // never answers the CONNECT request
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(HttpLayer{.host = "irc.example", .port = 6667, .auth = proxy::NoCredential{}});
    auto conn = connection::create(io);
    asio::cancellation_signal cancellation;

    auto const progress = [&io, &cancellation](std::string const&, LayerInfo const* const info) {
        if (info && info->type == "tcp")
        {
            // Runs once the HTTP layer is waiting on the proxy
            asio::post(io, [&cancellation] { cancellation.emit(asio::cancellation_type::total); });
        }
    };
    auto const run = [](std::shared_ptr<connection> conn, Settings settings, connection::Progress progress) -> asio::awaitable<void> {
        co_await asio::this_coro::reset_cancellation_state(asio::enable_total_cancellation());
        co_await conn->connect(std::move(settings), std::move(progress));
    };
    auto result = asio::co_spawn(
        io,
        run(conn, std::move(settings), progress),
        asio::bind_cancellation_slot(cancellation.slot(), asio::use_future)
    );
    io.run_for(std::chrono::seconds{10});
    ASSERT_TRUE(io.stopped()) << "timed out";

    try
    {
        result.get();
        FAIL() << "connect should fail after cancellation";
    }
    catch (boost::system::system_error const& error)
    {
        EXPECT_EQ(error.code(), asio::error::operation_aborted);
    }
}

TEST(Connection, SecondConnectThrows)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto first = asio::co_spawn(io, conn->connect(settings_for(acceptor)), asio::use_future);
    auto second = asio::co_spawn(io, conn->connect(settings_for(acceptor)), asio::use_future);
    io.run();

    static_cast<void>(first.get());
    EXPECT_THROW(second.get(), std::logic_error);
}

TEST(Connection, CancelingConnectBeforeItStartsAbortsConnect)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);
    asio::cancellation_signal cancellation;

    auto result = asio::co_spawn(
        io,
        conn->connect(settings_for(acceptor)),
        asio::bind_cancellation_slot(cancellation.slot(), asio::use_future)
    );
    cancellation.emit(asio::cancellation_type::all);
    io.run();

    try
    {
        static_cast<void>(result.get());
        FAIL() << "connect should fail after cancellation";
    }
    catch (boost::system::system_error const& error)
    {
        EXPECT_EQ(error.code(), asio::error::operation_aborted);
    }
}

/// One exchange of a scripted proxy: read `read` bytes, then write `reply`
struct ProxyStep
{
    std::size_t read;
    std::vector<std::uint8_t> reply;
};

/// A proxy that runs steps in order, recording all it reads. With tunnel
/// set it then exchanges PING for PONG.
auto scripted_proxy(tcp::acceptor& acceptor, std::vector<ProxyStep> const steps, bool const tunnel)
    -> asio::awaitable<std::vector<std::uint8_t>>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);
    std::vector<std::uint8_t> received;
    for (auto const& step : steps)
    {
        std::vector<std::uint8_t> bytes(step.read);
        co_await asio::async_read(socket, asio::buffer(bytes), asio::use_awaitable);
        received.insert(received.end(), bytes.begin(), bytes.end());
        co_await asio::async_write(socket, asio::buffer(step.reply), asio::use_awaitable);
    }
    if (tunnel)
    {
        std::array<char, 4> payload{};
        co_await asio::async_read(socket, asio::buffer(payload), asio::use_awaitable);
        co_await asio::async_write(socket, asio::buffer(std::string_view{"PONG"}), asio::use_awaitable);
    }
    co_return received;
}

/// The bytes of a string, for building expected requests
auto bytes_of(std::string_view const text) -> std::vector<std::uint8_t>
{
    return {text.begin(), text.end()};
}

/// The endpoint reported by each layer established
auto collect_endpoints(std::vector<std::string>& endpoints) -> connection::Progress
{
    return [&endpoints](std::string const&, LayerInfo const* const info) {
        if (info)
        {
            endpoints.push_back(info->endpoint);
        }
    };
}

// The SOCKS5 CONNECT request for irc.example:6667
std::vector<std::uint8_t> const socks5_irc_example{
    5, 1, 0, 3, 11, 'i', 'r', 'c', '.', 'e', 'x', 'a', 'm', 'p', 'l', 'e', 0x1a, 0x0b,
};

TEST(Socks, Socks5AuthenticatesWithUsernameAndPassword)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::UsernamePasswordCredential{"u", "secret"}});

    std::vector<std::string> endpoints;
    auto const received = proxy_exchange(io, scripted_proxy(acceptor, {
        {3, {5, 2}},
        {10, {1, 0}},
        {18, {5, 0, 0, 1, 192, 0, 2, 1, 0x10, 0xe1}},
    }, true), std::move(settings), collect_endpoints(endpoints));

    auto expected = std::vector<std::uint8_t>{5, 1, 2, 1, 1, 'u', 6};
    auto const secret = bytes_of("secret");
    expected.insert(expected.end(), secret.begin(), secret.end());
    expected.insert(expected.end(), socks5_irc_example.begin(), socks5_irc_example.end());
    EXPECT_EQ(received, expected);
    EXPECT_EQ(endpoints.back(), "192.0.2.1:4321");
}

TEST(Socks, Socks5ReportsRejectedCredentials)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::UsernamePasswordCredential{"u", "secret"}});

    asio::co_spawn(io, scripted_proxy(acceptor, {{3, {5, 2}}, {10, {1, 1}}}, false), asio::detached);
    EXPECT_EQ(connect_failure(io, std::move(settings)).first, socks::SocksErrc::AuthenticationFailed);
}

TEST(Socks, Socks5RefusesAMethodNotOffered)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::NoCredential{}});

    // Username/password, when only no authentication was offered
    asio::co_spawn(io, scripted_proxy(acceptor, {{3, {5, 2}}}, false), asio::detached);
    EXPECT_EQ(connect_failure(io, std::move(settings)).first, socks::SocksErrc::NoAcceptableMethods);
}

TEST(Socks, Socks5ReportsAnIpv6BoundAddress)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::NoCredential{}});

    std::vector<std::string> endpoints;
    proxy_exchange(io, scripted_proxy(acceptor, {
        {3, {5, 0}},
        {18, {5, 0, 0, 4, 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0x10, 0xe1}},
    }, true), std::move(settings), collect_endpoints(endpoints));
    EXPECT_EQ(endpoints.back(), "[2001:db8::1]:4321");
}

TEST(Socks, Socks5RefusesADomainNameBoundAddress)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::NoCredential{}});

    asio::co_spawn(io, scripted_proxy(acceptor, {{3, {5, 0}}, {18, {5, 0, 0, 3, 1, 'x', 0, 0}}}, false), asio::detached);
    EXPECT_EQ(connect_failure(io, std::move(settings)).first, socks::SocksErrc::UnsupportedEndpointAddress);
}

TEST(Socks, Socks5RefusesANonzeroReservedByte)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::NoCredential{}});

    asio::co_spawn(io, scripted_proxy(acceptor, {{3, {5, 0}}, {18, {5, 0, 1, 1, 0, 0, 0, 0, 0, 0}}}, false), asio::detached);
    EXPECT_EQ(connect_failure(io, std::move(settings)).first, socks::SocksErrc::GeneralFailure);
}

TEST(Socks, Socks5RefusesLongNamesBeforeSendingAnything)
{
    auto const failure = [](Socks5Layer layer) {
        asio::io_context io;
        auto acceptor = loopback_acceptor(io);
        auto settings = settings_for(acceptor);
        settings.layers.emplace_back(std::move(layer));
        // The proxy only accepts: nothing is sent before the check
        asio::co_spawn(io, scripted_proxy(acceptor, {}, false), asio::detached);
        return connect_failure(io, std::move(settings)).first;
    };
    std::string const long_text(256, 'x');
    EXPECT_EQ(failure(Socks5Layer{long_text, 6667, proxy::NoCredential{}}), socks::SocksErrc::DomainTooLong);
    EXPECT_EQ(failure(Socks5Layer{"irc.example", 6667, proxy::UsernamePasswordCredential{long_text, "p"}}),
        socks::SocksErrc::UsernameTooLong);
    EXPECT_EQ(failure(Socks5Layer{"irc.example", 6667, proxy::UsernamePasswordCredential{"u", long_text}}),
        socks::SocksErrc::PasswordTooLong);
}

TEST(HttpConnect, SendsBasicCredentials)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(HttpLayer{"irc.example", 6667, proxy::UsernamePasswordCredential{"u", "secret"}});

    auto const request = proxy_exchange(io, http_proxy_server(acceptor, "HTTP/1.1 200 OK\r\n\r\n"), std::move(settings));
    // base64("u:secret")
    EXPECT_NE(request.find("\r\nProxy-Authorization: Basic dTpzZWNyZXQ=\r\n"), std::string::npos) << request;
}

TEST(HttpConnect, ReportsARefusalByItsStatus)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(HttpLayer{"irc.example", 6667, proxy::NoCredential{}});

    asio::co_spawn(io, http_proxy_server(acceptor, "HTTP/1.1 407 Proxy Authentication Required\r\n\r\n", false), asio::detached);
    auto const [code, text] = connect_failure(io, std::move(settings));
    EXPECT_EQ(code, boost::system::error_code(407, httpconnect::http_category()));
    EXPECT_TRUE(text.ends_with("HTTP 407")) << text;
}

TEST(HttpConnect, ReportsARefusalByAnUnlistedStatus)
{
    for (std::string const status : {"599", "000"})
    {
        asio::io_context io;
        auto acceptor = loopback_acceptor(io);
        auto settings = settings_for(acceptor);
        settings.layers.emplace_back(HttpLayer{"irc.example", 6667, proxy::NoCredential{}});

        auto const response = "HTTP/1.1 " + status + " Custom Failure\r\n\r\n";
        asio::co_spawn(io, http_proxy_server(acceptor, response, false), asio::detached);
        auto const [code, text] = connect_failure(io, std::move(settings));
        EXPECT_TRUE(code.failed()) << status;
        EXPECT_TRUE(text.ends_with("HTTP " + std::to_string(std::stoi(status)))) << text;
    }
}

TEST(HttpConnect, ReportsAMalformedResponse)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(HttpLayer{"irc.example", 6667, proxy::NoCredential{}});

    asio::co_spawn(io, http_proxy_server(acceptor, "nonsense\r\n\r\n", false), asio::detached);
    EXPECT_TRUE(connect_failure(io, std::move(settings)).first.failed());
}

/// Run a proxy handshake against a server that reads the client's first
/// message and never replies, emitting cancellation on the handshake's slot
/// once that message has arrived. Returns the error the handshake completed
/// with, or nullopt if it didn't complete.
template <typename Handshake>
auto handshake_error_after_cancel(std::size_t const first_message_size, Handshake handshake)
    -> std::optional<boost::system::error_code>
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    Stream stream{io};
    stream.reset_ip().connect(acceptor.local_endpoint());
    auto server = acceptor.accept();

    asio::cancellation_signal cancellation;
    std::optional<boost::system::error_code> result;
    asio::co_spawn(io, handshake(stream), asio::bind_cancellation_slot(
        cancellation.slot(),
        [&result](std::exception_ptr const e, auto&&...) {
            try
            {
                if (e)
                {
                    std::rethrow_exception(e);
                }
                result = boost::system::error_code{};
            }
            catch (boost::system::system_error const& error)
            {
                result = error.code();
            }
        }
    ));

    std::vector<std::uint8_t> request(first_message_size);
    asio::async_read(server, asio::buffer(request),
        [&cancellation](boost::system::error_code const&, std::size_t) {
            cancellation.emit(asio::cancellation_type::terminal);
        });

    io.run_for(std::chrono::seconds{5});
    return result;
}

TEST(Socks, CancelingSocks5HandshakeAbortsIt)
{
    auto const error = handshake_error_after_cancel(3, [](Stream& stream) {
        return socks::connect5(stream, std::string{"irc.example"}, 6667, proxy::NoCredential{});
    });
    EXPECT_EQ(error, std::optional{boost::system::error_code{asio::error::operation_aborted}});
}

TEST(Socks, CancelingSocks4HandshakeAbortsIt)
{
    auto const error = handshake_error_after_cancel(9, [](Stream& stream) {
        return socks::connect4(stream, asio::ip::make_address("192.0.2.7"), 6667);
    });
    EXPECT_EQ(error, std::optional{boost::system::error_code{asio::error::operation_aborted}});
}

TEST(HttpConnect, CancelingHandshakeAbortsIt)
{
    auto const error = handshake_error_after_cancel(4, [](Stream& stream) {
        return httpconnect::connect(stream, "irc.example", 6667, proxy::NoCredential{});
    });
    EXPECT_EQ(error, std::optional{boost::system::error_code{asio::error::operation_aborted}});
}

TEST(Errors, DescribeLeavesOutInternals)
{
    EXPECT_EQ(describe_error(asio::error::eof), "connection closed");
    EXPECT_EQ(describe_error(asio::error::host_not_found), "host name not found");
    EXPECT_EQ(describe_error(asio::ssl::error::stream_truncated), "connection closed unexpectedly");
    EXPECT_EQ(describe_error(socks::SocksErrc::HostUnreachable), "host unreachable");

    static constexpr boost::source_location location = BOOST_CURRENT_LOCATION;
    boost::system::error_code const unknown{EACCES, boost::system::system_category(), &location};
    EXPECT_EQ(describe_error(unknown), unknown.message());

    OPENSSL_init_ssl(OPENSSL_INIT_LOAD_SSL_STRINGS, nullptr);
    boost::system::error_code const tls{
        static_cast<int>(ERR_PACK(ERR_LIB_SSL, 0, SSL_R_CERTIFICATE_VERIFY_FAILED)),
        asio::error::get_ssl_category()};
    EXPECT_EQ(describe_error(tls), "certificate verify failed");
}

/// The text reported as the last layer starts, where the connection is closed
auto last_start_text(Settings settings) -> std::string
{
    asio::io_context io;
    auto conn = connection::create(io);
    auto remaining = settings.layers.size() + 1;
    std::string last;
    auto result = asio::co_spawn(
        io,
        conn->connect(std::move(settings), [&](std::string const& text, LayerInfo const* const established) {
            if (not established && --remaining == 0)
            {
                last = text;
                conn->close();
            }
        }),
        asio::use_future
    );
    io.run_for(std::chrono::seconds{10});
    EXPECT_TRUE(io.stopped()) << "timed out";
    return last;
}

TEST(Errors, StartTextNamesTheLayer)
{
    EXPECT_EQ(last_start_text({.base = IpLayer{"::1", 6667}, .layers = {}}), "connecting to [::1]:6667");
    EXPECT_EQ(last_start_text({.base = LocalLayer{"/tmp/irc"}, .layers = {}}), "connecting to /tmp/irc");
    EXPECT_EQ(last_start_text({.base = SctpLayer{"::1", 6667}, .layers = {}}), "connecting to [::1]:6667 over SCTP");

    asio::io_context io;
    auto acceptor = loopback_acceptor(io); // the backlog is enough
    auto const over_tcp = [&](AnyLayer layer) {
        auto settings = settings_for(acceptor);
        settings.layers.push_back(std::move(layer));
        return last_start_text(std::move(settings));
    };
    EXPECT_EQ(over_tcp(TlsLayer{.verify = "", .sni = "name"}), "TLS with name");
    EXPECT_EQ(over_tcp(TlsLayer{}), "TLS");
    EXPECT_EQ(over_tcp(HttpLayer{"::1", 80, proxy::UsernamePasswordCredential{"u", "secret"}}), "HTTP proxy to [::1]:80");
    EXPECT_EQ(over_tcp(WebSocketLayer{.host = "h:443", .path = "/?token=secret"}), "WebSocket with h:443");
}

TEST(Errors, ProxyRefusalNamesTheProxyLayer)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::NoCredential{}});

    asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        tcp::socket socket{io};
        co_await acceptor.async_accept(socket, asio::use_awaitable);
        std::array<char, 3> greeting{};
        co_await asio::async_read(socket, asio::buffer(greeting), asio::use_awaitable);
        co_await asio::async_write(socket, asio::buffer("\x05\xff", 2), asio::use_awaitable);
    }, asio::detached);
    auto result = asio::co_spawn(io, conn->connect(std::move(settings)), asio::use_future);
    io.run();

    try
    {
        static_cast<void>(result.get());
        FAIL() << "connect should fail when the proxy refuses";
    }
    catch (boost::system::system_error const& error)
    {
        EXPECT_EQ(error.code(), socks::SocksErrc::NoAcceptableMethods);
        EXPECT_STREQ(error.what(), "SOCKS5 proxy to irc.example:6667: server rejected authentication methods");
    }
}

TEST(Connection, RefusedConnectReportsError)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto settings = settings_for(acceptor);
    auto const port = acceptor.local_endpoint().port();
    boost::system::error_code close_error;
    acceptor.close(close_error);
    ASSERT_FALSE(close_error);

    auto conn = connection::create(io);
    auto result = asio::co_spawn(io, conn->connect(std::move(settings)), asio::use_future);
    io.run();

    try
    {
        static_cast<void>(result.get());
        FAIL() << "connect should fail when no server is listening";
    }
    catch (boost::system::system_error const& error)
    {
        EXPECT_EQ(error.code(), asio::error::connection_refused);
        EXPECT_EQ(error.what(), "connecting to 127.0.0.1:" + std::to_string(port) + ": connection refused");
    }
}

TEST(Connection, ClosingCancelsPendingRead)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    tcp::socket peer{io};
    boost::system::error_code accept_error;
    acceptor.async_accept(peer, [&accept_error](boost::system::error_code const error) {
        accept_error = error;
    });

    auto conn = connection::create(io);
    auto result = asio::co_spawn(
        io,
        connect_then_close_during_read(io, conn, settings_for(acceptor)),
        asio::use_future
    );
    io.run();

    ASSERT_FALSE(accept_error);
    EXPECT_EQ(result.get(), asio::error::operation_aborted);
}

namespace ws = boost::beast::websocket;
namespace http = boost::beast::http;

/// What a WebSocket server saw of the client
struct WsSeen
{
    std::string host;
    std::string target;
    std::string origin;
    std::string protocols;
    std::vector<std::string> messages;
    bool binary = false;
};

/// Accepts one WebSocket, choosing `subprotocol` ("" sends none), pings,
/// reads `expected` messages, sends `replies` in the message type chosen,
/// then closes with `close`
auto websocket_server(
    tcp::acceptor& acceptor,
    std::string subprotocol,
    std::size_t const expected,
    std::vector<std::string> replies,
    ws::close_reason const close = ws::close_code::normal
) -> asio::awaitable<WsSeen>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);

    boost::beast::flat_buffer buffer;
    http::request<http::empty_body> request;
    co_await http::async_read(socket, buffer, request, asio::use_awaitable);

    WsSeen seen{
        .host = std::string{request[http::field::host]},
        .target = std::string{request.target()},
        .origin = std::string{request[http::field::origin]},
        .protocols = std::string{request[http::field::sec_websocket_protocol]},
    };

    ws::stream<tcp::socket> stream{std::move(socket)};
    stream.set_option(ws::stream_base::decorator([subprotocol](ws::response_type& response) {
        if (not subprotocol.empty())
        {
            response.set(http::field::sec_websocket_protocol, subprotocol);
        }
    }));
    co_await stream.async_accept(request, asio::use_awaitable);

    // Answered by the client's read while its writes are under way
    co_await stream.async_ping({}, asio::use_awaitable);

    for (std::size_t i = 0; i < expected; i++)
    {
        boost::beast::flat_buffer message;
        co_await stream.async_read(message, asio::use_awaitable);
        seen.messages.push_back(boost::beast::buffers_to_string(message.data()));
        seen.binary = stream.got_binary();
    }

    stream.binary(subprotocol == "binary.ircv3.net");
    for (auto const& reply : replies)
    {
        co_await stream.async_write(asio::buffer(reply), asio::use_awaitable);
    }
    co_await stream.async_close(close, asio::use_awaitable);
    co_return seen;
}

auto websocket_settings(tcp::acceptor const& acceptor, WebSocketLayer layer) -> Settings
{
    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(std::move(layer));
    return settings;
}

/// What the client got: the WebSocket layer's subprotocol, every byte read, the
/// error that ended reading, and the stream's account of why
struct WsGot
{
    std::string subprotocol;
    std::string received;
    boost::system::error_code end;
    std::string close_reason;
};

/// Run until every operation finishes, or report a hang
auto run_briefly(asio::io_context& io) -> bool
{
    io.run_for(std::chrono::seconds{10});
    return io.stopped();
}

/// Connects, writes `lines` one write at a time, and reads three bytes at a
/// time until the stream ends
auto websocket_client(
    std::shared_ptr<connection> const conn,
    Settings settings,
    std::vector<std::string> const lines
) -> asio::awaitable<WsGot>
{
    WsGot got;
    co_await conn->connect(std::move(settings), [&](std::string const&, LayerInfo const* const info) {
        if (info && info->type == "websocket")
        {
            got.subprotocol = info->subprotocol;
        }
    });
    for (auto const& line : lines)
    {
        conn->write(line);
    }

    for (;;)
    {
        std::array<char, 3> chunk{};
        auto const [error, n] = co_await conn->get_stream().async_read_some(
            asio::buffer(chunk), asio::as_tuple(asio::use_awaitable));
        got.received.append(chunk.data(), n);
        if (error)
        {
            got.end = error;
            got.close_reason = conn->get_stream().close_reason();
            break;
        }
    }
    co_return got;
}

TEST(WebSocket, SendsLinesAsMessagesAndReadsMessagesAsLines)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(
        io,
        websocket_server(acceptor, "binary.ircv3.net", 5, {":s 001 n :welcome", "PONG \xff"}),
        asio::use_future
    );
    // Written before the connection is up, then as one line in two pieces,
    // with an empty line that isn't sent, then two lines ended by CR
    conn->write("NICK n\r\nUSER u 0 * :U\r\n");
    auto client_result = asio::co_spawn(
        io,
        websocket_client(conn,
            websocket_settings(acceptor, {.host = "irc.example:443", .path = "/irc", .origin = "https://irc.example"}),
            {"\r\nPI", "NG\n", "JOIN #a\rJOIN #b\r\n"}),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    auto const got = client_result.get();
    auto const seen = server_result.get();
    EXPECT_EQ(got.subprotocol, "binary.ircv3.net");
    EXPECT_EQ(got.received, ":s 001 n :welcome\nPONG \xff\n");
    EXPECT_EQ(got.end, ws::error::closed);
    EXPECT_EQ(got.close_reason, "WebSocket closed by the server with code 1000");
    EXPECT_EQ(seen.host, "irc.example:443");
    EXPECT_EQ(seen.target, "/irc");
    EXPECT_EQ(seen.origin, "https://irc.example");
    EXPECT_EQ(seen.protocols, "binary.ircv3.net, text.ircv3.net");
    EXPECT_EQ(seen.messages, (std::vector<std::string>{"NICK n", "USER u 0 * :U", "PING", "JOIN #a", "JOIN #b"}));
    EXPECT_TRUE(seen.binary);
}

TEST(WebSocket, TextSubprotocolSendsTextMessages)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(
        io, websocket_server(acceptor, "text.ircv3.net", 1, {"PONG"}), asio::use_future);
    auto client_result = asio::co_spawn(
        io,
        websocket_client(conn, websocket_settings(acceptor, {.host = "h", .path = "/"}), {"PING\r\n"}),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    auto const got = client_result.get();
    auto const seen = server_result.get();
    EXPECT_EQ(got.subprotocol, "text.ircv3.net");
    EXPECT_EQ(got.received, "PONG\n");
    EXPECT_EQ(seen.origin, "");
    EXPECT_EQ(seen.messages, (std::vector<std::string>{"PING"}));
    EXPECT_FALSE(seen.binary);
}

/// Connects, expecting failure, then closes so the server sees the end.
/// Returns the failure's message.
auto connect_expecting_failure(
    std::shared_ptr<connection> const conn,
    Settings settings
) -> asio::awaitable<std::string>
{
    std::string message = "connected";
    try
    {
        co_await conn->connect(std::move(settings));
    }
    catch (std::exception const& error)
    {
        message = error.what();
    }
    conn->close();
    co_return message;
}

#ifndef SNOWCONE_HAVE_KERNEL_SCTP
// Where SCTP isn't built, asking for it fails, saying so
TEST(Errors, SctpWithoutSupportSaysWhere)
{
    asio::io_context io;
    auto conn = connection::create(io);
    auto result = asio::co_spawn(
        io,
        connect_expecting_failure(conn, {.base = SctpLayer{"127.0.0.1", 6667}, .layers = {}}),
        asio::use_future
    );
    io.run();
    EXPECT_EQ(result.get(), "connecting to 127.0.0.1:6667 over SCTP: SCTP is supported only on Linux");
}
#endif

TEST(WebSocket, TextModeSendsInvalidUtf8AsReplacementCharacters)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    // The server's read fails on a text message that isn't UTF-8
    auto server_result = asio::co_spawn(io, websocket_server(acceptor, "text.ircv3.net", 1, {}), asio::use_future);
    auto client_result = asio::co_spawn(
        io,
        websocket_client(conn, websocket_settings(acceptor, {.host = "h", .path = "/"}),
            // valid é and €; a stray byte, a cut-short sequence, an overlong
            // form, a surrogate, and a code point past U+10FFFF
            {"caf\xc3\xa9 \xe2\x82\xac \xff \xe2\x82 \xc0\x80 \xed\xa0\x80 \xf4\x90\x80\x80\r\n"}),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    static_cast<void>(client_result.get());
    auto const r = std::string{"\xef\xbf\xbd"};
    EXPECT_EQ(server_result.get().messages, (std::vector<std::string>{
        "caf\xc3\xa9 \xe2\x82\xac " + r + " " + r + r + " " + r + r + " " + r + r + r + " " + r + r + r + r}));
}

TEST(WebSocket, NoSubprotocolFailsTheConnection)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    // The server's close fails when the client hangs up instead of replying
    asio::co_spawn(io, websocket_server(acceptor, "", 0, {}), asio::detached);
    auto client_result = asio::co_spawn(
        io,
        connect_expecting_failure(conn, websocket_settings(acceptor, {.host = "h", .path = "/"})),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    EXPECT_EQ(client_result.get(), "WebSocket with h: server chose no IRC subprotocol");
}

TEST(WebSocket, UnrequestedSubprotocolFailsTheConnection)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    asio::co_spawn(io, websocket_server(acceptor, "chat", 0, {}), asio::detached);
    auto client_result = asio::co_spawn(
        io,
        connect_expecting_failure(conn, websocket_settings(acceptor, {.host = "h", .path = "/"})),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    EXPECT_EQ(client_result.get(), "WebSocket with h: server chose unrequested subprotocol chat");
}

TEST(WebSocket, ClosingCancelsPendingRead)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    // The server's read fails when the client hangs up
    asio::co_spawn(io, websocket_server(acceptor, "binary.ircv3.net", 1, {}), asio::detached);
    auto result = asio::co_spawn(
        io,
        connect_then_close_during_read(io, conn, websocket_settings(acceptor, {.host = "h", .path = "/"})),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    // Beast may reach the socket only after the close, which gives EBADF
    // rather than a canceled read
    auto const error = result.get();
    EXPECT_TRUE(error == asio::error::operation_aborted || error == asio::error::bad_descriptor) << error.message();
}

TEST(WebSocket, ServerCloseReasonIsReported)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(
        io,
        websocket_server(acceptor, "binary.ircv3.net", 0, {}, {ws::close_code::policy_error, "go away"}),
        asio::use_future
    );
    auto client_result = asio::co_spawn(
        io,
        websocket_client(conn, websocket_settings(acceptor, {.host = "h", .path = "/"}), {}),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    auto const got = client_result.get();
    static_cast<void>(server_result.get()); // rethrows if the server failed
    EXPECT_EQ(got.end, ws::error::closed);
    EXPECT_EQ(got.close_reason, "WebSocket closed by the server with code 1008 (go away)");
}

/// Reads the upgrade request, runs `then`, and waits for the client to go
auto upgrade_request_then(tcp::acceptor& acceptor, std::function<void(tcp::socket&)> then) -> asio::awaitable<void>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);
    std::string request;
    co_await asio::async_read_until(socket, asio::dynamic_buffer(request), "\r\n\r\n", asio::use_awaitable);
    then(socket);
    std::array<char, 1> byte{};
    static_cast<void>(co_await socket.async_read_some(asio::buffer(byte), asio::as_tuple(asio::use_awaitable)));
}

TEST(WebSocket, HangupDuringHandshakeHasNoHttpStatus)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    asio::co_spawn(
        io, upgrade_request_then(acceptor, [](tcp::socket& socket) { socket.close(); }), asio::detached);
    auto client_result = asio::co_spawn(
        io,
        connect_expecting_failure(conn, websocket_settings(acceptor, {.host = "h", .path = "/"})),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    auto const message = client_result.get();
    EXPECT_NE(message, "connected");
    EXPECT_EQ(message.find("HTTP "), std::string::npos) << message;
}

TEST(WebSocket, ClosingDuringHandshakeAbortsConnect)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    asio::co_spawn(
        io, upgrade_request_then(acceptor, [conn](tcp::socket&) { conn->close(); }), asio::detached);
    auto client_result = asio::co_spawn(
        io,
        connect_expecting_failure(conn, websocket_settings(acceptor, {.host = "h", .path = "/"})),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    auto const message = client_result.get();
    EXPECT_NE(message, "connected");
    EXPECT_EQ(message.find("HTTP "), std::string::npos) << message;
}

TEST(WebSocket, OfferingNoSubprotocolUsesText)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(io, websocket_server(acceptor, "", 1, {"PONG"}), asio::use_future);
    auto client_result = asio::co_spawn(
        io,
        websocket_client(conn, websocket_settings(acceptor, {.host = "h", .path = "/", .subprotocols = {}}), {"PING\r\n"}),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    auto const got = client_result.get();
    auto const seen = server_result.get();
    EXPECT_EQ(got.subprotocol, "");
    EXPECT_EQ(got.received, "PONG\n");
    EXPECT_EQ(seen.protocols, "");
    EXPECT_EQ(seen.messages, (std::vector<std::string>{"PING"}));
    EXPECT_FALSE(seen.binary);
}

TEST(WebSocket, OffersOnlyTheGivenSubprotocols)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(io, websocket_server(acceptor, "text.ircv3.net", 0, {}), asio::use_future);
    auto client_result = asio::co_spawn(
        io,
        websocket_client(conn,
            websocket_settings(acceptor, {.host = "h", .path = "/", .subprotocols = {"text.ircv3.net"}}), {}),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    EXPECT_EQ(client_result.get().subprotocol, "text.ircv3.net");
    EXPECT_EQ(server_result.get().protocols, "text.ircv3.net");
}

TEST(WebSocket, SubprotocolNotOfferedFailsTheConnection)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    asio::co_spawn(io, websocket_server(acceptor, "binary.ircv3.net", 0, {}), asio::detached);
    auto client_result = asio::co_spawn(
        io,
        connect_expecting_failure(conn,
            websocket_settings(acceptor, {.host = "h", .path = "/", .subprotocols = {"text.ircv3.net"}})),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    EXPECT_EQ(client_result.get(), "WebSocket with h: server chose unrequested subprotocol binary.ircv3.net");
}

auto refusing_http_server(tcp::acceptor& acceptor) -> asio::awaitable<void>
{
    tcp::socket socket{co_await asio::this_coro::executor};
    co_await acceptor.async_accept(socket, asio::use_awaitable);
    std::string request;
    co_await asio::async_read_until(socket, asio::dynamic_buffer(request), "\r\n\r\n", asio::use_awaitable);
    std::string const response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n";
    co_await asio::async_write(socket, asio::buffer(response), asio::use_awaitable);
}

TEST(WebSocket, RefusalReportsHttpStatus)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    auto server_result = asio::co_spawn(io, refusing_http_server(acceptor), asio::use_future);
    auto client_result = asio::co_spawn(
        io,
        connect_expecting_failure(conn, websocket_settings(acceptor, {.host = "h", .path = "/"})),
        asio::use_future
    );
    ASSERT_TRUE(run_briefly(io)) << "timed out";

    auto const message = client_result.get();
    EXPECT_EQ(message, "WebSocket with h: HTTP 404");
    server_result.get();
}

auto happy_connect(
    tcp::socket& socket,
    std::string host,
    unsigned short const port
) -> asio::awaitable<tcp::endpoint>
{
    co_return co_await happy_eyeballs::async_connect(
        socket,
        std::move(host),
        std::to_string(port)
    );
}

template <typename Future>
auto result_code(Future& future) -> boost::system::error_code
{
    try
    {
        static_cast<void>(future.get());
        return {};
    }
    catch (boost::system::system_error const& error)
    {
        return error.code();
    }
}

auto is_cloexec(int const fd) -> bool
{
    auto const flags = ::fcntl(fd, F_GETFD);
    return flags != -1 && (flags & FD_CLOEXEC) != 0;
}

auto connect_noting_close(
    std::shared_ptr<connection> conn,
    Settings settings,
    bool const& closed,
    bool& returned_after_close
) -> asio::awaitable<void>
{
    try
    {
        co_await conn->connect(std::move(settings));
        returned_after_close = closed;
    }
    catch (boost::system::system_error const&)
    {
        // aborted or failed: acceptable outcomes after close()
    }
}

// TLS: a test CA is made trusted through SSL_CERT_FILE, which the client's
// set_default_verify_paths honors

using PkeyPtr = std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)>;
using X509Ptr = std::unique_ptr<X509, decltype(&X509_free)>;

auto make_key() -> PkeyPtr
{
    return PkeyPtr{EVP_EC_gen("P-256"), EVP_PKEY_free};
}

auto add_extension(X509* const cert, X509* const issuer, int const nid, char const* const value) -> void
{
    X509V3_CTX ctx;
    X509V3_set_ctx_nodb(&ctx);
    X509V3_set_ctx(&ctx, issuer, cert, nullptr, nullptr, 0);
    auto const ext = X509V3_EXT_conf_nid(nullptr, &ctx, nid, value);
    ASSERT_NE(ext, nullptr);
    X509_add_ext(cert, ext, -1);
    X509_EXTENSION_free(ext);
}

/// A certificate for `key`, signed by issuer (self-signed when null)
auto make_cert(EVP_PKEY* const key, char const* const cn, char const* const san, X509* issuer, EVP_PKEY* issuer_key) -> X509Ptr
{
    X509Ptr cert{X509_new(), X509_free};
    X509_set_version(cert.get(), X509_VERSION_3);
    ASN1_INTEGER_set(X509_get_serialNumber(cert.get()), 1);
    X509_gmtime_adj(X509_getm_notBefore(cert.get()), -60);
    X509_gmtime_adj(X509_getm_notAfter(cert.get()), 3600);
    X509_set_pubkey(cert.get(), key);
    auto const name = X509_NAME_new();
    X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, reinterpret_cast<unsigned char const*>(cn), -1, -1, 0);
    X509_set_subject_name(cert.get(), name);
    X509_NAME_free(name);
    if (not issuer)
    {
        issuer = cert.get();
        issuer_key = key;
    }
    X509_set_issuer_name(cert.get(), X509_get_subject_name(issuer));
    add_extension(cert.get(), issuer, NID_basic_constraints, san ? "critical,CA:FALSE" : "critical,CA:TRUE");
    if (san)
    {
        add_extension(cert.get(), issuer, NID_subject_alt_name, san);
    }
    X509_sign(cert.get(), issuer_key, EVP_sha256());
    return cert;
}

struct TlsFixture
{
    PkeyPtr ca_key = make_key();
    X509Ptr ca = make_cert(ca_key.get(), "snowcone test CA", nullptr, nullptr, nullptr);
    PkeyPtr server_key = make_key();
    X509Ptr server = make_cert(server_key.get(), "irc.example",
        "DNS:irc.example,IP:127.0.0.1,IP:::1", ca.get(), ca_key.get());
    PkeyPtr rogue_key = make_key();
    X509Ptr rogue = make_cert(rogue_key.get(), "irc.example", "DNS:irc.example", nullptr, nullptr);

    TlsFixture()
    {
        char path[] = "/tmp/snowcone-test-ca-XXXXXX";
        auto const fd = mkstemp(path);
        auto const file = fdopen(fd, "w");
        PEM_write_X509(file, ca.get());
        std::fclose(file);
        ca_path = path;
        setenv("SSL_CERT_FILE", path, 1);
    }

    ~TlsFixture()
    {
        unlink(ca_path.c_str());
    }

    std::string ca_path;
};

auto tls_fixture() -> TlsFixture&
{
    static TlsFixture fixture;
    return fixture;
}

/// The certificate DER encoded
auto der_of(X509* const cert) -> std::string
{
    unsigned char* der = nullptr;
    auto const len = i2d_X509(cert, &der);
    std::string result(reinterpret_cast<char const*>(der), static_cast<std::size_t>(len));
    OPENSSL_free(der);
    return result;
}

struct TlsOutcome
{
    std::string client; // "connected", or "error: " and the message
    LayerInfo info; // of the TLS layer
    std::optional<std::string> server_sni;
    std::optional<std::string> server_alpn; // the encoded list the client offered
    std::string server_version; // what the server negotiated
    std::string server_cipher;
    std::string server_group;
    std::string server_signature;
    std::string client_signature; // as the server saw it
};

using ConfigureServer = std::function<void(SSL_CTX*)>;

/// Ask for a client certificate, and take any
auto ask_client_cert(SSL_CTX* const ctx) -> void
{
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, [](int, X509_STORE_CTX*) { return 1; });
}

/// Serve one TLS handshake with cert and key, configured further by
/// configure, then connect to it with tls
auto tls_connect(X509* const cert, EVP_PKEY* const key, TlsLayer tls, ConfigureServer const& configure = {}) -> TlsOutcome
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);

    asio::ssl::context server_ctx{asio::ssl::context::tls_server};
    SSL_CTX_use_certificate(server_ctx.native_handle(), cert);
    SSL_CTX_use_PrivateKey(server_ctx.native_handle(), key);
    if (configure)
    {
        configure(server_ctx.native_handle());
    }

    TlsOutcome outcome;

    // Only called when the client sends ALPN; selects nothing
    SSL_CTX_set_alpn_select_cb(
        server_ctx.native_handle(),
        [](SSL*, unsigned char const**, unsigned char*, unsigned char const* const in, unsigned int const inlen, void* const arg) -> int {
            static_cast<TlsOutcome*>(arg)->server_alpn.emplace(reinterpret_cast<char const*>(in), inlen);
            return SSL_TLSEXT_ERR_NOACK;
        },
        &outcome);

    asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        asio::ssl::stream<tcp::socket> stream{co_await asio::this_coro::executor, server_ctx};
        co_await acceptor.async_accept(stream.next_layer(), asio::use_awaitable);
        boost::system::error_code ignored;
        co_await stream.async_handshake(stream.server, asio::redirect_error(asio::use_awaitable, ignored));
        auto const ssl = stream.native_handle();
        if (auto const sni = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name))
        {
            outcome.server_sni = sni;
        }
        if (not ignored)
        {
            outcome.server_version = SSL_get_version(ssl);
            outcome.server_cipher = SSL_CIPHER_standard_name(SSL_get_current_cipher(ssl));
            if (auto const id = SSL_get_negotiated_group(ssl))
            {
                outcome.server_group = SSL_group_to_name(ssl, id);
            }
#ifdef SSL_get0_signature_name
            char const* signature = nullptr;
            if (SSL_get0_signature_name(ssl, &signature) && signature)
            {
                outcome.server_signature = signature;
            }
            signature = nullptr;
            if (SSL_get0_peer_signature_name(ssl, &signature) && signature)
            {
                outcome.client_signature = signature;
            }
#endif
        }
    }, asio::detached);

    auto settings = settings_for(acceptor);
    settings.layers.push_back(std::move(tls));
    asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        try
        {
            co_await conn->connect(std::move(settings), [&](std::string const&, LayerInfo const* const info) {
                if (info)
                {
                    outcome.info = *info;
                }
            });
            outcome.client = "connected";
        }
        catch (std::exception const& e)
        {
            outcome.client = std::string{"error: "} + e.what();
        }
        conn->close();
    }, asio::detached);

    io.run();
    return outcome;
}

auto tls_connect(TlsLayer tls, ConfigureServer const& configure = {}) -> TlsOutcome
{
    auto& f = tls_fixture();
    return tls_connect(f.server.get(), f.server_key.get(), std::move(tls), configure);
}

/// A TLS 1.2 server with an RSA key, offering only cipher
auto tls12_rsa_connect(char const* const cipher) -> TlsOutcome
{
    auto& f = tls_fixture();
    static PkeyPtr const key{EVP_RSA_gen(2048), EVP_PKEY_free};
    static X509Ptr const cert = make_cert(key.get(), "irc.example", "DNS:irc.example", f.ca.get(), f.ca_key.get());
    return tls_connect(cert.get(), key.get(), {.verify = "irc.example", .sni = ""}, [cipher](SSL_CTX* const ctx) {
        SSL_CTX_set_max_proto_version(ctx, TLS1_2_VERSION);
        SSL_CTX_set_cipher_list(ctx, cipher);
        SSL_CTX_set_dh_auto(ctx, 1);
    });
}

TEST(Tls, VerifiesHostname)
{
    auto const outcome = tls_connect({.verify = "irc.example", .sni = "irc.example"});
    EXPECT_FALSE(outcome.client.starts_with("error")) << outcome.client;
    EXPECT_EQ(outcome.server_sni, "irc.example");
}

TEST(Tls, ReportsTheServerCertificateInDer)
{
    auto const outcome = tls_connect({.verify = "irc.example", .sni = ""});
    EXPECT_EQ(outcome.info.layer, 1u);
    EXPECT_EQ(outcome.info.type, "tls");
    EXPECT_EQ(outcome.info.server_cert, der_of(tls_fixture().server.get()));
    EXPECT_EQ(outcome.info.client_cert, "");
}

TEST(Tls, ReportsTheNegotiatedAlgorithms)
{
    auto const outcome = tls_connect({.verify = "irc.example", .sni = ""});
    ASSERT_EQ(outcome.client, "connected");
    EXPECT_EQ(outcome.info.tls_version, "TLSv1.3");
    EXPECT_EQ(outcome.info.tls_version, outcome.server_version);
    EXPECT_FALSE(outcome.info.cipher.empty());
    EXPECT_EQ(outcome.info.cipher, outcome.server_cipher);
    EXPECT_FALSE(outcome.info.group.empty());
    EXPECT_EQ(outcome.info.group, outcome.server_group);
#ifdef SSL_get0_peer_signature_name
    // the fixture's key is P-256
    EXPECT_EQ(outcome.info.server_signature, "ecdsa_secp256r1_sha256");
    EXPECT_EQ(outcome.info.server_signature, outcome.server_signature);
#else
    EXPECT_EQ(outcome.info.server_signature, "");
#endif
    EXPECT_EQ(outcome.info.client_signature, "") << "no client certificate";
}

TEST(Tls, ReportsTheServersKeyShareForFiniteFieldDhe)
{
    auto const outcome = tls12_rsa_connect("DHE-RSA-AES128-GCM-SHA256");
    ASSERT_EQ(outcome.client, "connected");
    EXPECT_EQ(outcome.info.tls_version, "TLSv1.2");
    EXPECT_EQ(outcome.info.cipher, "TLS_DHE_RSA_WITH_AES_128_GCM_SHA256");
    // the client is sent only the prime, but it's a well-known one: which
    // depends on the server's OpenSSL (RFC 7919's in 4.1, RFC 3526's in 3.5)
    EXPECT_TRUE(outcome.info.group == "ffdhe2048" || outcome.info.group == "modp_2048") << outcome.info.group;
}

TEST(Tls, ReportsNoGroupOrSignatureForRsaKeyTransport)
{
    auto const outcome = tls12_rsa_connect("AES128-GCM-SHA256");
    ASSERT_EQ(outcome.client, "connected");
    EXPECT_EQ(outcome.info.cipher, "TLS_RSA_WITH_AES_128_GCM_SHA256");
    EXPECT_EQ(outcome.info.group, "");
    EXPECT_EQ(outcome.info.server_signature, "");
}

TEST(Tls, ReportsTheClientCertificateInDer)
{
    auto const key = make_key();
    auto const cert = make_cert(key.get(), "snowcone client", nullptr, nullptr, nullptr);
    auto const outcome = tls_connect({
        .client_cert = decltype(TlsLayer::client_cert){cert.get()},
        .client_key = decltype(TlsLayer::client_key){key.get()},
        .verify = "irc.example",
    });
    EXPECT_FALSE(outcome.client.starts_with("error")) << outcome.client;
    EXPECT_EQ(outcome.info.client_cert, der_of(cert.get()));
    EXPECT_EQ(outcome.info.client_signature, "") << "the server didn't ask for it";
}

TEST(Tls, ReportsTheClientSignatureWhenAsked)
{
    auto const key = make_key();
    auto const cert = make_cert(key.get(), "snowcone client", nullptr, nullptr, nullptr);
    auto const outcome = tls_connect({
        .client_cert = decltype(TlsLayer::client_cert){cert.get()},
        .client_key = decltype(TlsLayer::client_key){key.get()},
        .verify = "irc.example",
    }, ask_client_cert);
    ASSERT_EQ(outcome.client, "connected");
#ifdef SSL_get0_signature_name
    // the key is P-256
    EXPECT_EQ(outcome.info.client_signature, "ecdsa_secp256r1_sha256");
    EXPECT_EQ(outcome.info.client_signature, outcome.client_signature);
#else
    EXPECT_EQ(outcome.info.client_signature, "");
#endif
}

TEST(Tls, FailureWithoutACodeNamesTheLayer)
{
    auto const outcome = tls_connect({.verify = "", .sni = std::string(256, 'a')});
    EXPECT_TRUE(outcome.client.ends_with(": could not set the server name")) << outcome.client;
    EXPECT_TRUE(outcome.client.starts_with("error: TLS with aaa")) << outcome.client;
}

TEST(Tls, ClosingOnceEstablishedSendsNothingToTheNextLayer)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto conn = connection::create(io);
    auto& f = tls_fixture();

    asio::ssl::context server_ctx{asio::ssl::context::tls_server};
    SSL_CTX_use_certificate(server_ctx.native_handle(), f.server.get());
    SSL_CTX_use_PrivateKey(server_ctx.native_handle(), f.server_key.get());

    bool handshook = false;
    std::size_t received = 0;
    asio::co_spawn(io, [&]() -> asio::awaitable<void> {
        asio::ssl::stream<tcp::socket> stream{co_await asio::this_coro::executor, server_ctx};
        co_await acceptor.async_accept(stream.next_layer(), asio::use_awaitable);
        co_await stream.async_handshake(stream.server, asio::use_awaitable);
        handshook = true;
        std::array<char, 64> buffer{};
        auto const [error, n] = co_await stream.async_read_some(
            asio::buffer(buffer), asio::as_tuple(asio::use_awaitable));
        received = n;
    }, asio::detached);

    auto settings = settings_for(acceptor);
    settings.layers.emplace_back(TlsLayer{.verify = "irc.example", .sni = ""});
    settings.layers.emplace_back(Socks5Layer{"irc.example", 6667, proxy::UsernamePasswordCredential{"u", "secret"}});
    auto result = asio::co_spawn(
        io,
        conn->connect(std::move(settings), [&](std::string const&, LayerInfo const* const info) {
            if (info && info->type == "tls")
            {
                conn->close();
            }
        }),
        asio::use_future
    );
    io.run_for(std::chrono::seconds{10});
    ASSERT_TRUE(io.stopped()) << "timed out";

    try
    {
        result.get();
        FAIL() << "connect should fail after close";
    }
    catch (boost::system::system_error const& error)
    {
        EXPECT_EQ(error.code(), asio::error::operation_aborted);
    }
    EXPECT_TRUE(handshook);
    EXPECT_EQ(received, 0u);
}

TEST(Tls, ReportsHostnameMismatch)
{
    auto const outcome = tls_connect({.verify = "other.example", .sni = ""});
    EXPECT_NE(outcome.client.find("hostname mismatch"), std::string::npos) << outcome.client;
}

TEST(Tls, VerifiesIpAddresses)
{
    EXPECT_FALSE(tls_connect({.verify = "127.0.0.1", .sni = ""}).client.starts_with("error"));
    auto const outcome = tls_connect({.verify = "192.0.2.1", .sni = ""});
    EXPECT_NE(outcome.client.find("IP address mismatch"), std::string::npos) << outcome.client;
}

TEST(Tls, VerifiesScopedIpv6LiteralByAddress)
{
    auto const outcome = tls_connect({.verify = "::1%1", .sni = ""});
    EXPECT_FALSE(outcome.client.starts_with("error")) << outcome.client;
}

TEST(Tls, ReportsUntrustedCertificate)
{
    auto& f = tls_fixture();
    auto const outcome = tls_connect(f.rogue.get(), f.rogue_key.get(), {.verify = "irc.example", .sni = ""});
    EXPECT_TRUE(outcome.client.starts_with("error: TLS with irc.example: self-signed") ||
                outcome.client.starts_with("error: TLS with irc.example: self signed")) << outcome.client;
    EXPECT_EQ(outcome.client.find('['), std::string::npos) << outcome.client;
}

TEST(Tls, EmptyVerifyAcceptsAnyCertificate)
{
    auto& f = tls_fixture();
    auto const outcome = tls_connect(f.rogue.get(), f.rogue_key.get(), {.verify = "", .sni = ""});
    EXPECT_FALSE(outcome.client.starts_with("error")) << outcome.client;
}

TEST(Tls, SendsNoServerNameForIpLiteralOrEmpty)
{
    EXPECT_EQ(tls_connect({.verify = "irc.example", .sni = "127.0.0.1"}).server_sni, std::nullopt);
    EXPECT_EQ(tls_connect({.verify = "irc.example", .sni = ""}).server_sni, std::nullopt);
}

TEST(Tls, SendsNoAlpnByDefault)
{
    auto const outcome = tls_connect({.verify = "irc.example", .sni = ""});
    EXPECT_FALSE(outcome.client.starts_with("error")) << outcome.client;
    EXPECT_EQ(outcome.server_alpn, std::nullopt);
}

TEST(Tls, SendsConfiguredAlpnInOrder)
{
    auto const outcome = tls_connect({.verify = "irc.example", .sni = "", .alpn = {"irc", "http/1.1"}});
    EXPECT_FALSE(outcome.client.starts_with("error")) << outcome.client;
    EXPECT_EQ(outcome.server_alpn, std::string{"\x03irc\x08http/1.1"});
}

TEST(OpenCloexec, TcpAndLocalSocketsAreCloseOnExec)
{
    asio::io_context io;
    boost::system::error_code error;

    tcp::socket tcp_socket{io};
    open_cloexec(tcp_socket, tcp::v4(), error);
    ASSERT_FALSE(error);
    ASSERT_TRUE(tcp_socket.is_open());
    EXPECT_TRUE(is_cloexec(tcp_socket.native_handle()));

    asio::local::stream_protocol::socket local_socket{io};
    open_cloexec(local_socket, asio::local::stream_protocol{}, error);
    ASSERT_FALSE(error);
    ASSERT_TRUE(local_socket.is_open());
    EXPECT_TRUE(is_cloexec(local_socket.native_handle()));
}

TEST(HappyEyeballs, ConnectedSocketIsCloseOnExec)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    tcp::socket socket{io};

    auto result = asio::co_spawn(
        io,
        happy_connect(socket, "127.0.0.1", acceptor.local_endpoint().port()),
        asio::use_future
    );
    io.run();
    static_cast<void>(result.get());

    ASSERT_TRUE(socket.is_open());
    EXPECT_TRUE(is_cloexec(socket.native_handle()));
}

// close() may land at any point while connect() is suspended, including after
// the winning TCP attempt has been chosen but before the coroutine resumes.
// In every case connect() must not report success after close() was called.
TEST(Connection, CloseAtAnyPointDuringConnectNeverYieldsLiveConnection)
{
    for (int steps = 0; steps < 40; ++steps)
    {
        asio::io_context io;
        auto acceptor = loopback_acceptor(io);
        auto conn = connection::create(io);
        bool closed = false;
        bool returned_after_close = false;

        asio::co_spawn(
            io,
            connect_noting_close(conn, settings_for(acceptor), closed, returned_after_close),
            asio::detached
        );

        // Let exactly `steps` handlers run, then close between two handlers.
        for (int i = 0; i < steps && io.run_one() != 0; ++i)
        {
        }
        closed = true;
        conn->close();

        io.restart();
        io.run();

        EXPECT_FALSE(returned_after_close) << "connect() succeeded after close() following " << steps << " handlers";
    }
}

TEST(HappyEyeballs, MovesWinningSocketIntoCallersSocket)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    tcp::socket socket{io};

    auto result = asio::co_spawn(
        io,
        happy_connect(socket, "127.0.0.1", acceptor.local_endpoint().port()),
        asio::use_future
    );
    io.run();

    auto const endpoint = result.get();
    EXPECT_EQ(endpoint, acceptor.local_endpoint());
    ASSERT_TRUE(socket.is_open());
    EXPECT_EQ(socket.remote_endpoint(), endpoint);
}

// setup sees each attempt's socket open, before it connects; an error from
// it fails the attempt, and with no other address, the connect
TEST(HappyEyeballs, SetupPreparesEachAttemptAndItsErrorFailsIt)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto const service = std::to_string(acceptor.local_endpoint().port());

    int calls = 0;
    bool open_before_connect = false;
    tcp::socket socket{io};
    auto result = asio::co_spawn(
        io,
        happy_eyeballs::async_connect(socket, "127.0.0.1", service,
            [&](tcp::socket& attempt, boost::system::error_code&) {
                ++calls;
                boost::system::error_code ec;
                attempt.remote_endpoint(ec);
                open_before_connect = attempt.is_open() && ec;
                attempt.set_option(tcp::no_delay{true});
            }),
        asio::use_future
    );
    io.run();
    EXPECT_EQ(result.get(), acceptor.local_endpoint());
    EXPECT_EQ(calls, 1);
    EXPECT_TRUE(open_before_connect);
    tcp::no_delay nodelay;
    socket.get_option(nodelay);
    EXPECT_TRUE(nodelay.value()) << "the option setup set stays on the winner";

    io.restart();
    tcp::socket refused{io};
    auto failed = asio::co_spawn(
        io,
        happy_eyeballs::async_connect(refused, "127.0.0.1", service,
            [](tcp::socket&, boost::system::error_code& ec) {
                ec = make_error_code(boost::system::errc::permission_denied);
            }),
        asio::use_future
    );
    io.run();
    EXPECT_EQ(result_code(failed), boost::system::errc::permission_denied);
    EXPECT_FALSE(refused.is_open());
}

TEST(HappyEyeballs, ConnectsToIpv6LiteralDespiteIpv4ResolveFailure)
{
    asio::io_context io;
    boost::system::error_code listen_error;
    tcp::acceptor acceptor{io};
    acceptor.open(tcp::v6(), listen_error);
    if (not listen_error)
    {
        acceptor.bind({asio::ip::address_v6::loopback(), 0}, listen_error);
    }
    if (not listen_error)
    {
        acceptor.listen(asio::socket_base::max_listen_connections, listen_error);
    }
    if (listen_error)
    {
        GTEST_SKIP() << "IPv6 loopback unavailable: " << listen_error.message();
    }

    tcp::socket socket{io};
    auto result = asio::co_spawn(
        io,
        happy_connect(socket, "::1", acceptor.local_endpoint().port()),
        asio::use_future
    );
    io.run();

    auto const endpoint = result.get();
    EXPECT_TRUE(endpoint.address().is_v6());
    EXPECT_TRUE(socket.is_open());
}

TEST(HappyEyeballs, ReportsConnectionRefusedOverResolveErrors)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    auto const port = acceptor.local_endpoint().port();
    acceptor.close();

    tcp::socket socket{io};
    auto result = asio::co_spawn(
        io,
        happy_connect(socket, "localhost", port),
        asio::use_future
    );
    io.run();

    EXPECT_EQ(result_code(result), asio::error::connection_refused);
    EXPECT_FALSE(socket.is_open());
}

TEST(HappyEyeballs, ReportsHostNotFoundForUnresolvableName)
{
    asio::io_context io;
    tcp::socket socket{io};
    auto result = asio::co_spawn(
        io,
        happy_connect(socket, "no-such-host.invalid", 6667),
        asio::use_future
    );
    io.run();

    auto const code = result_code(result);
    EXPECT_TRUE(code);
    EXPECT_NE(code, asio::error::operation_aborted);
}

TEST(HappyEyeballs, RejectsAlreadyOpenSocket)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    tcp::socket socket{io, tcp::v4()};

    auto result = asio::co_spawn(
        io,
        happy_connect(socket, "127.0.0.1", acceptor.local_endpoint().port()),
        asio::use_future
    );
    io.run();

    EXPECT_EQ(result_code(result), asio::error::already_open);
}

TEST(HappyEyeballs, CoroutineCancellationBeforeStartAborts)
{
    asio::io_context io;
    auto acceptor = loopback_acceptor(io);
    tcp::socket socket{io};
    asio::cancellation_signal cancellation;

    auto result = asio::co_spawn(
        io,
        happy_connect(socket, "127.0.0.1", acceptor.local_endpoint().port()),
        asio::bind_cancellation_slot(cancellation.slot(), asio::use_future)
    );
    cancellation.emit(asio::cancellation_type::all);
    io.run();

    EXPECT_EQ(result_code(result), asio::error::operation_aborted);
    EXPECT_FALSE(socket.is_open());
}

// A cancellation through the coroutine's own slot may land at any point:
// before resolution, during the attempts or after completion. The connect
// then either succeeds with an open socket or aborts with it closed.
TEST(HappyEyeballs, CancelAtAnyPointCompletesCleanly)
{
    bool saw_abort = false;
    bool saw_success = false;
    for (int steps = 0; steps < 40; ++steps)
    {
        asio::io_context io;
        auto acceptor = loopback_acceptor(io);
        tcp::socket socket{io};
        asio::cancellation_signal cancellation;

        auto result = asio::co_spawn(
            io,
            happy_connect(socket, "localhost", acceptor.local_endpoint().port()),
            asio::bind_cancellation_slot(cancellation.slot(), asio::use_future)
        );

        // Let exactly `steps` handlers run, then cancel between two handlers
        for (int i = 0; i < steps && io.run_one() != 0; ++i)
        {
        }
        cancellation.emit(asio::cancellation_type::terminal);
        io.restart();
        io.run();

        auto const code = result_code(result);
        if (code)
        {
            EXPECT_EQ(code, asio::error::operation_aborted) << "after " << steps << " handlers";
            EXPECT_FALSE(socket.is_open()) << "after " << steps << " handlers";
            saw_abort = true;
        }
        else
        {
            EXPECT_TRUE(socket.is_open()) << "after " << steps << " handlers";
            saw_success = true;
        }
    }
    EXPECT_TRUE(saw_abort);
    EXPECT_TRUE(saw_success);
}

// A read in flight keeps its stream alive when the Stream handle moves on
// to a new one: the old socket still completes the read
TEST(Stream, ReadSurvivesReset)
{
    asio::io_context io;
    Stream stream{io};
    asio::local::stream_protocol::socket peer{io};
    asio::local::connect_pair(stream.reset_local(), peer);

    std::array<char, 8> buffer{};
    std::optional<std::pair<boost::system::error_code, std::size_t>> result;
    stream.async_read_some(asio::buffer(buffer), [&](boost::system::error_code const ec, std::size_t const n) {
        result.emplace(ec, n);
    });

    // Replaces the handle's impl; only the pending read still holds the old one
    static_cast<void>(stream.reset_ip());
    io.poll();
    ASSERT_FALSE(result);

    asio::write(peer, asio::buffer("hi", 2));
    io.run();
    ASSERT_TRUE(result);
    EXPECT_FALSE(result->first);
    EXPECT_EQ(result->second, 2u);
    EXPECT_EQ((std::string_view{buffer.data(), 2}), "hi");
}

} // namespace
