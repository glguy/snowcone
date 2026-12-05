#include "timer.hpp"

#include "runtime.hpp"
#include "safecall.hpp"

#include <luahelpers/boundary.hpp>
#include <luahelpers/callback.hpp>
#include <luahelpers/userdata.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <boost/asio/steady_timer.hpp>

#include <algorithm> // clamp
#include <chrono> // durations
#include <memory>
#include <optional>

namespace {

struct Timer
{
    std::optional<boost::asio::steady_timer> timer; // empty once finalized
    /// The callback of the current wait, if any, shared with its completion
    /// handler. The handler holds no pointer to the userdata, which may be
    /// collected, and its memory reused, while a completion is queued.
    std::shared_ptr<Callback> pending;

    /// Drop the current wait's callback. A completion already queued for it
    /// then does nothing; cancel() alone can't stop one.
    auto disarm(lua_State* const L) -> void
    {
        if (pending)
        {
            pending->disarm(L);
            pending.reset();
        }
    }
};

} // namespace

template <>
char const* const udata_name<Timer> = "steady_timer";

namespace {

/// About 31 years; far beyond any real delay, and small enough that
/// converting it to nanoseconds can't overflow.
constexpr lua_Integer max_delay_ms = 1'000'000'000'000;

/// The userdata stays reachable after finalization (resurrection, weak-keyed
/// tables), so this may not be the last use of it, and the payload is
/// emptied rather than destroyed.
auto l_gc(lua_State* const L) -> int
{
    auto const t = check_udata<Timer>(L, 1);
    t->disarm(L);
    t->timer.reset();
    return 0;
}

/// timer:start(delay, callback): cancel any wait in progress and call
/// callback() once, after delay milliseconds (clamped to [0, ~31 years]).
/// Raises an error on a finalized timer. Returns nothing.
/// @param self
/// @param delay milliseconds
/// @param callback
auto l_start(lua_State* const L) -> int
{
    auto const t = check_udata<Timer>(L, 1);
    auto const start = luaL_checkinteger(L, 2);
    luaL_checkany(L, 3);
    lua_settop(L, 3);
    if (not t->timer)
    {
        return luaL_error(L, "start: timer is finalized");
    }

    t->disarm(L);
    auto const pending = std::make_shared<Callback>();
    pending->arm(L, 3);
    t->pending = pending;

    // Clamp so the conversion to the clock's resolution can't overflow
    auto const delay = std::clamp<lua_Integer>(start, 0, max_delay_ms);
    t->timer->expires_after(std::chrono::milliseconds{delay});
    t->timer->async_wait([L = main_thread(L), pending](auto const error) {
        if (not pending->armed())
        {
            return; // canceled, restarted or collected
        }
        // Each wait fires once
        if (error)
        {
            pending->disarm(L);
        }
        else
        {
            pending->take(L);
            safecall(L, "timer", 0);
        }
    });

    return 0;
}

/// timer:cancel(): no callback from an earlier start() runs after this.
/// Does nothing on a finalized timer, which has no wait to cancel
auto l_cancel(lua_State* const L) -> int
{
    auto const t = check_udata<Timer>(L, 1);
    t->disarm(L);
    if (t->timer)
    {
        t->timer->cancel();
    }
    return 0;
}

luaL_Reg const MT[]{
    {"__gc", boundary<l_gc>},
    {}
};

luaL_Reg const Methods[]{
    {"start", boundary<l_start>},
    {"cancel", boundary<l_cancel>},
    {}
};

auto l_new_timer(lua_State* const L) -> int
{
    auto const t = new_udata<Timer>(L, 0, [L] { set_metatable(L, MT, Methods); });
    std::construct_at(t)->timer.emplace(get_io_context(L));
    return 1;
}

} // namespace

luaL_Reg const timer_lib[]{
    {"newtimer", boundary<l_new_timer>},
    {}
};
