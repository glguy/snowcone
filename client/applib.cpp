#include "applib.hpp"

#include "app.hpp"
#include "config.hpp"
#include "dnslookup.hpp"
#include "httpd.hpp"
#include "irc/message.hpp"
#include "irc/session.hpp"
#include "module.hpp"
#include "process.hpp"
#include "safecall.hpp"
#include "timer.hpp"

#include <luahelpers/boundary.hpp>
#include <luahelpers/strings.hpp>

#include <mybase64.hpp>
#include <myncurses.h>
#include <myopenssl.hpp>
#include <mytoml.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
#include <lualib.h>
}

#ifdef GEOIP_FOUND
#include "mygeoip.h"
#endif

#ifdef LIBIDN_FOUND
#include "mystringprep.h"
#endif

#ifdef HUNSPELL_FOUND
#include "myhunspell.h"
#endif

#include <cctype>
#include <cerrno>
#include <cstdlib>
#include <string>
#include <string_view>
#include <chrono>
#include <climits>
#include <cstdio>
#include <csignal>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace { // lua support for app

using namespace std::literals::string_view_literals;

/**
 * @brief Lua binding for inet_pton.
 *
 * Converts an IP address string (argument 1) from presentation to network format.
 * It detects IPv6 if a colon (':') is present; otherwise, it treats the address as IPv4.
 * On success, it pushes the binary address on the Lua stack.
 * On failure, it pushes a failure indicator and an error message.
 *
 * param:     string txt presentation-format address
 * return[1]: string network-format address
 * return[2]: nil    failure indicator
 * return[2]: string error message
 *
 * @param L Lua state
 * @return int 1 on success; 2 on error
 */
auto l_pton(lua_State* const L) -> int
{
    auto const p = check_c_string(L, 1).data();
    bool const ipv6 = strchr(p, ':');

    size_t len;
    int af;
    char buffer[16];

    if (ipv6)
    {
        af = AF_INET6;
        len = 16;
    }
    else
    {
        af = AF_INET;
        len = 4;
    }

    switch (inet_pton(af, p, buffer))
    {
    case 1:
        lua_pushlstring(L, buffer, len);
        return 1;
    case 0:
        luaL_pushfail(L);
        push_string(L, "pton: bad address"sv);
        return 2;
    default: {
        auto const e = errno;
        luaL_pushfail(L);
        lua_pushfstring(L, "pton: %s", strerror(e));
        return 2;
    }
    }
}

/**
 * @brief Lua binding for raise – send a signal to the current thread.
 *
 * Sends the specified signal (argument 1) to the current thread using the standard C raise() function.
 * On failure, raises a Lua error with the string representation of errno.
 *
 * param:     integer sig  signal number to send
 * error:     raises a Lua error with the error message on failure
 *
 * @param L Lua state
 * @return int 0 on success; raises Lua error on failure
 */
auto l_raise(lua_State* const L) -> int
{
    auto const s = luaL_checkinteger(L, 1);
    luaL_argcheck(L, 0 <= s && s < NSIG, 1, "invalid signal number");
    if (0 != raise(static_cast<int>(s)))
    {
        auto const e = errno;
        return luaL_error(L, "raise: %s", strerror(e));
    }
    return 0;
}

/// setmodule(module): register the value lua_callback calls for every event,
/// as module(name, ...) (module.hpp). nil, or no argument, unregisters it.
/// Returns nothing.
auto l_setmodule(lua_State* const L) -> int
{
    lua_settop(L, 1);
    set_module(L);
    return 0;
}

/**
 * @brief Lua binding for isalnum(3)
 *
 * Checks if the given integer value corresponds to an alphanumeric character (A-Z, a-z, 0-9).
 * Values outside 0..255 (Unicode code points, for example) are never alphanumeric here;
 * isalnum(3) is undefined for them.
 *
 * param: integer c integer value of the character
 * return: boolean true for alphanumeric input
 *
 * @param L Lua state
 * @return int 1
 */
auto l_isalnum(lua_State* const L) -> int
{
    auto const i = luaL_checkinteger(L, 1);
    lua_pushboolean(L, 0 <= i && i <= UCHAR_MAX && isalnum(static_cast<int>(i)));
    return 1;
}

/**
 * @brief Initiate the shutdown process for the client.
 *
 * This will tear down the signal and stdin handlers for the process and
 * restore the terminal. Afterwards SIGINT, SIGTERM, SIGHUP and SIGTSTP take
 * their default actions, so a ^C ends a process that fails to exit.
 *
 * @param L Lua state
 * @return int 0
 */
