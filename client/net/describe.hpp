#pragma once
/**
 * @file describe.hpp
 * @brief The text a connection's progress shows the user for each layer
 */

#include "net/settings.hpp"

#include <string>

/// Names the step that establishes a layer. Shown to the user, so it leaves
/// out credentials and the WebSocket path, which can hold a token.
auto describe_layer(IpLayer const& layer) -> std::string;
auto describe_layer(SctpLayer const& layer) -> std::string;
auto describe_layer(LocalLayer const& layer) -> std::string;
auto describe_layer(TlsLayer const& layer) -> std::string;
auto describe_layer(Socks4Layer const& layer) -> std::string;
auto describe_layer(Socks5Layer const& layer) -> std::string;
auto describe_layer(HttpLayer const& layer) -> std::string;
auto describe_layer(WebSocketLayer const& layer) -> std::string;

/// Text for the user once a layer is established
auto describe_established(LayerInfo const& info, IpLayer const& layer) -> std::string;
auto describe_established(LayerInfo const& info, SctpLayer const& layer) -> std::string;
auto describe_established(LayerInfo const& info, LocalLayer const& layer) -> std::string;
auto describe_established(LayerInfo const& info, TlsLayer const& layer) -> std::string;
auto describe_established(LayerInfo const& info, Socks4Layer const& layer) -> std::string;
auto describe_established(LayerInfo const& info, Socks5Layer const& layer) -> std::string;
auto describe_established(LayerInfo const& info, HttpLayer const& layer) -> std::string;
auto describe_established(LayerInfo const& info, WebSocketLayer const& layer) -> std::string;
