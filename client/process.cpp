#include "process.hpp"

#include "net/errors.hpp"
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

#include <boost/asio.hpp>
#include <boost/process/v2/process.hpp>

#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cerrno>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

// The environment posix_spawn passes on; not every system's unistd.h declares it
extern char** environ;

namespace {

/// More than any operating system will accept as an argument list; this only
/// keeps an enormous table from turning into an enormous allocation.
constexpr lua_Integer max_arguments = 65'536;

/// The default limit on each of stdout and stderr
constexpr lua_Integer default_max_output = 16 * 1024 * 1024;

/// Far beyond any real limit; keeps the buffer limit plus one from overflowing
constexpr lua_Integer max_max_output = lua_Integer{1} << 40;

namespace process = boost::process::v2;

/// Throw the error number a posix_spawn function returned, if any
auto check_spawn(int const error, char const* const what) -> void
{
    if (error != 0)
    {
        throw boost::system::system_error{error, boost::system::system_category(), what};
    }
}

/// A signal's name, for the signals that commonly end a program; others
/// by number
auto signal_name(int const sig) -> std::string
{
    switch (sig)
    {
    case SIGABRT: return "SIGABRT";
    case SIGALRM: return "SIGALRM";
    case SIGBUS: return "SIGBUS";
    case SIGFPE: return "SIGFPE";
    case SIGHUP: return "SIGHUP";
    case SIGILL: return "SIGILL";
    case SIGINT: return "SIGINT";
    case SIGKILL: return "SIGKILL";
    case SIGPIPE: return "SIGPIPE";
    case SIGQUIT: return "SIGQUIT";
    case SIGSEGV: return "SIGSEGV";
    case SIGTERM: return "SIGTERM";
    case SIGUSR1: return "SIGUSR1";
    case SIGUSR2: return "SIGUSR2";
    default: return "signal " + std::to_string(sig);
    }
}

/// A descriptor that is closed when it goes out of scope
class UniqueFd
{
    int fd_ = -1;

public:
    UniqueFd() = default;
    UniqueFd(UniqueFd const&) = delete;
    auto operator=(UniqueFd const&) -> UniqueFd& = delete;
    ~UniqueFd()
    {
        if (fd_ != -1)
        {
            ::close(fd_);
        }
    }

    auto get() const -> int { return fd_; }
    auto reset(int const fd) -> void
    {
        UniqueFd old;
        old.fd_ = std::exchange(fd_, fd);
    }
    auto release() -> int { return std::exchange(fd_, -1); }
};

/// Make a pipe whose ends are both close-on-exec, so no other child
/// inherits them
auto cloexec_pipe(UniqueFd& read_end, UniqueFd& write_end) -> void
{
    int fds[2];
#ifdef __APPLE__
    // no pipe2; every spawn is on this thread, and POSIX_SPAWN_CLOEXEC_DEFAULT
    // covers the moment before the flag is set
    if (::pipe(fds) == -1)
    {
        throw boost::system::system_error{errno, boost::system::system_category(), "pipe"};
    }
    read_end.reset(fds[0]);
    write_end.reset(fds[1]);
    for (auto const fd : fds)
    {
        if (::fcntl(fd, F_SETFD, FD_CLOEXEC) == -1)
        {
            throw boost::system::system_error{errno, boost::system::system_category(), "fcntl"};
        }
    }
#else
    if (::pipe2(fds, O_CLOEXEC) == -1)
    {
        throw boost::system::system_error{errno, boost::system::system_category(), "pipe2"};
    }
    read_end.reset(fds[0]);
    write_end.reset(fds[1]);
#endif
}

/// posix_spawn's file actions and attributes, destroyed with this
struct SpawnSetup
{
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;

