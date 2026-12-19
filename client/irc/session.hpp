#pragma once
/**
 * @file session.hpp
 * @brief The Lua binding for IRC sessions
 */

extern "C" {
#include <lauxlib.h>
}

/**
 * @brief snowcone.connect(socket, layers, callback) --> handle
 *
 * Validates its arguments (raising a Lua error for a bad one) and starts an
 * IRC connection whose events are delivered to callback. See l_start_irc
 * for the socket and layers tables, events and handle methods.
 */
extern luaL_Reg const session_lib[];
