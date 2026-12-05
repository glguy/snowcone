#include "dnslookup.hpp"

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

#include <boost/asio/ip/tcp.hpp>

#include <climits>
#include <memory>

namespace {

using Resolver = boost::asio::ip::tcp::resolver;

/// One lookup, owned by its completion handler. While armed, the callback
/// runs once the resolve completes.
struct Lookup
{
    Resolver resolver;
    Callback callback;

    explicit Lookup(boost::asio::io_context& context)
        : resolver{context}
    {
    }
};

} // namespace

template <>
char const* const udata_name<std::weak_ptr<Lookup>> = "dnslookup";

namespace {

/// handle:cancel(): drop the callback so it never runs. A getaddrinfo
/// already running can't be interrupted, but its result is discarded. Does
/// nothing once the lookup has finished or been canceled. Returns nothing.
auto l_cancel(lua_State* const L) -> int
{
    if (auto const lookup = check_weak_handle<Lookup>(L, 1))
    {
        if (lookup->callback.armed())
        {
            lookup->callback.disarm(L);
            lookup->resolver.cancel();
        }
    }
    return 0;
}

luaL_Reg const Methods[]{
    {"cancel", boundary<l_cancel>},
    {}
};

auto l_dnslookup(lua_State* const L) -> int
{
    auto const hostname = check_c_string(L, 1);
    luaL_checkany(L, 2); // callback
    lua_settop(L, 2);

    auto const lookup = std::make_shared<Lookup>(get_io_context(L));
    push_weak_handle<Lookup>(L, lookup, Methods);
    lookup->callback.arm(L, 2);

    lookup->resolver.async_resolve(hostname, "",
        [L = main_thread(L), lookup]
        (boost::system::error_code const error,
         Resolver::results_type const results
    ) {
        if (not lookup->callback.armed())
        {
            return; // canceled
        }
        lookup->callback.take(L);

        if (error)
        {
            push_string(L, error.message());
            safecall(L, "dnslookup failure", 1);
        }
        // One stack slot per address; a large answer must not overflow
        else if (results.size() >= INT_MAX or not lua_checkstack(L, static_cast<int>(results.size()) + 1))
        {
            lua_pushliteral(L, "dnslookup: too many results");
            safecall(L, "dnslookup failure", 1);
        }
        else
        {
            lua_pushnil(L); // nil error message
            for (auto&& result : results)
            {
                push_string(L, result.endpoint().address().to_string());
            }
            safecall(L, "dnslookup success", 1 + results.size());
        }
    });

    return 1;
}

} // namespace

luaL_Reg const dnslookup_lib[]{
    {"dnslookup", boundary<l_dnslookup>},
    {}
};
