#include "httpconnect.hpp"

#include <base64.hpp>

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