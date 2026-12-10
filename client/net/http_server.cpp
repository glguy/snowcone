#include "net/http_server.hpp"

#include <boost/asio/ip/v6_only.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/beast/core.hpp>
#include <boost/beast/http.hpp>
#include <boost/beast/version.hpp>

#include <cstdint>
#include <exception>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace beast = boost::beast;
namespace http = beast::http;
namespace net = boost::asio;
using tcp = net::ip::tcp;
using namespace std::literals;

namespace http_server {
namespace {

using Fields = http::request<http::string_body>;

/// Header text that can't split the response
auto valid_header_text(std::string_view const text) -> bool
{
    return text.find_first_of("\r\n\0"sv) == std::string_view::npos;
}

/// The request as the handler sees it
auto to_request(Fields const& req) -> Request
{
    Request request{
        .method = req.method_string(),
        .target = req.target(),
        .body = req.body(),
        .headers = {},
    };
    for (auto const& field : req)
    {
        std::string name{field.name_string()};
        for (auto& c : name)
        {
            if ('A' <= c && c <= 'Z')
            {
                c = static_cast<char>(c - 'A' + 'a');
            }
        }
        auto const [it, inserted] = request.headers.try_emplace(name, field.value());
        if (not inserted)
        {
            it->second += name == "cookie" ? "; " : ", ";
            it->second += field.value();
        }
    }
    return request;
}

/// A generic 500
auto server_error(Fields const& req) -> http::response<http::string_body>
{
    http::response<http::string_body> res{http::status::internal_server_error, req.version()};
    res.set(http::field::server, BOOST_BEAST_VERSION_STRING);
    res.set(http::field::content_type, "text/plain");
    res.keep_alive(req.keep_alive());
    res.body() = "internal server error";
    res.prepare_payload();
    return res;
}

/// The handler's response, or a 500 when it gave none or broke the rules
/// (reported as "handler")
auto build_response(Handler& handler, Fields const& req) -> http::response<http::string_body>
{
    auto answer = handler.respond(to_request(req));
    if (not answer)
    {
        return server_error(req);
    }

    auto const code = answer->status;
    if (code < 200 || code > 999)
    {
        handler.report("handler", "status must be an integer from 200 to 999");
        return server_error(req);
    }

    http::response<http::string_body> res;
    res.version(req.version());
    res.result(static_cast<unsigned>(code));
    res.set(http::field::server, BOOST_BEAST_VERSION_STRING);
    res.keep_alive(req.keep_alive());

    // 204 and 304 never have content, and 204 has no Content-Length
    // (RFC 9110 §8.6, §15.3.5, §15.4.5), so a body for them is dropped
    if (code != 204 && code != 304)
    {
        res.content_length(answer->body.size());
        res.body() = std::move(answer->body);
    }

    for (auto const& [name, value] : answer->headers)
    {
        if (not valid_header_text(name) || not valid_header_text(value))
        {
            handler.report("handler", "header names and values must be strings without CR, LF or NUL");
            return server_error(req);
        }
        // The framing is ours: another length would desynchronize a reused
        // connection
        if (beast::iequals(name, "content-length") || beast::iequals(name, "transfer-encoding"))
        {
            handler.report("handler", "headers must not set Content-Length or Transfer-Encoding");
            return server_error(req);
        }
        res.set(name, value);
    }
    return res;
}

/// A response to HEAD has the headers a GET would get, Content-Length
/// included, and no body (RFC 9110 §9.3.2)
auto for_method(Fields const& req, http::response<http::string_body>&& res) -> http::message_generator
{
    if (req.method() == http::verb::head)
    {
        return http::response<http::empty_body>{std::move(res.base())};
    }
    return std::move(res);
}

/// The response to a request, a 500 for any exception (reported as
/// "response")
auto handle_request(Handler& handler, Fields const& req) -> http::message_generator
{
    try
    {
        return for_method(req, build_response(handler, req));
    }
    catch (std::exception const& e)
    {
        handler.report("response", e.what());
        return for_method(req, server_error(req));
    }
}

/// GitHub caps webhook payloads at 25 MB; Beast's default limit is 1 MiB.
constexpr std::uint64_t max_body_size = 25 * 1024 * 1024;

/// One accepted connection, serving requests one at a time with keep-alive.
/// Owned by its pending operations; the listener holds only a weak_ptr.
class Session : public std::enable_shared_from_this<Session>
{
    beast::tcp_stream stream_;
    beast::flat_buffer buffer_;
    std::shared_ptr<Handler> handler_;
    std::optional<http::request_parser<http::string_body>> parser_;
    bool closed_ = false; // set by close(); later completions return quietly

public:
    /// @param socket The accepted connection
    /// @param handler Called for each request and error
    Session(tcp::socket&& socket, std::shared_ptr<Handler> handler)
        : stream_{std::move(socket)}
        , handler_{std::move(handler)}
    {
    }