auto l_shutdown(lua_State* const L) -> int
{
    App::from_lua(L)->shutdown();
    return 0;
}

/**
 * @brief Seconds on a monotonic clock
 *
 * The clock only moves forward and isn't changed by setting the system
 * time, so differences between readings are durations. Its zero is
 * arbitrary.
 *
 * return: number seconds, with fractions
 *
 * @param L Lua state
 * @return int 1
 */
auto l_monotime(lua_State* const L) -> int
{
    using namespace std::chrono;
    auto const now = duration<lua_Number>{steady_clock::now().time_since_epoch()};
    lua_pushnumber(L, now.count());
    return 1;
}

/**
 * @brief Lua binding for timespec_get(3)
 *
 * Gets the seconds and nanoseconds since the 1970 epoch.
 *
 * return: integer seconds
 * return: integer nanoseconds
 * raise:  error on failure
 *
 * @param L Lua state
 * @return int 2 on success; raises Lua error on failure
 */
auto l_time(lua_State* const L) -> int
{
    timespec now;
    if (TIME_UTC == timespec_get(&now, TIME_UTC))
    {
        lua_pushinteger(L, now.tv_sec);
        lua_pushinteger(L, now.tv_nsec);
        return 2;
    }
    else
    {
        return luaL_error(L, "timespec_get: failed");
    }
}

/// start_input(): resume reading the terminal after stop_input(). Does
/// nothing without a UI, after shutdown(), or while input is running.
auto l_start_input(lua_State* const L) -> int
{
    App::from_lua(L)->get_terminal().start_input();
    return 0;
}

/// stop_input(): stop reading the terminal and leave curses mode, for
/// example to hand the tty to a child. Does nothing without a UI, after
/// shutdown(), or while input is stopped.
auto l_stop_input(lua_State* const L) -> int
{
    App::from_lua(L)->get_terminal().stop_input();
    return 0;
}

/// set_title(text): set the terminal's window title, while the client has
/// the terminal. Control characters are dropped; C1 controls (U+0080 to
/// U+009F) are the caller's to remove.
auto l_set_title(lua_State* const L) -> int
{
    App::from_lua(L)->get_terminal().set_title(check_string_view(L, 1));
    return 0;
}

/// start_ui(): take over the terminal for a full-screen UI, and define the
/// ncurses global and the tty_width and tty_height globals. Until then a
/// program has no terminal, reads no input and leaves signals their default
/// actions, and print writes to stdout. Does nothing the second time, so a
/// program can call it whenever it loads.
auto l_start_ui(lua_State* const L) -> int
{
    auto const app = App::from_lua(L);
    if (app->get_terminal().is_open())
    {
        return 0;
    }
    app->start_ui();
    if (app->get_terminal().is_open()) // not after shutdown()
    {
        luaL_requiref(L, "ncurses", luaopen_myncurses, 1);
        lua_pop(L, 1);
        l_ncurses_resize(L);
    }
    return 0;
}

/// catch_signals(on): with on, SIGINT, SIGTERM and SIGHUP are delivered as
/// on_signal(name) instead of restoring the terminal and taking the default
/// action. Until shutdown(), which restores the defaults for good.
auto l_catch_signals(lua_State* const L) -> int
{
    luaL_checktype(L, 1, LUA_TBOOLEAN);
    App::from_lua(L)->set_catch_signals(lua_toboolean(L, 1));
    return 0;
}

/// write_private(path, content): create a file only its owner can read
/// and write it. An existing file is left alone and is an error.
///
/// return[1]: true on success
/// return[1]: nil on failure, with return[2] the error message
auto l_write_private(lua_State* const L) -> int
{
    // NUL-terminated at its size, for open and unlink
    auto const path = check_c_string(L, 1).data();
    auto const content = check_string_view(L, 2);

    // Return nil and "path: reason" for errno value e
    auto const fail = [L, path](int const e) -> int {
        luaL_pushfail(L);
        lua_pushfstring(L, "%s: %s", path, strerror(e));
        return 2;
    };

    auto const fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0)
    {
        return fail(errno);
    }
    std::size_t done = 0;
    while (done < content.size())
    {
        auto const n = write(fd, content.data() + done, content.size() - done);
        if (n < 0)
        {
            if (errno == EINTR)
            {
                continue;
            }
            auto const e = errno;
            close(fd);
            unlink(path);
            return fail(e);
        }
        done += static_cast<std::size_t>(n);
    }
    if (0 != close(fd))
    {
        auto const e = errno;
        unlink(path);
        return fail(e);
    }
    lua_pushboolean(L, 1);
    return 1;
}