    SpawnSetup()
    {
        check_spawn(posix_spawn_file_actions_init(&actions), "posix_spawn_file_actions_init");
        if (auto const error = posix_spawnattr_init(&attr))
        {
            posix_spawn_file_actions_destroy(&actions);
            check_spawn(error, "posix_spawnattr_init");
        }
    }
    SpawnSetup(SpawnSetup const&) = delete;
    auto operator=(SpawnSetup const&) -> SpawnSetup& = delete;
    ~SpawnSetup()
    {
        posix_spawnattr_destroy(&attr);
        posix_spawn_file_actions_destroy(&actions);
    }
};

/**
 * @brief Start a program with posix_spawn, never fork.
 *
 * Boost.Process's launchers fork, and before forking they call notify_fork
 * on the io_context. Asio's resolver answers that by joining its threads,
 * so the launch, and the whole event loop with it, waits out every
 * getaddrinfo still running: as long as a minute while the DNS server is
 * unreachable.
 *
 * The child gets the pipe ends on 0-2 (stdin is shared with this process
 * when in is -1) and no other descriptor, the default SIGPIPE action (main
 * ignores SIGPIPE, and an ignored signal stays ignored across exec), an
 * empty signal mask, and, with group, a process group of its own.
 *
 * @param file a program name looked up in PATH, or a path
 * @param args arguments after argv[0], which is file
 * @return the child's process id
 */
auto spawn_child(
    std::string const& file,
    std::vector<std::string> const& args,
    int const in,
    int const out,
    int const err,
    bool const group
) -> pid_t
{
    SpawnSetup setup;

    if (in != -1)
    {
        check_spawn(posix_spawn_file_actions_adddup2(&setup.actions, in, STDIN_FILENO), "posix_spawn_file_actions_adddup2");
    }
    check_spawn(posix_spawn_file_actions_adddup2(&setup.actions, out, STDOUT_FILENO), "posix_spawn_file_actions_adddup2");
    check_spawn(posix_spawn_file_actions_adddup2(&setup.actions, err, STDERR_FILENO), "posix_spawn_file_actions_adddup2");

    short flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK;

    // Close everything else in the child: the httpd listener, connections,
    // and other children's pipes (a child holding another's stdin would keep
    // it from seeing end of file). Where neither way exists, the child
    // inherits whatever isn't close-on-exec, which includes the httpd
    // listener, its connections and files Lua opened.
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
    if (in == -1)
    {
        check_spawn(posix_spawn_file_actions_addinherit_np(&setup.actions, STDIN_FILENO), "posix_spawn_file_actions_addinherit_np");
    }
#elif defined(HAVE_POSIX_SPAWN_ADDCLOSEFROM)
    check_spawn(posix_spawn_file_actions_addclosefrom_np(&setup.actions, STDERR_FILENO + 1), "posix_spawn_file_actions_addclosefrom_np");
#endif

    sigset_t signals;
    sigemptyset(&signals);
    check_spawn(posix_spawnattr_setsigmask(&setup.attr, &signals), "posix_spawnattr_setsigmask");
    sigaddset(&signals, SIGPIPE);
    check_spawn(posix_spawnattr_setsigdefault(&setup.attr, &signals), "posix_spawnattr_setsigdefault");

    if (group)
    {
        flags |= POSIX_SPAWN_SETPGROUP;
        check_spawn(posix_spawnattr_setpgroup(&setup.attr, 0), "posix_spawnattr_setpgroup");
    }
    check_spawn(posix_spawnattr_setflags(&setup.attr, flags), "posix_spawnattr_setflags");

    std::vector<char*> argv;
    argv.reserve(args.size() + 2);
    argv.push_back(const_cast<char*>(file.c_str()));
    for (auto const& arg : args)
    {
        argv.push_back(const_cast<char*>(arg.c_str()));
    }
    argv.push_back(nullptr);

    pid_t pid;
    check_spawn(posix_spawnp(&pid, file.c_str(), &setup.actions, &setup.attr, argv.data(), environ), "posix_spawnp");
    return pid;
}

/// One child process, owned by its pending operations. While armed, the
/// callback runs once every operation has finished.
struct Exec
{
    lua_State* L; // main thread
    Callback callback;
    std::string file_; // as given, for messages

    boost::asio::writable_pipe stdin_;
    boost::asio::readable_pipe stdout_;
    boost::asio::readable_pipe stderr_;
    process::process proc_;

    bool group_;
    std::size_t max_output_;

    /// Count number of outstanding async operations.
    int stage_;

    int exit_code_ = -1;
    std::string stdin_text_;
    std::string stdout_text_;
    std::string stderr_text_;

    boost::system::error_code error_code_;
    std::string failure_; // why it failed: a launch error, a signal, or why stop() was called

    /// A process not yet started; four operations are counted with
    /// input (the stdin write) and three without
    Exec(lua_State* const L, boost::asio::io_context& io_context, std::string file, std::optional<std::string> input, bool const group, std::size_t const max_output)
        : L{L}
        , file_{std::move(file)}
        , stdin_{io_context}
        , stdout_{io_context}
        , stderr_{io_context}
        , proc_{io_context}
        , group_{group}
        , max_output_{max_output}
        , stage_{input ? 4 : 3}
        , stdin_text_{std::move(input).value_or(std::string{})}
    {
    }

    /// Kill the child, or its group, and close our ends of the pipes, so
    /// every pending operation finishes soon. The child is signaled only
    /// while it is unreaped (the exit status is stored as it is reaped), so
    /// its pid can't have been reused. A descendant that left the group
    /// keeps running, but we no longer wait on its output.
    auto stop() -> void
    {
        if (proc_.is_open() && process::process_is_running(proc_.native_exit_code()))
        {
            ::kill(group_ ? -proc_.id() : proc_.id(), SIGKILL);
        }
        boost::system::error_code ignored;
        stdin_.close(ignored);
        stdout_.close(ignored);
        stderr_.close(ignored);
    }

