#include "runtime.hpp"

extern "C" {
#include <lua.h>
}

#include <cassert>

namespace {
char const io_context_key = '\0';
}

auto set_io_context(lua_State* const L, boost::asio::io_context& io_context) -> void
{
    lua_pushlightuserdata(L, &io_context);
    lua_rawsetp(L, LUA_REGISTRYINDEX, &io_context_key);
}

auto get_io_context(lua_State* const L) -> boost::asio::io_context&
{
    lua_rawgetp(L, LUA_REGISTRYINDEX, &io_context_key);
    auto const io_context = static_cast<boost::asio::io_context*>(lua_touserdata(L, -1));
    lua_pop(L, 1);
    assert(io_context != nullptr);
    return *io_context;
}

auto main_thread(lua_State* const L) -> lua_State*
{
    lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_MAINTHREAD);
    auto const main = lua_tothread(L, -1);
    lua_pop(L, 1);
    return main;
}
