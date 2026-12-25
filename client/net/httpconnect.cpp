#include "net/httpconnect.hpp"

#include <base64.hpp>

#include <boost/beast/core.hpp>
#include <boost/beast/http.hpp>

#include <cstddef>
#include <variant>

namespace httpconnect {

auto encode_basic_auth(proxy::UsernamePasswordCredential const& auth) -> std::string
{
    std::string payload;
    payload.reserve(auth.username.size() + 1 + auth.password.size());
    payload += auth.username;
    payload += ":";
    payload += auth.password;

    size_t const n = base64::encoded_size(payload.size());
    std::string value;
    value.reserve(6 + n);
    value += "Basic ";
    value.resize(6 + n);
    base64::encode(payload, &value[6]);

    return value;
}

namespace {

namespace http = boost::beast::http;

/// Largest CONNECT response header block accepted (Beast's default header limit)
constexpr std::size_t max_response_size = 8 * 1024;

/// The CONNECT request for target (host:port), with Proxy-Authorization
/// when there are credentials
auto make_request(std::string_view const target, proxy::Auth const& auth) -> http::request<http::empty_body>
{
    http::request<http::empty_body> req;
    req.version(11);
    req.method(http::verb::connect);
    req.target(target);
    req.set(http::field::host, target);
    req.set(http::field::user_agent, "snowcone");

    if (auto const* const basic = std::get_if<proxy::UsernamePasswordCredential>(&auth))
    {
        req.set(http::field::proxy_authorization, encode_basic_auth(*basic));
    }
    return req;
}

} // namespace

auto connect(Stream& stream, std::string const host, std::uint16_t const port, proxy::Auth const auth)
    -> boost::asio::awaitable<void>
{
    auto const req = make_request(detail::authority(host, port), auth);
    co_await http::async_write(stream, req, boost::asio::use_awaitable);

    // A byte at a time until the blank line; the cap stops a proxy that
    // never ends its headers from exhausting memory
    std::string bytes;
    co_await boost::asio::async_read(
        stream,
        boost::asio::dynamic_buffer(bytes, max_response_size),
        [&bytes](boost::system::error_code const& ec, std::size_t) -> std::size_t {
            return ec || bytes.ends_with("\r\n\r\n") ? 0 : 1;
        },
        boost::asio::use_awaitable
    );

    boost::system::error_code ec;
    http::response_parser<http::empty_body> parser;
    parser.skip(true);
    parser.put(boost::asio::buffer(bytes), ec);
    // By number: result() is unknown for a status Beast doesn't list
    if (auto const status = parser.get().result_int(); not ec && status / 100 != 2)
    {
        ec = detail::make_http_error(static_cast<int>(status));
    }
    if (ec)
    {
        throw boost::system::system_error{ec};
    }
}

}

namespace httpconnect {

auto detail::authority(std::string_view const host, std::uint16_t const port) -> std::string
{
    std::string result;

    // Hostnames can't contain ':', so this is an IPv6 literal
    if (host.find(':') != std::string_view::npos)
    {
        result += '[';
        for (auto const c : host)
        {
            result += c;
            if (c == '%')
            {
                result += "25";
            }
        }
        result += ']';
    }
    else
    {
        result += host;
    }

    result += ':';
    result += std::to_string(port);
    return result;
}

namespace {

struct HttpErrCategory final : boost::system::error_category
{
    char const* name() const noexcept override
    {
        return "httpconnect";
    }

    std::string message(int const ev) const override
    {
        return "HTTP " + std::to_string(ev);
    }

    // Only a refusal's status is made a code, 000 included
    bool failed(int) const noexcept override
    {
        return true;
    }
};

} // namespace

auto http_category() noexcept -> boost::system::error_category const&
{
    static HttpErrCategory const category;
    return category;
}

namespace detail {
    auto make_http_error(int const status) -> boost::system::error_code
    {
        return boost::system::error_code{status, http_category()};
    }
}

}