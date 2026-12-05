#include "app.hpp"

#include "applib.hpp"
#include "escape.hpp"
#include "module.hpp"
#include "runtime.hpp"
#include "safecall.hpp"
#include "terminal/terminal.hpp"

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <ncurses.h>

// Boost versions with this header let the resolver use more than one thread.
#if __has_include(<boost/asio/config.hpp>)
#include <boost/asio/config.hpp>
#define SNOWCONE_RESOLVER_CONFIG 1
#endif

#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <signal.h>
#include <unistd.h>

static char const app_key = '\0';

namespace {

/// The names on_signal receives; "?" for any other signal
auto sigabbrev(int const sig) -> char const*
{
    switch (sig)
    {
    case SIGINT: return "SIGINT";
    case SIGTERM: return "SIGTERM";
    case SIGHUP: return "SIGHUP";
    default: return "?";
    }
}

/// Panic handler for errors raised outside any protected call. Recovery
/// isn't attempted (out-of-memory is the usual cause); just leave the
/// terminal usable.
auto panic(lua_State* const L) -> int
{
    std::size_t len;
    auto const msg = lua_tolstring(L, -1, &len);
    Terminal::restore();
    std::fputs("PANIC: unprotected error in call to Lua API (", stderr);
    write_escaped(stderr, msg ? std::string_view{msg, len} : "error object is not a string");
    std::fputs(")\n", stderr);
    std::abort();
}

/// Completion handler for top-level coroutines: an exception that escapes
/// one is a bug, so let it propagate out of io_context.run().
auto rethrow(std::exception_ptr const e) -> void
{
    if (e)
    {
        std::rethrow_exception(e);
    }
}

/// Errors that just mean an I/O object was canceled or closed on purpose.
auto is_stop(boost::system::error_code const& ec) -> bool
{
    return ec == boost::asio::error::operation_aborted
        || ec == boost::asio::error::bad_descriptor;
}

/// A new Lua state. Only the state's own first allocation can fail, before
/// any script runs.
auto new_state() -> lua_State*
{
    auto const L = luaL_newstate();
    if (L == nullptr)
    {
        App::fatal("cannot create the Lua state: out of memory");
    }
    return L;
}

} // namespace

App::App(char const* const filename)
    // Only this thread runs the io_context (concurrency hint 1); every
    // handler that touches Lua or ncurses relies on that. Other threads may
    // still post to it, as the resolver's do.
#ifdef SNOWCONE_RESOLVER_CONFIG
    // getaddrinfo blocks, so with the default single resolver thread every
    // lookup in the process queues behind the slowest one. In particular the
    // A and AAAA queries for happy eyeballs would never run in parallel.
    // Older Boost has one resolver thread that can't be configured.
    : io_context{boost::asio::config_from_string{"scheduler.concurrency_hint=1\nresolver.threads=4"}}
#else
    : io_context{1}
#endif
    , L{new_state()}
    , terminal{io_context, L}
    , signals{io_context}
    , main_source{filename}
{
    lua_atpanic(L, panic);
    lua_pushlightuserdata(L, this);
    lua_rawsetp(L, LUA_REGISTRYINDEX, &app_key);
    set_io_context(L, io_context);
}

/// Handlers still pending are destroyed first; they keep their callbacks
/// through Callback, which never touches Lua. Lua's finalizers then
/// destroy their timers, sockets and pipes, which still need the services.
/// Normally nothing is pending: startup() returns only once the event loop
/// has no work, and an exception out of it ends in fatal(), which skips
/// destructors.
App::~App()
{
    io_context.shutdown();
    lua_close(L);
    Terminal::restore();
}

auto App::fatal(std::string_view const message) -> void
{
    Terminal::restore();
    std::fputs("snowcone: fatal error: ", stderr);
    write_escaped(stderr, message);
    std::fputc('\n', stderr);
    std::fflush(stderr);
    std::_Exit(EXIT_FAILURE);
}

auto App::from_lua(lua_State* const L) -> App*
{
    lua_rawgetp(L, LUA_REGISTRYINDEX, &app_key);
    auto const a = reinterpret_cast<App*>(lua_touserdata(L, -1));
    lua_pop(L, 1);
    return a;
}