/// replace_file(path, content[, private]): make path hold content, all or
/// nothing.
/// The content goes to a new file in the same directory, which is synced
/// and renamed over the old one, so a crash or full disk leaves the old
/// file or the new, never part of one. A symlink is followed, so the file
/// it names is replaced and the link stays. An existing file is replaced
/// only if it could be written in place, so a read-only file stays as it
/// is. Its mode carries over, and its owner and group where the process
/// may set them (the group alone for a member of it); a new file gets
/// 0666 less the umask. With private true, the file is 0600 instead,
/// new or not, so only its owner can read it.
///
/// return[1]: true on success
/// return[1]: nil on failure, with return[2] the error message
auto l_replace_file(lua_State* const L) -> int
{
    auto const given = check_c_string(L, 1).data();
    auto const content = check_string_view(L, 2);
    bool const private_ = lua_toboolean(L, 3);

    // the file a symlink names; a path to no file yet is taken as given
    std::string target = given;
    if (auto const resolved = realpath(given, nullptr))
    {
        target = resolved;
        std::free(resolved);
    }
    else if (errno != ENOENT)
    {
        luaL_pushfail(L);
        lua_pushfstring(L, "%s: %s", given, strerror(errno));
        return 2;
    }

    // Return nil and "path: reason" for errno value e
    auto const fail = [L, given](int const e) -> int {
        luaL_pushfail(L);
        lua_pushfstring(L, "%s: %s", given, strerror(e));
        return 2;
    };

    struct stat old;
    bool const existed = 0 == stat(target.c_str(), &old);
    if (not existed and errno != ENOENT)
    {
        return fail(errno);
    }
    // the rename needs only the directory: this keeps a read-only file so
    if (existed and 0 != access(target.c_str(), W_OK))
    {
        return fail(errno);
    }

    // a name no other writer has: O_EXCL retries on the rare clash. In
    // place of a file, it starts private: a reader who opened it before
    // fchmod gave it the old mode could read what is written after.
    mode_t const initial = existed or private_ ? 0600 : 0666;
    std::string temp;
    int fd = -1;
    for (int attempt = 0; fd < 0; attempt++)
    {
        temp = target + ".tmp." + std::to_string(getpid()) + "." + std::to_string(attempt);
        fd = open(temp.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, initial);
        if (fd < 0 and (errno != EEXIST or attempt == 100))
        {
            return fail(errno);
        }
    }

    auto const abandon = [&](int const e) -> int {
        close(fd);
        unlink(temp.c_str());
        return fail(e);
    };

    if (existed)
    {
        // best effort: only root may give a file away, and a member of a
        // group may give it that group
        if (0 != fchown(fd, old.st_uid, old.st_gid))
        {
            (void)fchown(fd, static_cast<uid_t>(-1), old.st_gid);
        }
        if (0 != fchmod(fd, private_ ? 0600 : old.st_mode & 07777))
        {
            return abandon(errno);
        }
    }

    std::size_t done = 0;
    while (done < content.size())
    {
        auto const n = write(fd, content.data() + done, content.size() - done);
        if (n < 0)
        {
            if (errno == EINTR)
            {
                continue;
            }
            return abandon(errno);
        }
        done += static_cast<std::size_t>(n);
    }
    if (0 != fsync(fd))
    {
        return abandon(errno);
    }
    if (0 != close(fd))
    {
        auto const e = errno;
        unlink(temp.c_str());
        return fail(e);
    }
    if (0 != rename(temp.c_str(), target.c_str()))
    {
        auto const e = errno;
        unlink(temp.c_str());
        return fail(e);
    }
    lua_pushboolean(L, 1);
    return 1;
}

luaL_Reg const applib_module[] = {
    {"isalnum", boundary<l_isalnum>},
    {"pton", boundary<l_pton>},
    {"raise", boundary<l_raise>},
    {"setmodule", boundary<l_setmodule>},
    {"shutdown", boundary<l_shutdown>},
    {"time", boundary<l_time>},
    {"monotime", boundary<l_monotime>},
    {"stop_input", boundary<l_stop_input>},
    {"start_input", boundary<l_start_input>},
    {"set_title", boundary<l_set_title>},
    {"catch_signals", boundary<l_catch_signals>},
    {"start_ui", boundary<l_start_ui>},
    {"write_private", boundary<l_write_private>},
    {"replace_file", boundary<l_replace_file>},
    {}
};

