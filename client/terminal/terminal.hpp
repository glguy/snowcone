#pragma once
/**
 * @file terminal.hpp
 * @brief The full-screen terminal: curses mode, and reading its input
 */

#include <boost/asio.hpp>

#include <string_view>

struct lua_State;

/**
 * @brief The terminal, once a program takes it for a full-screen UI.
 *
 * Until open() it is untouched: no curses mode, no input read. Once open,
 * it reads keys, mouse and focus events, and bracketed pastes, and delivers
 * them to Lua's on_key (by the names in keys.hpp), on_mouse, on_wheel,
 * on_focus and on_paste, until input is stopped (to hand the tty to a
 * child, say) or the terminal is closed for good. Signals are the App's; it tells the terminal what they mean
 * for it.
 *
 * Lua may change its state from inside a callback, while the reader that
 * called it is still running, so the reader checks after every wake-up and
 * every callback rather than relying on cancel().
 */
class Terminal
{
    boost::asio::io_context& io_context_;
    lua_State* const L_;
    boost::asio::posix::stream_descriptor stdin_poll_;

    bool open_ = false; // open() has set up the terminal; never cleared
    bool closed_ = false; // close() has restored it; never cleared
    bool running_ = false; // run() has been called: readers may start
    bool input_running_ = false; // from open(), or since start_input()
    unsigned input_generation_ = 0; // a reader exits once it changes
    bool resize_pending_ = false; // a resize arrived while input was stopped

public:
    /// An untouched terminal; L is the main Lua thread
    Terminal(boost::asio::io_context& io_context, lua_State* L);
    ~Terminal();
    Terminal(Terminal const&) = delete;
    auto operator=(Terminal const&) -> Terminal& = delete;

    /// Set up curses mode, bracketed paste and focus reporting, and start
    /// input (a reader starts once run() has been called). Does nothing if
    /// already open or closed.
    auto open() -> void;

    /// Whether open() has taken the terminal; stays true after close()
    auto is_open() const -> bool
    {
        return open_;
    }

    /// Whether keys are being read: open, not closed, and not stopped
    auto input_running() const -> bool
    {
        return input_running_;
    }

    /// The event loop is about to run: start reading if input is running
    auto run() -> void;

    /// Start reading the terminal. Does nothing unless open, if input is
    /// already running, or after close(). A resize that arrived while input
    /// was stopped is handled once the caller returns to the event loop.
    auto start_input() -> void;

    /// Stop reading the terminal, leave curses mode and turn off bracketed
    /// paste and focus reporting, for example to hand the tty to a child
    /// process, which would read both as keys. Takes effect at once, even from inside an
    /// input callback: no further key is read or delivered. Does nothing
    /// unless open, while input is stopped, or after close().
    auto stop_input() -> void;

    /// Set the window title and icon name (OSC 0), dropping control
    /// characters, which would end the sequence early. Only while input is
    /// running: not while a child has the tty.
    auto set_title(std::string_view title) -> void;

    /// The terminal changed size (SIGWINCH), or the process continued
    /// (SIGCONT): redraw now, or once input restarts
    auto resized() -> void;

    /// About to stop the process (SIGTSTP): put the terminal back
    auto before_stop() -> void;

    /// Continued after before_stop(): take the terminal again; resized()
    /// follows with SIGCONT
    auto after_continue() -> void;

    /// Stop input for good and restore the terminal
    auto close() -> void;

    /**
     * @brief Leave curses mode and turn off bracketed paste and focus
     * reporting, if any Terminal ever took the terminal.
     *
     * Safe to repeat, and from anywhere: it uses only process-wide state
     * and allocates nothing, so App::fatal and the Lua panic handler may
     * call it.
     */
    static auto restore() -> void;

private:
    /// Read keys while generation is current and the terminal isn't closed
    auto reader(unsigned generation) -> boost::asio::awaitable<void>;
    /// Start a reader for a new input generation, retiring any old one
    auto spawn_reader() -> void;
    /// Have curses pick up the new size, update tty_width and tty_height,
    /// and call on_resize
    auto resize() -> void;
};
