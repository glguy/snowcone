#pragma once
/**
 * @file dnslookup.hpp
 * @author Eric Mertens (emertens@gmail.com)
 * @brief Asynchronous dns lookup
 *
 */

extern "C" {
#include <lauxlib.h>
}

/**
 * @brief snowcone.dnslookup(hostname, callback) --> handle
 *
 * The callback runs once, as callback(nil, address...) on success or
 * callback(message) on failure. handle:cancel() drops the callback so it
 * never runs. Collecting the handle doesn't cancel the lookup.
 */
extern luaL_Reg const dnslookup_lib[];
