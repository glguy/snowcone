#pragma once
/**
 * @file layers.hpp
 * @brief Reading snowcone.connect's host, port and layers into Settings
 *
 * The layers table is described with l_start_irc (irc/session.cpp).
 */

#include "net/connection.hpp"

#include <cstdint>
#include <string_view>

struct lua_State;

/**
 * @brief The Settings to connect to host:port through the layers table at
 * the absolute stack index layers_arg; port 0 makes host a socket path.
 *
 * Every check that can fail runs before any C++ object is built, so a bad
 * table raises a Lua error while only the caller's trivially destructible
 * locals are live. A missing or unknown layer type is an error rather than
 * being skipped, since skipping one (a misspelled "tls", say) would quietly
 * connect without the protection asked for. Fields are read raw, so no Lua
 * code runs between validating the table and reading it.
 */
auto check_settings(lua_State* L, std::string_view host, std::uint16_t port, int layers_arg) -> Settings;
