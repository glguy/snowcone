#include "net/describe.hpp"

#include <optional>
#include <string>

namespace {

/// host:port for display, with an IPv6 literal bracketed
auto host_port(std::string const& host, std::uint16_t const port) -> std::string
{
    // Hostnames can't contain ':', so this is an IPv6 literal
    auto const is_ipv6 = host.find(':') != std::string::npos;
    return (is_ipv6 ? "[" + host + "]" : host) + ":" + std::to_string(port);
}

/// " from ADDRESS" for a local address to connect from, else empty
auto from_local(std::optional<boost::asio::ip::address> const& local) -> std::string
{
    return local ? " from " + local->to_string() : "";
}

} // namespace

auto describe_layer(IpLayer const& layer) -> std::string
{
    return "connecting to " + host_port(layer.host, layer.port) + from_local(layer.local_address);
}

auto describe_layer(SctpLayer const& layer) -> std::string
{
    return "connecting to " + host_port(layer.host, layer.port) + " over SCTP" + from_local(layer.local_address);
}

auto describe_layer(LocalLayer const& layer) -> std::string
{
    return "connecting to " + layer.path;
}

auto describe_layer(TlsLayer const& layer) -> std::string
{
    auto const& name = layer.verify.empty() ? layer.sni : layer.verify;
    return name.empty() ? "TLS" : "TLS with " + name;
}

auto describe_layer(Socks4Layer const& layer) -> std::string
{
    return "SOCKS4 proxy to " + host_port(layer.host, layer.port);
}

auto describe_layer(Socks5Layer const& layer) -> std::string
{
    return "SOCKS5 proxy to " + host_port(layer.host, layer.port);
}

auto describe_layer(HttpLayer const& layer) -> std::string
{
    return "HTTP proxy to " + host_port(layer.host, layer.port);
}

auto describe_layer(WebSocketLayer const& layer) -> std::string
{
    return "WebSocket with " + layer.host;
}

auto describe_established(LayerInfo const& info, IpLayer const&) -> std::string
{
    return "TCP connected to " + info.endpoint;
}

auto describe_established(LayerInfo const& info, SctpLayer const&) -> std::string
{
    return "SCTP connected to " + info.endpoint;
}

auto describe_established(LayerInfo const&, LocalLayer const& layer) -> std::string
{
    return "socket connected to " + layer.path;
}

auto describe_established(LayerInfo const&, TlsLayer const& layer) -> std::string
{
    return describe_layer(layer) + " established";
}

auto describe_established(LayerInfo const&, Socks4Layer const& layer) -> std::string
{
    return "SOCKS4 proxy connected to " + host_port(layer.host, layer.port);
}

auto describe_established(LayerInfo const&, Socks5Layer const& layer) -> std::string
{
    return "SOCKS5 proxy connected to " + host_port(layer.host, layer.port);
}

auto describe_established(LayerInfo const&, HttpLayer const& layer) -> std::string
{
    return "HTTP proxy connected to " + host_port(layer.host, layer.port);
}

auto describe_established(LayerInfo const&, WebSocketLayer const& layer) -> std::string
{
    return describe_layer(layer) + " established";
}