    /// Start reading the first request
    auto run() -> void
    {
        do_read();
    }

    /// Abandon the connection, including any request or response in flight.
    /// This never calls the handler.
    auto close() -> void
    {
        if (not closed_)
        {
            closed_ = true;
            stream_.close();
        }
    }

private:
    /// Read the next request with a fresh parser, allowing 30 s for it
    auto do_read() -> void
    {
        if (closed_)
        {
            return;
        }

        // A fresh parser for each request; limits are per parser
        parser_.emplace();
        parser_->body_limit(max_body_size);
        stream_.expires_after(30s);
        http::async_read(stream_, buffer_, *parser_, beast::bind_front_handler(&Session::on_read, shared_from_this()));
    }

    /// Answer a request, or report a read error (answering a body or header
    /// limit with 413 or 431). A peer's close, or an idle keep-alive timeout,
    /// ends the session without a report.
    auto on_read(beast::error_code const ec, std::size_t) -> void
    {
        if (closed_)
        {
            return;
        }

        // This means they closed the connection
        if (ec == http::error::end_of_stream)
        {
            return do_close();
        }

        // An idle keep-alive connection timing out between requests is normal
        // (proxies hold upstream connections open longer than 30 s)
        if (ec == beast::error::timeout and not parser_->got_some() and buffer_.size() == 0)
        {
            return;
        }

        if (ec)
        {
            handler_->report("read", ec.message());

            // Tell the client why. The rest of the request is unread, so the
            // connection can't be reused.
            if (ec == http::error::body_limit)
            {
                send_response(limit_response(http::status::payload_too_large));
            }
            else if (ec == http::error::header_limit)
            {
                send_response(limit_response(http::status::request_header_fields_too_large));
            }
            return;
        }

        auto msg = handle_request(*handler_, parser_->get());

        // The handler may have closed the listener, and with it this session
        if (not closed_)
        {
            send_response(std::move(msg));
        }
    }

    /// A plain-text error response that closes the connection
    auto limit_response(http::status const status) const -> http::response<http::string_body>
    {
        http::response<http::string_body> res{status, parser_->get().version()};
        res.set(http::field::server, BOOST_BEAST_VERSION_STRING);
        res.set(http::field::content_type, "text/plain");
        res.keep_alive(false);
        res.body() = http::obsolete_reason(status);
        res.prepare_payload();
        return res;
    }

    /// Write a response, allowing 30 s, then continue with on_write
    auto send_response(http::message_generator&& msg) -> void
    {
        auto const keep_alive = msg.keep_alive();

        // Write the response; a slow upload doesn't eat into the write's time
        stream_.expires_after(30s);
        beast::async_write(
            stream_,
            std::move(msg),
            beast::bind_front_handler(&Session::on_write, shared_from_this(), keep_alive)
        );
    }

    /// Read the next request after a keep-alive response; otherwise close
    /// gracefully. A write error is reported and ends the session.
    auto on_write(bool const keep_alive, beast::error_code const ec, std::size_t) -> void
    {
        if (closed_)
        {
            return;
        }

        if (ec)
        {
            return handler_->report("write", ec.message());
        }

        if (!keep_alive)
        {
            // This means we should close the connection, usually because
            // the response indicated the "Connection: close" semantic.
            return do_close();
        }

        do_read();
    }

    /// Shut down the sending side, telling the peer no more responses come
    auto do_close() -> void
    {
        beast::error_code ec;
        stream_.socket().shutdown(tcp::socket::shutdown_send, ec);
    }
};

/// How long to wait before accepting again after an accept error
constexpr auto accept_retry_delay = 1s;

/// Accepts incoming connections and launches the sessions
class TcpListener final : public Listener, public std::enable_shared_from_this<TcpListener>
{
    struct Acceptor
    {
        tcp::acceptor acceptor;
        net::steady_timer retry; // backoff after an accept error

        /// An unopened acceptor and its retry timer, both on executor
        explicit Acceptor(net::io_context::executor_type const& executor)
            : acceptor{executor}
            , retry{executor}
        {
        }
    };

    net::io_context& ioc_;
    std::vector<Acceptor> acceptors_;
    std::vector<std::weak_ptr<Session>> sessions_; // closed along with the listener
    tcp::resolver resolver_;
    std::shared_ptr<Handler> const handler_;
    bool closed_ = false; // set by close(); later completions return quietly

public:
    /// @param ioc The event loop for the acceptors and sessions
    /// @param handler Shared with every session
    TcpListener(net::io_context& ioc, std::shared_ptr<Handler> handler)
        : ioc_{ioc}
        , resolver_{ioc}
        , handler_{std::move(handler)}
    {
    }

