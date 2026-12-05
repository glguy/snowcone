#pragma once
/**
 * @file callback.hpp
 * @brief A Lua callback kept for an asynchronous operation
 */

extern "C" {
#include <lua.h>
}

/**
 * @brief A Lua value to call later, kept in the registry under this
 * object's address while armed.
 *
 * Nothing about it is a Lua reference, so destroying it never touches the
 * state: a completion handler that owns one may be destroyed however late,
 * even after lua_close. A callback still armed then stays in the registry
 * until the state closes. Disarming it is how an operation is canceled from
 * Lua: a completion that finds it disarmed calls nothing.
 *
 * The address is the key, so it can be neither copied nor moved; share it
 * through the object that owns it, or a shared_ptr.
 *
 * Every method that takes L may raise only a memory error.
 */
class Callback
{
    bool armed_ = false;

public:
    Callback() = default;
    Callback(Callback const&) = delete;
    auto operator=(Callback const&) -> Callback& = delete;

    /// Keep the value at idx, replacing any kept already
    auto arm(lua_State* const L, int const idx) -> void
    {
        lua_pushvalue(L, idx);
        lua_rawsetp(L, LUA_REGISTRYINDEX, this);
        armed_ = true;
    }

    /// Whether a value is kept: armed and not since disarmed
    auto armed() const -> bool
    {
        return armed_;
    }

    /// Push the value kept, staying armed, for a callback called more than
    /// once. Pushes nil when disarmed.
    auto push(lua_State* const L) const -> void
    {
        lua_rawgetp(L, LUA_REGISTRYINDEX, this);
    }

    /// Push the value kept and disarm, for a callback called once
    auto take(lua_State* const L) -> void
    {
        push(L);
        disarm(L);
    }

    /// Forget the value kept, so it is never called. Safe to repeat.
    auto disarm(lua_State* const L) -> void
    {
        if (armed_)
        {
            lua_pushnil(L);
            lua_rawsetp(L, LUA_REGISTRYINDEX, this);
            armed_ = false;
        }
    }
};
