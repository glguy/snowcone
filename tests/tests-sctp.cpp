// net::sctp (client/net/sctp.hpp): the protocol class with Asio's sockets,
// and the options an IRC connection sets. Tests that need the kernel's SCTP
// skip where it has none.

#include "net/cloexec.hpp"
#include "net/happy_eyeballs.hpp"
#include "net/sctp.hpp"

#include <gtest/gtest.h>

#include <boost/asio.hpp>

#include <chrono>
#include <string>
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

/// Open socket as close-on-exec SCTP over IPv4, or skip the test where the
/// kernel has none
#define OPEN_OR_SKIP(socket)                                                   \
    do {                                                                       \
        boost::system::error_code open_error_;                                 \
        open_cloexec((socket), sctp::v4(), open_error_);                       \
        if (no_kernel_sctp(open_error_))                                       \
            GTEST_SKIP() << "no SCTP in this kernel: " << open_error_.message(); \
        ASSERT_FALSE(open_error_) << open_error_.message();                    \
    } while (false)

TEST(Sctp, EndpointFromTcpKeepsAddressPortAndFamily)
{
    auto const v4 = sctp::to_endpoint({asio::ip::make_address("192.0.2.7"), 6697});
    EXPECT_EQ(v4.address(), asio::ip::make_address("192.0.2.7"));
    EXPECT_EQ(v4.port(), 6697);
    EXPECT_EQ(v4.protocol(), sctp::v4());

    auto const v6 = sctp::to_endpoint({asio::ip::make_address("2001:db8::7"), 6697});
    EXPECT_EQ(v6.protocol(), sctp::v6());
    EXPECT_EQ(v6.protocol().family(), AF_INET6);
    EXPECT_EQ(v6.protocol().type(), SOCK_STREAM);
    EXPECT_EQ(v6.protocol().protocol(), IPPROTO_SCTP);
}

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

} // namespace