    /// Resolve host and service as passive (listening) addresses, then bind
    /// them in on_resolve
    auto run(std::string_view const host, std::string_view const service) -> void
    {
        resolver_.async_resolve(host, service, tcp::resolver::flags::passive,
            beast::bind_front_handler(&TcpListener::on_resolve, shared_from_this())
        );
    }

    auto close() -> void override
    {
        if (closed_)
        {
            return;
        }
        closed_ = true;

        resolver_.cancel();

        for (auto& entry : acceptors_)
        {
            beast::error_code ec;
            entry.acceptor.close(ec);
            entry.retry.cancel();
        }

        for (auto const& weak : sessions_)
        {
            if (auto const session = weak.lock())
            {
                session->close();
            }
        }
        sessions_.clear();
    }

    auto endpoints() const -> std::vector<tcp::endpoint> override
    {
        std::vector<tcp::endpoint> result;
        for (auto const& entry : acceptors_)
        {
            beast::error_code ec;
            auto const endpoint = entry.acceptor.local_endpoint(ec);
            if (not ec)
            {
                result.push_back(endpoint);
            }
        }
        return result;
    }

private:
    /// Open, bind and listen on every resolved address and start accepting.
    /// The first failure is reported and stops binding the addresses after
    /// it; acceptors already listening keep running.
    auto on_resolve(beast::error_code ec, tcp::resolver::results_type const results) -> void
    {
        // A close() during the resolve must not bind
        if (closed_)
        {
            return;
        }

        if (ec)
        {
            handler_->report("resolve", ec.message());
            return;
        }

        // Avoid reallocating the acceptors_ vector when emplacing later
        acceptors_.reserve(results.size());

        for (auto&& result : results)
        {
            auto const endpoint = result.endpoint();
            auto& entry = acceptors_.emplace_back(ioc_.get_executor());
            auto& acceptor = entry.acceptor;
            acceptor.open(endpoint.protocol(), ec);
            if (ec)
            {
                handler_->report("open", ec.message());
                return;
            }

            acceptor.set_option(net::socket_base::reuse_address(true), ec);
            if (ec)
            {
                handler_->report("set_option", ec.message());
                return;
            }

            // A wildcard host resolves to both :: and 0.0.0.0. A dual-stack
            // :: would take the IPv4 port too, and the other bind would fail
            if (endpoint.protocol() == tcp::v6())
            {
                acceptor.set_option(net::ip::v6_only(true), ec);
                if (ec)
                {
                    handler_->report("set_option", ec.message());
                    return;
                }
            }

            acceptor.bind(endpoint, ec);
            if (ec)
            {
                handler_->report("bind", ec.message());
                return;
            }

            acceptor.listen(net::socket_base::max_listen_connections, ec);
            if (ec)
            {
                handler_->report("listen", ec.message());
                return;
            }

            do_accept(entry);
        }
    }

    /// Accept the next connection on entry
    auto do_accept(Acceptor& entry) -> void
    {
        entry.acceptor.async_accept(
            beast::bind_front_handler(&TcpListener::on_accept, shared_from_this(), std::ref(entry))
        );
    }

    /// Start a session for the new connection and accept again. An error is
    /// reported; accepting resumes at once after an aborted connection and
    /// after accept_retry_delay otherwise.
    auto on_accept(Acceptor& entry, beast::error_code const ec, tcp::socket socket) -> void
    {
        if (closed_)
        {
            return;
        }

        if (ec)
        {
            handler_->report("accept", ec.message());

            // The peer gave up before the accept finished: nothing is wrong here
            if (ec == net::error::connection_aborted)
            {
                return do_accept(entry);
            }

            // Anything else (typically running out of descriptors) is retried
            // after a pause so a persistent error can't spin
            entry.retry.expires_after(accept_retry_delay);
            entry.retry.async_wait(
                beast::bind_front_handler(&TcpListener::on_retry, shared_from_this(), std::ref(entry))
            );
            return;
        }

        std::erase_if(sessions_, [](auto const& weak) { return weak.expired(); });
        auto const session = std::make_shared<Session>(std::move(socket), handler_);
        sessions_.push_back(session);
        session->run();
        do_accept(entry);
    }

    /// Accept again once the retry delay has passed, unless closed meanwhile
    auto on_retry(Acceptor& entry, beast::error_code const ec) -> void
    {
        if (not closed_ and not ec)
        {
            do_accept(entry);
        }
    }
};

} // namespace

auto listen(
    net::io_context& io_context,
    std::string_view const host,
    std::string_view const service,
    std::shared_ptr<Handler> handler
) -> std::shared_ptr<Listener>
{
    auto listener = std::make_shared<TcpListener>(io_context, std::move(handler));
    listener->run(host, service);
    return listener;
}

} // namespace http_server