/// Signals stay registered after shutdown() so SIGUSR1 can't kill the
/// process, but this loop exits and nothing handles them. A signal_set with
/// no pending wait doesn't keep run() alive.
auto App::signal_thread() -> boost::asio::awaitable<void>
{
    // shutdown() may come from inside reload() or on_resize, when no wait is
    // pending for its cancel() to abort
    while (not shutting_down)
    {
        auto const [ec, sig] = co_await signals.async_wait(boost::asio::as_tuple(boost::asio::use_awaitable));
        // A signal queued before shutdown() still completes successfully
        if (shutting_down || is_stop(ec))
        {
            co_return;
        }
        if (ec)
        {
            throw boost::system::system_error{ec};
        }
        switch (sig)
        {
        case SIGUSR1:
            reload();
            break;
        case SIGINT:
        case SIGTERM:
        case SIGHUP:
            terminate_signal(sig);
            break;
        case SIGTSTP:
            suspend();
            break;
        case SIGCONT: // after suspend(), or a SIGSTOP from outside
        case SIGWINCH:
            terminal.resized();
            break;
        }
    }
}

/// SIGINT, SIGTERM or SIGHUP: Lua's, if it asked for them. Otherwise, as
/// ncurses' handler did, restore the terminal and take the default action.
/// While a child has the terminal, a ^C there was meant for the child, so
/// SIGINT is ignored while input is stopped.
auto App::terminate_signal(int const sig) -> void
{
    if (sig == SIGINT && not terminal.input_running())
    {
        return;
    }
    if (catch_signals)
    {
        lua_pushstring(L, sigabbrev(sig));
        lua_callback(L, "on_signal", 1);
        return;
    }
    Terminal::restore();
    boost::system::error_code ignored;
    signals.remove(sig, ignored);
    ::raise(sig);
}

/// Stop as a shell's ^Z would: the whole process group stops. The terminal
/// is put back first, and on resume SIGCONT redraws. Without curses (a
/// child has the terminal) this only stops.
auto App::suspend() -> void
{
    terminal.before_stop();
    boost::system::error_code ignored;
    signals.remove(SIGTSTP, ignored);
    ::kill(0, SIGTSTP); // returns once continued
    signals.add(SIGTSTP, ignored);
    terminal.after_continue();
}

auto App::startup() -> void
{
    started = true;
    terminal.run();
    if (terminal.is_open() && not shutting_down)
    {
        boost::asio::co_spawn(io_context, signal_thread(), rethrow);
    }
    io_context.run();
}

auto App::start_ui() -> void
{
    if (terminal.is_open() || shutting_down)
    {
        return;
    }

    // Caught by signal_thread rather than by ncurses' handlers, which exit
    // or stop without turning off bracketed paste and focus reporting, and
    // which would take a SIGWINCH before signal_thread starts. initscr
    // installs its own only for signals left at the default, so these come
    // first; until signal_thread starts they wait. Without a UI the
    // defaults are right, so this starts with it.
    for (auto const sig : {SIGWINCH, SIGUSR1, SIGINT, SIGTERM, SIGHUP, SIGTSTP, SIGCONT})
    {
        signals.add(sig);
    }

    terminal.open();

    // An error report written over the screen would be lost at the next
    // refresh; out of curses mode it stays in the scrollback
    set_safecall_before_report([] { endwin(); });

    if (started) // otherwise startup() spawns it
    {
        boost::asio::co_spawn(io_context, signal_thread(), rethrow);
    }
}

/// Stop input and signal handling for good, and restore the terminal.
/// Pending waits are canceled, and each coroutine also checks the flag,
/// which covers a coroutine that isn't waiting right now (the caller may be
/// one of its callbacks).
auto App::shutdown() -> void
{
    shutting_down = true;
    terminal.close();
    boost::system::error_code ignored;
    signals.cancel(ignored);
    // Whatever still runs, ^C at the restored terminal now ends the process
    for (auto const sig : {SIGINT, SIGTERM, SIGHUP, SIGTSTP, SIGCONT})
    {
        signals.remove(sig, ignored);
    }
}

auto App::reload() -> bool
{
    auto const r = luaL_loadfile(L, main_source);
    if (LUA_OK == r)
    {
        safecall(L, "reload", 0);
        return true;
    }
    else
    {
        std::size_t len;
        auto const err = lua_tolstring(L, -1, &len);
        endwin();
        std::fputs("error in reload:load: ", stderr);
        write_escaped(stderr, {err, len});
        std::fputc('\n', stderr);
        lua_pop(L, 1);
        return false;
    }
}
