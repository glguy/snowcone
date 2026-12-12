#include "httpd.hpp"

#include "net/http_server.hpp"
#include "runtime.hpp"
#include "safecall.hpp"

#include <luahelpers/boundary.hpp>
#include <luahelpers/callback.hpp>
#include <luahelpers/strings.hpp>
#include <luahelpers/userdata.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <memory>
#include <optional>
#include <string>
#include <string_view>

namespace {

/// Puts the Lua stack back to the height it had when made, however the
/// scope is left
class StackGuard
{
    lua_State* const L_;
    int const top_;

public:
    explicit StackGuard(lua_State* const L)
        : L_{L}
        , top_{lua_gettop(L)}
    {
    }
    ~StackGuard()
    {
        lua_settop(L_, top_);
    }
    StackGuard(StackGuard const&) = delete;
    auto operator=(StackGuard const&) -> StackGuard& = delete;
};

/// Message handler for the request handler's pcall: the error as text, with a
/// traceback. luaL_tolstring makes any error object safe to report.
auto traceback(lua_State* const L) -> int
{
    auto const msg = luaL_tolstring(L, 1, nullptr);
    luaL_traceback(L, L, msg, 1);
    return 1;
}

/// The Lua handler, shared by the listener and its sessions. It is armed
/// until the listener is closed from Lua; after that nothing calls it.
class LuaHandler final : public http_server::Handler
{
    lua_State* const L_; // main thread

public:
    Callback callback;

    explicit LuaHandler(lua_State* const L)
        : L_{L}
    {
    }

    /// handler(method, target, body, headers) to (status, body, headers)
    auto respond(http_server::Request const& request) -> std::optional<http_server::Response> override
    {
        if (not callback.armed())
        {
            return std::nullopt;
        }
        auto const L = L_;
        StackGuard const guard{L};
        auto const base = lua_gettop(L);
        lua_pushcfunction(L, traceback);
        callback.push(L);
        push_string(L, request.method);
        push_string(L, request.target);
        push_string(L, request.body);
        lua_createtable(L, 0, static_cast<int>(request.headers.size()));
        for (auto const& [name, value] : request.headers)
        {
            push_string(L, name);
            push_string(L, value);
            lua_rawset(L, -3);
        }

        if (LUA_OK != lua_pcall(L, 4, 3, base + 1))
        {
            // Report the error locally; don't send internals to the client.
            // The message handler made it a string, unless it failed itself.
            auto const err = lua_tostring(L, -1);
            std::string const message = err ? err : "error object is not a string";
            report("handler", message);
            return std::nullopt;
        }

        // No status at all is the handler's way to give a 500
        if (lua_isnil(L, -3))
        {
            return std::nullopt;
        }

        int is_integer;
        auto const code = lua_tointegerx(L, -3, &is_integer);
        if (not is_integer)
        {
            report("handler", "status must be an integer from 200 to 999");
            return std::nullopt;
        }

        http_server::Response response{.status = code, .body = {}, .headers = {}};
        // A number body is sent as its text; anything else not a string
        // as an empty body
        if (lua_isstring(L, -2))
        {
            std::size_t len;
            auto const body = lua_tolstring(L, -2, &len);
            response.body.assign(body, len);
        }

        if (lua_type(L, -1) == LUA_TTABLE)
        {
            lua_pushnil(L);
            while (0 != lua_next(L, -2))
            {
                // Only a string key: converting a number key in place
                // would break lua_next. A number value is converted in
                // place, which is harmless for a value.
                auto const key = to_string_view(L, -2);
                std::size_t len;
                auto const val = lua_isstring(L, -1) ? lua_tolstring(L, -1, &len) : nullptr;
                if (not key || val == nullptr)
                {
                    report("handler", "header names and values must be strings without CR, LF or NUL");
                    return std::nullopt;
                }
                response.headers.emplace_back(*key, std::string_view{val, len});
                lua_pop(L, 1);
            }
        }
        return response;
    }

    /// handler(nil, what, message), unless disarmed
    auto report(char const* const what, std::string_view const message) -> void override
    {
        if (not callback.armed())
        {
            return;
        }
        auto const L = L_;
        callback.push(L);
        luaL_pushfail(L);
        lua_pushstring(L, what);
        push_string(L, message);
        safecall(L, "httpd error", 3);
    }
};

/// The listener userdata: the server, and the handler to disarm when Lua
/// closes it
struct Httpd
{
    std::shared_ptr<http_server::Listener> listener;
    std::shared_ptr<LuaHandler> handler;

    /// Stop listening and never call the handler again
    auto close(lua_State* const L) -> void
    {
        if (listener)
        {
            listener->close();
            handler->callback.disarm(L);
        }
    }
};

} // namespace

template <>
char const* const udata_name<Httpd> = "listener";

namespace {

/// listener:close(): stop listening and drop every open connection. Safe to
/// repeat, and does nothing on a finalized listener. Returns nothing.
auto l_listener_close(lua_State* const L) -> int
{
    check_udata<Httpd>(L, 1)->close(L);
    return 0;
}

/// __gc: close the listener and release the server. The empty shared_ptrs
/// left own nothing, so leaving them undestroyed is harmless, and a
/// listener used after this (resurrected, or reached through a weak table)
/// is already closed.
auto l_listener_gc(lua_State* const L) -> int
{
    // Unreachable from Lua means nothing could close it later
    auto& httpd = *check_udata<Httpd>(L, 1);
    httpd.close(L);
    httpd.listener.reset();
    httpd.handler.reset();
    return 0;
}

luaL_Reg const M[]{
    {"close", boundary<l_listener_close>},
    {}
};
luaL_Reg const MT[]{
    {"__gc", boundary<l_listener_gc>},
    {}
};

auto l_start_httpd(lua_State* const L) -> int
{
    auto const host = check_c_string(L, 1);
    auto const service = check_c_string(L, 2);
    lua_settop(L, 3);

    // The userdata first, empty: a memory error making it can't leak the
    // callback's reference, and its __gc ignores an empty listener
    auto& httpd = *new_udata<Httpd>(L, 0, [L] { set_metatable(L, MT, M); });
    std::construct_at(&httpd);

    httpd.handler = std::make_shared<LuaHandler>(main_thread(L));
    httpd.handler->callback.arm(L, 3);
    httpd.listener = http_server::listen(get_io_context(L), host, service, httpd.handler);
    return 1;
}

} // namespace

luaL_Reg const httpd_lib[]{
    {"start_httpd", boundary<l_start_httpd>},
    {}
};
