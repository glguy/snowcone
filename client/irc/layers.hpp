#pragma once
/**
 * @file layers.hpp
 * @brief Reading snowcone.connect's socket and layers tables into Settings
 *
 * Both tables are described with l_start_irc (session.cpp).
 */

#include "net/settings.hpp"

struct lua_State;

/**
 * @brief The Settings to connect to the socket table at the absolute stack
 * index socket_arg through the layers table at layers_arg.
 *
 * Every check that can fail runs before any C++ object is built, so a bad
 * table raises a Lua error while only the caller's trivially destructible
 * locals are live. A missing or unknown layer type is an error rather than
 * being skipped, since skipping one (a misspelled "tls", say) would quietly
 * connect without the protection asked for. Fields are read raw, so no Lua
 * code runs between validating the table and reading it.
 */
auto check_settings(lua_State* L, int socket_arg, int layers_arg) -> Settings;
