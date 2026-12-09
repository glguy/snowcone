#include "safecall.hpp"

#include "escape.hpp"

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <cstdio>
#include <string_view>

namespace {
int failures = 0;
void (*before_report)() = nullptr;

/// Whether an error message starts with a source position, "chunk:line:",
/// as error() adds at any level but 0
auto has_position(std::string_view const msg) -> bool
{
    auto const colon = msg.find_first_of(":\n");
    if (colon == 0 or colon == msg.npos or msg[colon] != ':')
    {
        return false;
    }
    auto i = colon + 1;
    auto const digits = i;
    while (i < msg.size() and '0' <= msg[i] and msg[i] <= '9')
    {
        ++i;
    }
    return i > digits and i < msg.size() and msg[i] == ':';
}
} // namespace

auto safecall_failures() -> int
{
    return failures;
}

auto set_safecall_before_report(void (*const hook)()) -> void
{
    before_report = hook;
}

int safecall(lua_State* const L, std::string_view const location, int const args)
{
    // Message handler: the error as text (any error object), with a
    // traceback unless it is a string raised without a position (level 0),
    // as errors meant for the user are
    lua_pushcfunction(L, [](auto const L) {
        auto const positioned = lua_type(L, 1) != LUA_TSTRING || has_position(lua_tostring(L, 1));
        auto const msg = luaL_tolstring(L, 1, nullptr);
        if (positioned)
        {
            luaL_traceback(L, L, msg, 1);
        }
        return 1;
    });

    // f a1 a2.. eh
    lua_insert(L, -2 - args);
    // eh f a1 a2..

    auto const status = lua_pcall(L, args, 0, -2 - args);
    if (LUA_OK == status)
    {
        lua_pop(L, 1); /* handler */
    }
    else
    {
        ++failures;
        std::size_t len;
        auto const err = lua_tolstring(L, -1, &len);
        if (before_report)
        {
            before_report();
        }
        // The message may quote data from a server or an HTTP client
        std::fprintf(stderr, "error in %.*s: ", static_cast<int>(location.size()), location.data());
        write_escaped(stderr, {err, len});
        std::fputc('\n', stderr);
        lua_pop(L, 2); /* error string, handler */
    }
    return status;
}
