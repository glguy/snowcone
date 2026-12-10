// The HTTP server (client/net/http_server.hpp) without Lua: what the handler
// sees of a request, and how the server holds a response to HTTP's rules.
// Requests are written raw, so the tests see exactly what goes on the wire.

#include "net/http_server.hpp"

#include <gtest/gtest.h>

#include <boost/asio/as_tuple.hpp>
#include <boost/asio/co_spawn.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/asio/read.hpp>
#include <boost/asio/use_awaitable.hpp>
#include <boost/asio/write.hpp>

#include <chrono>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

using namespace std::chrono_literals;
using http_server::Request;
using http_server::Response;
using tcp = boost::asio::ip::tcp;

/// Answers with `answer` and keeps what it saw
struct Recorder final : http_server::Handler
{
    std::function<std::optional<Response>(Request const&)> answer;
    std::vector<std::map<std::string, std::string, std::less<>>> headers;
    std::vector<std::string> bodies;
    std::vector<std::string> reports;

    auto respond(Request const& request) -> std::optional<Response> override
    {
        headers.push_back(request.headers);
        bodies.emplace_back(request.body);
        return answer(request);
    }

    auto report(char const* const what, std::string_view const message) -> void override
    {
        reports.push_back(std::string{what} + ": " + std::string{message});
    }
};

class HttpServer : public testing::Test
{
protected:
    boost::asio::io_context io_context;
    std::shared_ptr<Recorder> handler = std::make_shared<Recorder>();
    std::shared_ptr<http_server::Listener> listener;

    auto SetUp() -> void override
    {
        handler->answer = [](Request const&) { return Response{.status = 200, .body = "ok", .headers = {}}; };
        listener = http_server::listen(io_context, "127.0.0.1", "0", handler);
        run_until([this] { return not listener->endpoints().empty(); });
        ASSERT_FALSE(listener->endpoints().empty()) << testing::PrintToString(handler->reports);
    }

    auto TearDown() -> void override
    {
        listener->close();
    }

    /// Run the event loop until done(), for at most 5 s
    auto run_until(std::function<bool()> const& done) -> void
    {
        auto const deadline = std::chrono::steady_clock::now() + 5s;
        while (not done() && std::chrono::steady_clock::now() < deadline)
        {
            io_context.run_one_for(10ms);
        }
    }

    /// Send the raw request and return everything the server sent until it
    /// closed its side; the request should ask for Connection: close
    auto exchange(std::string const& request) -> std::string
    {
        std::string response;
        bool finished = false;
        auto const endpoint = listener->endpoints().front();
        boost::asio::co_spawn(
            io_context,
            [&]() -> boost::asio::awaitable<void> {
                tcp::socket socket{io_context};
                co_await socket.async_connect(endpoint, boost::asio::use_awaitable);
                co_await boost::asio::async_write(socket, boost::asio::buffer(request), boost::asio::use_awaitable);
                auto [ec, n] = co_await boost::asio::async_read(
                    socket,
                    boost::asio::dynamic_buffer(response),
                    boost::asio::as_tuple(boost::asio::use_awaitable)
                );
                static_cast<void>(ec); // eof ends the response
                static_cast<void>(n);
            },
            [&](std::exception_ptr const e) {
                finished = true;
                if (e)
                {
                    std::rethrow_exception(e);
                }
            }
        );
        run_until([&] { return finished; });
        EXPECT_TRUE(finished) << "no response in time";
        return response;
    }

    /// A GET for target that closes the connection after the response
    static auto get(std::string const& target, std::string const& headers = "") -> std::string
    {
        return "GET " + target + " HTTP/1.1\r\nHost: test\r\n" + headers + "Connection: close\r\n\r\n";
    }
};

/// The status line of a response
auto status_line(std::string const& response) -> std::string
{
    return response.substr(0, response.find("\r\n"));
}

/// The body of a response: what follows the blank line
auto body_of(std::string const& response) -> std::string
{
    auto const end = response.find("\r\n\r\n");
    return end == std::string::npos ? std::string{} : response.substr(end + 4);
}

