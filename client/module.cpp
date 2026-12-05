#include "module.hpp"

#include "safecall.hpp"

#include <luahelpers/strings.hpp>

extern "C" {
#include <lua.h>
}

namespace {

char const module_key = '\0';

} // namespace

auto set_module(lua_State* const L) -> void
{
    lua_rawsetp(L, LUA_REGISTRYINDEX, &module_key);
}

auto lua_callback(lua_State* const L, char const* const key, int const args) -> bool
{
    auto const module_ty = lua_rawgetp(L, LUA_REGISTRYINDEX, &module_key);
    if (module_ty != LUA_TNIL)
    {
        push_string(L, key);
        lua_rotate(L, -(args + 2), 2);
        return LUA_OK == safecall(L, key, args + 1);
    }
    else
    {
        lua_pop(L, args + 1);
        return false;
    }
}