    /// Record why the process failed, keeping the first reason given: a
    /// child killed for its output was killed by a signal too
    auto record_failure(std::string message) -> void
    {
        if (failure_.empty())
        {
            failure_ = std::move(message);
        }
    }

    /// Record why the process failed and stop() it
    auto fail(std::string message) -> void
    {
        record_failure(std::move(message));
        stop();
    }

    /// Count one operation as finished. After the last, an armed process
    /// calls back: callback(nil, reason) after a failure (including a
    /// child killed by a signal), else callback(exit_code, stdout, stderr).
    auto complete() -> void
    {
        if (--stage_ == 0 && callback.armed())
        {
            callback.take(L);
            if (not failure_.empty())
            {
                luaL_pushfail(L);
                push_string(L, failure_);
                safecall(L, "process failure callback", 2);
            }
            else if (error_code_)
            {
                luaL_pushfail(L);
                push_string(L, "execute: " + file_ + ": " + describe_error(error_code_));
                safecall(L, "process failure callback", 2);
            }
            else
            {
                lua_pushinteger(L, exit_code_);
                push_string(L, stdout_text_);
                push_string(L, stderr_text_);
                safecall(L, "process complete callback", 3);
            }
        }
    }

    /// Read one output stream to EOF. The buffer holds one byte more than
    /// the limit: a read that fills it ends without error (EOF would be
    /// one), and means the limit was passed.
    auto read(boost::asio::readable_pipe& pipe, std::string& text, std::shared_ptr<Exec> const& self) -> void
    {
        boost::asio::async_read(
            pipe,
            boost::asio::dynamic_buffer(text, max_output_ + 1),
            [self](boost::system::error_code const ec, std::size_t) {
                if (not ec)
                {
                    self->fail("execute: output exceeded " + std::to_string(self->max_output_) + " bytes");
                }
                self->complete();
            }
        );
    }
};

/// Make the pipes, launch the child (looking file up in PATH when it has no
/// directory) and start the stdin write, the output reads and the exit wait.
/// A launch error is reported through a posted complete(), never inline.
auto start(std::shared_ptr<Exec> const& self, boost::asio::io_context& io_context, std::vector<std::string> const& args, bool const has_input) -> void
{
    try {
        // The child's ends close when this scope ends, so the parent's
        // reads see end of file once the child (and anything it started
        // that kept them) has exited.
        UniqueFd in_child, in_parent, out_parent, out_child, err_parent, err_child;
        if (has_input)
        {
            cloexec_pipe(in_child, in_parent);
            self->stdin_.assign(in_parent.get());
            in_parent.release(); // only once the pipe owns it
        }
        cloexec_pipe(out_parent, out_child);
        self->stdout_.assign(out_parent.get());
        out_parent.release();
        cloexec_pipe(err_parent, err_child);
        self->stderr_.assign(err_parent.get());
        err_parent.release();

        auto const pid = spawn_child(self->file_, args, in_child.get(), out_child.get(), err_child.get(), self->group_);
        try {
            self->proc_ = process::process{io_context.get_executor(), pid};
        } catch (...) {
            // Linux's pidfd_open can fail; don't leave an unwatched child
            // the group exists once posix_spawn returns
            ::kill(self->group_ ? -pid : pid, SIGKILL);
            while (::waitpid(pid, nullptr, 0) == -1 && errno == EINTR) {}
            throw;
        }
    } catch (boost::system::system_error const& e) {
        self->stop();
        // The program's name, not the step: what went wrong is in the
        // message ("No such file or directory" from posix_spawnp, say)
        self->record_failure("execute: " + self->file_ + ": " + describe_error(e.code()));
        self->stage_ = 1;
        // Not inline: the caller hasn't returned to Lua yet
        boost::asio::post(io_context, [self] { self->complete(); });
        return;
    }

    if (has_input)
    {
        boost::asio::async_write(
            self->stdin_,
            boost::asio::buffer(self->stdin_text_),
            [self](boost::system::error_code, std::size_t) {
                boost::system::error_code ec; // ignored
                self->stdin_.close(ec);
                self->complete();
            }
        );
    }

    self->read(self->stdout_, self->stdout_text_, self);
    self->read(self->stderr_, self->stderr_text_, self);

    self->proc_.async_wait(
        [self](boost::system::error_code const err, int const exit_code) {
            self->error_code_ = err;
            self->exit_code_ = exit_code;
            // Boost reports a signal's number as the exit code; the raw
            // status, stored before this runs, tells the two apart
            if (auto const status = self->proc_.native_exit_code(); not err && WIFSIGNALED(status))
            {
                self->record_failure("execute: " + self->file_ + ": killed by " + signal_name(WTERMSIG(status)));
            }
            self->complete();
        }
    );
}

} // namespace