auto has_header(std::string const& response, std::string const& name) -> bool
{
    auto const head = response.substr(0, response.find("\r\n\r\n"));
    return head.find("\r\n" + name + ":") != std::string::npos;
}

TEST_F(HttpServer, AnswersWithTheHandlersResponse)
{
    handler->answer = [](Request const& request) {
        return Response{
            .status = 201,
            .body = std::string{request.method} + " " + std::string{request.target},
            .headers = {{"X-Answer", "yes"}},
        };
    };
    auto const response = exchange(get("/path?q=1"));
    EXPECT_EQ(status_line(response), "HTTP/1.1 201 Created");
    EXPECT_TRUE(has_header(response, "X-Answer"));
    EXPECT_TRUE(has_header(response, "Content-Length"));
    EXPECT_EQ(body_of(response), "GET /path?q=1");
}

TEST_F(HttpServer, HeaderNamesAreLowerCaseAndRepeatsJoined)
{
    exchange(get("/", "X-Mixed-Case: 1\r\nX-Repeat: a\r\nx-repeat: b\r\nCookie: a=1\r\nCookie: b=2\r\n"));
    ASSERT_EQ(handler->headers.size(), 1u);
    auto const& seen = handler->headers[0];
    EXPECT_EQ(seen.at("x-mixed-case"), "1");
    EXPECT_EQ(seen.at("x-repeat"), "a, b");
    EXPECT_EQ(seen.at("cookie"), "a=1; b=2");
    EXPECT_FALSE(seen.contains("X-Mixed-Case"));
}

TEST_F(HttpServer, TheBodyReachesTheHandler)
{
    exchange("POST / HTTP/1.1\r\nHost: test\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello");
    EXPECT_EQ(handler->bodies, std::vector<std::string>{"hello"});
}

TEST_F(HttpServer, NoResponseIsAPlain500)
{
    handler->answer = [](Request const&) { return std::nullopt; };
    auto const response = exchange(get("/"));
    EXPECT_EQ(status_line(response), "HTTP/1.1 500 Internal Server Error");
    EXPECT_EQ(body_of(response), "internal server error");
    EXPECT_TRUE(handler->reports.empty());
}

TEST_F(HttpServer, AStatusOutOfRangeIsReported)
{
    for (auto const status : {100, 199, 1000})
    {
        handler->answer = [status](Request const&) { return Response{.status = status, .body = {}, .headers = {}}; };
        EXPECT_EQ(status_line(exchange(get("/"))), "HTTP/1.1 500 Internal Server Error") << status;
    }
    EXPECT_EQ(handler->reports, std::vector<std::string>(3, "handler: status must be an integer from 200 to 999"));
}

TEST_F(HttpServer, TheFramingIsTheServers)
{
    for (auto const name : {"Content-Length", "transfer-encoding"})
    {
        handler->answer = [name](Request const&) {
            return Response{.status = 200, .body = "x", .headers = {{name, "99"}}};
        };
        EXPECT_EQ(status_line(exchange(get("/"))), "HTTP/1.1 500 Internal Server Error") << name;
    }
    EXPECT_EQ(handler->reports,
        std::vector<std::string>(2, "handler: headers must not set Content-Length or Transfer-Encoding"));
}

TEST_F(HttpServer, HeaderTextCannotSplitTheResponse)
{
    handler->answer = [](Request const&) {
        return Response{.status = 200, .body = "x", .headers = {{"X-Bad", "a\r\nInjected: 1"}}};
    };
    auto const response = exchange(get("/"));
    EXPECT_EQ(status_line(response), "HTTP/1.1 500 Internal Server Error");
    EXPECT_FALSE(has_header(response, "Injected"));
    EXPECT_EQ(handler->reports,
        std::vector<std::string>{"handler: header names and values must be strings without CR, LF or NUL"});
}

