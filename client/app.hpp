#pragma once
/**
 * @file app.hpp
 * @author Eric Mertens (emertens@gmail.com)
 * @brief The application: the event loop, the Lua state, the terminal and
 * signals, and the lifecycle that ties them together
 */

#include "terminal/terminal.hpp"

#include <boost/asio.hpp>

#include <string_view>

struct lua_State;

/// An io_context whose pending handlers can be destroyed before the context
/// itself, so ~App can do that while Lua is still open.
struct IoContext : boost::asio::io_context
{
    using boost::asio::io_context::io_context;

    /// Destroy every handler not yet invoked, leaving the services in place
    /// so I/O objects can still be destroyed afterwards. The destructor
    /// repeats this harmlessly.
    using boost::asio::execution_context::shutdown;
};

/// The process's event loop, Lua state, terminal and signals. Exactly one
/// exists; Lua finds it through App::from_lua.
class App
{
    IoContext io_context;
    lua_State* const L;
    Terminal terminal;
    boost::asio::signal_set signals;
    char const* main_source;

    // Lifecycle state. Lua may change it from inside a callback, while the
    // coroutine that called it is still running, so the coroutines check it
    // after every wake-up and every callback rather than relying on cancel().
    bool shutting_down = false; // set by shutdown(); never cleared
    bool started = false; // startup() is running the event loop
    bool catch_signals = false; // SIGINT, SIGTERM and SIGHUP go to on_signal

public:
    /// Create the io_context and the Lua state, registering this App in the
    /// state's registry. Nothing is loaded yet: see prepare_globals and
    /// reload. Calls fatal() if the Lua state can't be allocated.
    /// @param filename The main Lua file; must outlive the App
    App(char const* filename);
    ~App();

    /// The App that created L (or L's main thread); null if there is none
    static auto from_lua(lua_State*) -> App*;

    /// Run the event loop until it has no work left, starting the UI's
    /// coroutines if start_ui() ran during loading. With a UI there is always
    /// work until shutdown(); a script ends once its last resource finishes.
    /// An exception escaping a top-level coroutine propagates out of it.
    auto startup() -> void;
    auto shutdown() -> void;
    /// Load and run the main file. Returns whether it loaded; an error while
    /// running it is reported through safecall and counted by
    /// safecall_failures(), which makes the exit status a failure.
    auto reload() -> bool;

    /// The event loop every I/O object should use
    auto get_context() -> boost::asio::io_context&
    {
        return io_context;
    }

    /// The main Lua thread, where callbacks run
    auto get_lua() const -> lua_State*
    {
        return L;
    }

    /// The terminal: untouched until start_ui()
    auto get_terminal() -> Terminal&
    {
        return terminal;
    }

    /// Set up the terminal for a full-screen UI and start reading keys and
    /// handling signals. Until then a program has no terminal state, reads
    /// no input, and leaves every signal its default action. One-way: does
    /// nothing if the UI is already up, or after shutdown().
    auto start_ui() -> void;

    /// Deliver SIGINT, SIGTERM and SIGHUP to Lua's on_signal rather than
    /// restoring the terminal and taking the default action. Until
    /// shutdown(), which hands every signal but SIGUSR1 and SIGWINCH back
    /// to its default action.
    auto set_catch_signals(bool const on) -> void
    {
        catch_signals = on;
    }

    /**
     * @brief Restore the terminal, report a fatal error, and exit.
     *
     * Destructors are deliberately skipped: unwinding App with work still
     * pending in the io_context is not safe.
     *
     * It may be called at any point, including from App's constructor before
     * the Lua state exists or the UI has started, and from main's handler
     * for an exception that may be std::bad_alloc. So it must use only
     * process-wide state (no App instance, no Lua state), touch the terminal
     * only once start_ui has taken it (Terminal::restore checks), and not
     * allocate.
     */
    [[noreturn]] static auto fatal(std::string_view message) -> void;

private:
    auto signal_thread() -> boost::asio::awaitable<void>;
    auto suspend() -> void;
    auto terminate_signal(int sig) -> void;
};