template <>
char const* const udata_name<std::weak_ptr<Exec>> = "process";

namespace {

/// handle:cancel(): drop the callback so it never runs, kill the child (its
/// group when started with group), and stop reading its output. Does
/// nothing once the process has finished or been canceled. Returns nothing.
auto l_cancel(lua_State* const L) -> int
{
    if (auto const exec = check_weak_handle<Exec>(L, 1))
    {
        if (exec->callback.armed())
        {
            exec->callback.disarm(L);
            exec->stop();
        }
    }
    return 0;
}

luaL_Reg const Methods[]{
    {"cancel", boundary<l_cancel>},
    {}
};

auto l_execute(lua_State* const L) -> int
{
    // Validate everything with raw access before any C++ object exists, so
    // nothing below can raise while the argument vector is live.

    // 1. Path to executable
    auto const file = check_c_string(L, 1);

    // 2. array of command arguments: strings, or numbers, as luaL_checkstring
    // accepts. Callers convert anything else with tostring themselves.
    luaL_checktype(L, 2, LUA_TTABLE);
    auto const n = static_cast<lua_Integer>(lua_rawlen(L, 2));
    luaL_argcheck(L, n <= max_arguments, 2, "too many arguments");
    for (lua_Integer i = 1; i <= n; i++)
    {
        auto const type = lua_rawgeti(L, 2, i);
        if (type != LUA_TSTRING && type != LUA_TNUMBER)
        {
            return luaL_error(L, "execute: argument %d is a %s, not a string", static_cast<int>(i), luaL_typename(L, -1));
        }
        std::size_t len;
        auto const str = lua_tolstring(L, -1, &len); // converts only this copy
        if (has_nul({str, len}))
        {
            return luaL_error(L, "execute: argument %d contains a NUL byte", static_cast<int>(i));
        }
        lua_pop(L, 1);
    }

    // 3. completion handler
    luaL_checkany(L, 3);

    // 4. options: input, group, max_output
    std::optional<std::string_view> input;
    bool group = false;
    lua_Integer max_output = default_max_output;
    if (not lua_isnoneornil(L, 4))
    {
        luaL_checktype(L, 4, LUA_TTABLE);
        lua_pushnil(L);
        while (lua_next(L, 4))
        {
            // with its length, so a NUL in a key can't truncate it to a known one
            auto const key = to_string_view(L, -2).value_or(std::string_view{});
            if (key == "input")
            {
                luaL_argcheck(L, lua_type(L, -1) == LUA_TSTRING, 4, "input must be a string");
                // The table keeps the string alive until it is copied below
                std::size_t len;
                auto const str = lua_tolstring(L, -1, &len);
                input.emplace(str, len);
            }
            else if (key == "group")
            {
                luaL_argcheck(L, lua_type(L, -1) == LUA_TBOOLEAN, 4, "group must be a boolean");
                group = lua_toboolean(L, -1);
            }
            else if (key == "max_output")
            {
                luaL_argcheck(L, lua_isinteger(L, -1), 4, "max_output must be an integer");
                max_output = lua_tointeger(L, -1);
                luaL_argcheck(L, 0 <= max_output && max_output <= max_max_output, 4, "max_output out of range");
            }
            else
            {
                return luaL_argerror(L, 4, "unknown option");
            }
            lua_pop(L, 1);
        }
        // A child in its own group is stopped if it reads the terminal
        luaL_argcheck(L, not group || input, 4, "group needs input");
    }

    std::vector<std::string> args;
    args.reserve(n);
    for (lua_Integer i = 1; i <= n; i++)
    {
        lua_rawgeti(L, 2, i);
        std::size_t len;
        auto const str = lua_tolstring(L, -1, &len);
        args.emplace_back(str, len);
        lua_pop(L, 1);
    }

    auto& io_context = get_io_context(L);
    auto const exec = std::make_shared<Exec>(
        main_thread(L),
        io_context,
        std::string{file},
        input ? std::optional<std::string>{*input} : std::nullopt,
        group,
        static_cast<std::size_t>(max_output)
    );
    push_weak_handle<Exec>(L, exec, Methods);
    exec->callback.arm(L, 3);

    start(exec, io_context, args, input.has_value());
    return 1;
}

} // namespace

luaL_Reg const process_lib[]{
    {"execute", boundary<l_execute>},
    {}
};
