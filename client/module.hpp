#pragma once
/**
 * @file module.hpp
 * @brief The module: the Lua value every event goes to
 *
 * A program registers one value with snowcone.setmodule. The terminal's
 * input, signals and print all reach Lua by calling it as module(name, ...).
 */

struct lua_State;

/// @brief Register the value on top of the stack as the module, and pop
/// it. nil unregisters it.
auto set_module(lua_State* L) -> void;

/// @brief Invoke the named callback of the module
/// Calls the module registered by set_module as module(key, ...), with the
/// args values on top of the stack, through safecall. The args values are
/// popped whether or not a module is registered.
/// @param L Lua state
/// @param key Name of callback
/// @param args Number of callback arguments
/// @return true if the call succeeded; false if it raised an error or no
/// module is registered
auto lua_callback(lua_State* L, char const* key, int args) -> bool;