/// Replacement for the global print: joins its arguments with tabs, using
/// __tostring and __name as the standard print does. Without a UI it writes
/// the line to stdout; with one it passes the string to lua_callback "print".
auto l_print(lua_State* const L) -> int
{
    auto const n = lua_gettop(L); /* number of arguments */

    luaL_Buffer b;
    luaL_buffinit(L, &b);

    for (int i = 1; i <= n; i++)
    {
        (void)luaL_tolstring(L, i, nullptr); // leaves string on stack
        luaL_addvalue(&b); // consumes string
        if (i < n)
            luaL_addchar(&b, '\t');
    }

    // The result goes to the bottom: with no arguments, lua_replace(L, 1)
    // would pop it onto itself and leave nothing
    luaL_pushresult(&b);
    lua_insert(L, 1);
    lua_settop(L, 1);

    // Without a UI, print is plain output
    if (not App::from_lua(L)->get_terminal().is_open())
    {
        std::size_t len;
        auto const str = lua_tolstring(L, 1, &len);
        std::fwrite(str, 1, len, stdout);
        std::fputc('\n', stdout);
        std::fflush(stdout);
        return 0;
    }

    lua_callback(L, "print", 1);
    return 0;
}

/// Keep only the absolute entries of package[field] (path or cpath).
/// Lua's defaults end with ./?.lua, ./?/init.lua and ./?.so, and an entry
/// from LUA_PATH or LUA_CPATH may be relative too: each would find a module
/// in whatever directory snowcone was started from. An optional module that
/// isn't installed (rex_pcre2, mmdb) is looked for on every load, so a file
/// of that name planted there would run.
auto drop_relative_entries(lua_State* const L, char const* const field) -> void
{
    lua_getglobal(L, "package");
    lua_getfield(L, -1, field);
    std::string_view const path = lua_isstring(L, -1) ? lua_tostring(L, -1) : "";
    std::string kept;
    for (std::size_t start = 0; start <= path.size();)
    {
        auto end = path.find(';', start);
        if (end == std::string_view::npos)
        {
            end = path.size();
        }
        auto const entry = path.substr(start, end - start);
        if (entry.starts_with('/'))
        {
            if (not kept.empty())
            {
                kept += ';';
            }
            kept += entry;
        }
        start = end + 1;
    }
    lua_pop(L, 1);
    push_string(L, kept);
    lua_setfield(L, -2, field);
    lua_pop(L, 1);
}

} // end of lua support namespace

auto prepare_globals(lua_State* const L, int const argc, char const* const* const argv) -> void
{
    /* setup libraries */
    luaL_openlibs(L);
    drop_relative_entries(L, "path");
    drop_relative_entries(L, "cpath");

    luaL_requiref(L, "myopenssl", luaopen_myopenssl, 1);
    lua_pop(L, 1);

    luaL_requiref(L, "mybase64", luaopen_mybase64, 1);
    lua_pop(L, 1);

    luaL_requiref(L, "mytoml", luaopen_mytoml, 1);
    lua_pop(L, 1);

#ifdef GEOIP_FOUND
    luaL_requiref(L, "mygeoip", luaopen_mygeoip, 1);
    lua_pop(L, 1);
#endif

#ifdef LIBIDN_FOUND
    luaL_requiref(L, "mystringprep", luaopen_mystringprep, 1);
    lua_pop(L, 1);
#endif

#ifdef HUNSPELL_FOUND
    luaL_requiref(L, "myhunspell", luaopen_myhunspell, 1);
    lua_pop(L, 1);
#endif

    // The app's own functions, then each binding's
    luaL_newlib(L, applib_module);
    for (auto const lib : {dnslookup_lib, httpd_lib, message_lib, process_lib, session_lib, timer_lib})
    {
        luaL_setfuncs(L, lib, 0);
    }
    lua_pushinteger(L, SIGINT);
    lua_setfield(L, -2, "SIGINT");
    lua_pushinteger(L, SIGTSTP);
    lua_setfield(L, -2, "SIGTSTP");
    lua_setglobal(L, "snowcone");

    /* Overwrite the lualib print with the custom one */
    lua_pushcfunction(L, boundary<l_print>);
    lua_setglobal(L, "print");

    /* populate arg */
    lua_createtable(L, argc - 2, 2);
    for (int i = 0; i < argc; i++)
    {
        push_string(L, argv[i]);
        lua_rawseti(L, -2, i - 1);
    }
    lua_setglobal(L, "arg");
}
