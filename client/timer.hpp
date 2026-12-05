#pragma once
/**
 * @file timer.hpp
 * @author Eric Mertens (emertens@gmail.com)
 * @brief Asynchronous timer objects
 *
 */

extern "C" {
#include <lauxlib.h>
}

/**
 * @brief snowcone.newtimer() --> timer
 *
 * Returns a new, idle timer.
 *
 * Lua object methods:
 * * start(milliseconds, callback): replaces any wait in progress; the
 *   callback runs at most once, with no arguments
 * * cancel(): after it returns, no callback from an earlier start() runs
 *
 * A collected timer's callback never runs. After finalization (a timer
 * reached through a weak table or resurrection) cancel() does nothing and
 * start() raises an error.
 */
extern luaL_Reg const timer_lib[];