TEST_F(HttpServer, NoContentHasNoBody)
{
    handler->answer = [](Request const&) { return Response{.status = 204, .body = "dropped", .headers = {}}; };
    auto const response = exchange(get("/"));
    EXPECT_EQ(status_line(response), "HTTP/1.1 204 No Content");
    EXPECT_FALSE(has_header(response, "Content-Length"));
    EXPECT_EQ(body_of(response), "");
}

TEST_F(HttpServer, HeadSendsTheLengthWithoutTheBody)
{
    handler->answer = [](Request const&) { return Response{.status = 200, .body = "hello", .headers = {}}; };
    auto const response = exchange("HEAD / HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n");
    EXPECT_EQ(status_line(response), "HTTP/1.1 200 OK");
    EXPECT_NE(response.find("\r\nContent-Length: 5\r\n"), std::string::npos) << response;
    EXPECT_EQ(body_of(response), "");
}

TEST_F(HttpServer, AnExceptionIsReportedAsTheResponse)
{
    handler->answer = [](Request const&) -> std::optional<Response> { throw std::runtime_error{"broken"}; };
    EXPECT_EQ(status_line(exchange(get("/"))), "HTTP/1.1 500 Internal Server Error");
    EXPECT_EQ(handler->reports, std::vector<std::string>{"response: broken"});
}

TEST_F(HttpServer, ABodyOverTheLimitIs413)
{
    auto const response = exchange(
        "POST / HTTP/1.1\r\nHost: test\r\nContent-Length: 26214401\r\nConnection: close\r\n\r\n");
    EXPECT_EQ(status_line(response), "HTTP/1.1 413 Payload Too Large");
    EXPECT_EQ(handler->reports, std::vector<std::string>{"read: body limit exceeded"});
    EXPECT_TRUE(handler->bodies.empty());
}

TEST_F(HttpServer, KeepAliveServesRequestsInTurn)
{
    auto const response = exchange("GET /1 HTTP/1.1\r\nHost: test\r\n\r\n" + get("/2"));
    EXPECT_EQ(handler->bodies.size(), 2u);
    EXPECT_EQ(response.find("HTTP/1.1 200 OK"), 0u);
    EXPECT_NE(response.find("HTTP/1.1 200 OK", 1), std::string::npos) << response;
}

TEST_F(HttpServer, CloseStopsListeningWithoutReporting)
{
    auto const endpoint = listener->endpoints().front();
    listener->close();
    listener->close();
    EXPECT_TRUE(listener->endpoints().empty());
    tcp::socket socket{io_context};
    boost::system::error_code ec;
    socket.connect(endpoint, ec);
    EXPECT_TRUE(ec);
    io_context.poll();
    EXPECT_TRUE(handler->reports.empty());
}

TEST(HttpServerListen, AWildcardHostListensOnEachFamilyAtOnePort)
{
    boost::asio::io_context io_context;

    // A port free on both families: the wildcards need the same one
    unsigned short port;
    {
        tcp::acceptor probe{io_context, tcp::endpoint{tcp::v6(), 0}};
        port = probe.local_endpoint().port();
    }

    auto const handler = std::make_shared<Recorder>();
    auto const listener = http_server::listen(io_context, "", std::to_string(port), handler);
    io_context.run_for(1s);
    EXPECT_TRUE(handler->reports.empty()) << testing::PrintToString(handler->reports);

    bool v4 = false;
    bool v6 = false;
    for (auto const& endpoint : listener->endpoints())
    {
        EXPECT_EQ(endpoint.port(), port);
        (endpoint.address().is_v4() ? v4 : v6) = true;
    }
    EXPECT_TRUE(v4);
    EXPECT_TRUE(v6);
    listener->close();
}

TEST(HttpServerListen, AFailedResolveIsReported)
{
    boost::asio::io_context io_context;
    auto const handler = std::make_shared<Recorder>();
    auto const listener = http_server::listen(io_context, "127.0.0.1", "no-such-service", handler);
    io_context.run_for(5s);
    ASSERT_EQ(handler->reports.size(), 1u);
    EXPECT_EQ(handler->reports[0].substr(0, 9), "resolve: ");
}

} // namespace
