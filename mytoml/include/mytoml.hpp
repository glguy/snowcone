/**
 * @file mytoml.hpp
 * @brief TOML for Lua: reading it into tables, and writing tables back in
 * the layout they were read with
 */
#pragma once

struct lua_State;

/// Open the mytoml library: push a new table holding parse_toml and
/// format_toml, and return 1. Suitable for luaL_requiref.
extern "C" auto luaopen_mytoml(lua_State*) -> int;
