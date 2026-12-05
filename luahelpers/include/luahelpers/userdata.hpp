#pragma once
/**
 * @file userdata.hpp
 * @author Eric Mertens (emertens@gmail.com)
 * @brief Helpers for using Lua userdata
 *
 */

#include "boundary.hpp"

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <concepts>
#include <memory>

/// The metatable name for userdata holding a T. Each type specializes it
/// before its first use; there is no default, so a type without one fails
/// to link instead of using a null name.
template <typename T>
extern char const* const udata_name;

/**
 * @brief Push a new userdata onto the stack
 *
 * The metatable is created the first time and cached in the registry under
 * udata_name<T> afterward. The userdata is left on top of the stack. Raises
 * a Lua error if allocation fails.
 *
 * @tparam T Allocate space for one T; it is not constructed, so the caller
 * constructs it (std::construct_at) before anything can finalize it
 * @param L Lua State
 * @param nuvalue Number of uservalues
 * @param push_metatable Called only when the metatable is new, with it on
 * top of the stack, to fill it in
 * @return T* Pointer to allocated space
 */
template <typename T>
T* new_udata(lua_State* const L, int const nuvalue, std::invocable auto push_metatable)
{

    auto const ptr = static_cast<T*>(lua_newuserdatauv(L, sizeof(T), nuvalue));

    if (luaL_newmetatable(L, udata_name<T>))
    {
        push_metatable();
    }
    lua_setmetatable(L, -2);

    return ptr;
}

/**
 * @brief Retrieve pointer to allocation from a userdata
 *
 * This function raises a Lua error unless the value at ud is a userdata
 * with udata_name<T>'s metatable
 *
 * @tparam T Type of allocation
 * @param L Lua State
 * @param ud Index of argument
 * @return T* Pointer to allocation
 */
template <typename T>
T* check_udata(lua_State* L, int ud)
{
    return static_cast<T*>(luaL_checkudata(L, ud, udata_name<T>));
}

/**
 * @brief Fill in the metatable on top of the stack: the metamethods in mt,
 * an __index table of methods, and a false __metatable, which keeps __gc
 * out of reach of Lua code. For new_udata's push_metatable.
 */
inline auto set_metatable(lua_State* const L, luaL_Reg const* const mt, luaL_Reg const* const methods) -> void
{
    luaL_setfuncs(L, mt, 0);
    lua_newtable(L);
    luaL_setfuncs(L, methods, 0);
    lua_setfield(L, -2, "__index");
    lua_pushboolean(L, false);
    lua_setfield(L, -2, "__metatable");
}

/**
 * @brief __gc for a weak handle: empty it, leaving the operation running.
 *
 * The userdata stays reachable after finalization (resurrection,
 * weak-keyed tables), so it is emptied rather than destroyed; the empty
 * weak_ptr owns nothing, so leaving it undestroyed is harmless, and a
 * handle used after this finds nothing to act on.
 */
template <typename T>
auto weak_handle_gc(lua_State* const L) -> int
{
    check_udata<std::weak_ptr<T>>(L, 1)->reset();
    return 0;
}

/**
 * @brief Push a handle to an operation that runs on without it: a userdata
 * holding a weak_ptr, named udata_name<std::weak_ptr<T>>, with methods.
 * Collecting the handle doesn't end the operation.
 *
 * @param methods Null-terminated, with static storage duration; each is
 * registered as given, so wrap it in boundary
 */
template <typename T>
auto push_weak_handle(lua_State* const L, std::weak_ptr<T> ptr, luaL_Reg const* const methods) -> void
{
    auto const handle = new_udata<std::weak_ptr<T>>(L, 0, [L, methods] {
        luaL_Reg const mt[]{
            {"__gc", boundary<weak_handle_gc<T>>},
            {},
        };
        set_metatable(L, mt, methods);
    });
    std::construct_at(handle, std::move(ptr));
}

/// The operation a weak handle argument refers to; null once it has
/// finished, or the handle was collected. Check every other argument
/// first: the shared_ptr must not be live when a check raises.
template <typename T>
auto check_weak_handle(lua_State* const L, int const arg) -> std::shared_ptr<T>
{
    return check_udata<std::weak_ptr<T>>(L, arg)->lock();
}
