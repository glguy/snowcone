#pragma once
/**
 * @file session.hpp
 * @brief The Lua binding for IRC sessions
 */

struct lua_State;

/**
 * @brief Lua binding snowcone.connect(host, port, layers, callback) --> handle
 *
 * Validates its arguments (raising a Lua error for a bad one) and starts an
 * IRC connection whose events are delivered to callback. See the definition
 * for the layers, events and handle methods.
 */
auto l_start_irc(lua_State* L) -> int;
