#pragma once
/**
 * @file applib.hpp
 * @brief Application Lua environment primitives and setup
 * @author Eric Mertens (emertens@gmail.com)
 */

struct lua_State;

/// @brief Install app functionality into global variables in the lua state
/// Opens the standard and bundled libraries, defines the `snowcone` table
/// and replaces `print`.
/// @param L Lua state
/// @param argc Number of script arguments
/// @param argv Script arguments, exposed to Lua as `arg`: argv[1] (the
/// program) at index 0, the executable at -1, and its arguments from 1
auto prepare_globals(lua_State* L, int argc, char const* const* argv) -> void;
