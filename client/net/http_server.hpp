#pragma once
/**
 * @file http_server.hpp
 * @brief A small HTTP/1.1 server: requests in, responses from a handler
 *
 * The server keeps HTTP's rules: header names folded, the framing its own,
 * no body where a response can't have one, and limits on what a client may
 * send. What to answer is the handler's.
 */

#include <boost/asio/io_context.hpp>
#include <boost/asio/ip/tcp.hpp>

#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace http_server {

struct Request
{
    std::string_view method;
    std::string_view target;
    std::string_view body;
    /// Each header by its name in lower case, as names are
    /// case-insensitive. A repeated name has its values joined in order, as
    /// RFC 9110 §5.3 allows: with ", ", except cookie, whose pieces are
    /// joined with "; " (RFC 9113 §8.2.3).
    std::map<std::string, std::string, std::less<>> headers;
};

struct Response
{
    /// From 200 to 999: a 1xx is interim, and the client would wait for the
    /// final response
    std::int64_t status;
    /// Dropped for 204 and 304, which have none; a response to HEAD sends
    /// only its length
    std::string body;
    /// Names and values without CR, LF or NUL. Content-Length and
    /// Transfer-Encoding are the server's.
    std::vector<std::pair<std::string, std::string>> headers;
};

/// What a listener calls, on its io_context's thread
class Handler
{
public:
    virtual ~Handler() = default;

    /// The response to a request; nullopt for a 500. Any other failure
    /// also gives the client a generic 500, and is reported: a response
    /// that breaks the rules above as "handler", and an exception as
    /// "response".
    virtual auto respond(Request const& request) -> std::optional<Response> = 0;

    /// A failure, by the step that failed (resolve, open, bind, listen,
    /// accept, read, write, handler, response) and what went wrong
    virtual auto report(char const* what, std::string_view message) -> void = 0;
};

/// Listens on every address of a host and service, and serves each
/// connection a request at a time, with keep-alive
class Listener
{
public:
    virtual ~Listener() = default;

    /// Stop listening and drop every open connection, including a request
    /// or response in flight. Safe to repeat, and never calls the handler.
    virtual auto close() -> void = 0;

    /// The addresses listening so far
    virtual auto endpoints() const -> std::vector<boost::asio::ip::tcp::endpoint> = 0;
};

/// Resolve host and service as listening addresses, then bind and listen on
/// each; failures go to the handler's report. The first failure stops
/// binding the addresses after it, and those already listening keep
/// running.
auto listen(
    boost::asio::io_context& io_context,
    std::string_view host,
    std::string_view service,
    std::shared_ptr<Handler> handler
) -> std::shared_ptr<Listener>;

} // namespace http_server
