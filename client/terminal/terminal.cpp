#include "terminal/terminal.hpp"

#include "completion.hpp"
#include "module.hpp"
#include "myncurses.h"
#include "safecall.hpp"
#include "terminal/bracketed_paste.hpp"
#include "terminal/keys.hpp"
#include "terminal/paste.hpp"

#include <luahelpers/strings.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <ncurses.h>

#include <clocale>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cwchar>
#include <memory>
#include <string>
#include <utility>

#include <poll.h>
#include <sys/ioctl.h>
#include <unistd.h>

namespace {

/// Set by open(). Until then there is no terminal state to restore, and
/// escape sequences would only pollute stdout.
bool uses_terminal = false;

/// A left click: on_mouse(y, x, shifted)
auto do_mouse(lua_State* const L, int const y, int const x, bool const shifted) -> void
{
    lua_pushinteger(L, y);
    lua_pushinteger(L, x);
    lua_pushboolean(L, shifted);
    lua_callback(L, "on_mouse", 3);
}

/// A wheel notch: on_wheel(y, x, delta), delta 1 for up and -1 for down
auto do_wheel(lua_State* const L, int const y, int const x, int const delta) -> void
{
    lua_pushinteger(L, y);
    lua_pushinteger(L, x);
    lua_pushinteger(L, delta);
    lua_callback(L, "on_wheel", 3);
}

/// A key, by its name (keys.hpp): on_key(name). Without a working
/// callback, ^C raises SIGINT so the program can still be interrupted.
auto do_key(lua_State* const L, std::string const& name) -> void
{
    push_string(L, name);
    auto const success = lua_callback(L, "on_key", 1);
    if (not success and name == "C-c")
    {
        raise(SIGINT);
    }
}

/// The terminal gained or lost focus: on_focus(focused)
auto do_focus(lua_State* const L, bool const focused) -> void
{
    lua_pushboolean(L, focused);
    lua_callback(L, "on_focus", 1);
}

/// The name of an ncurses special key (keys.hpp)
auto special_key_name(int const key) -> std::string
{
    switch (key)
    {
    case KEY_UP: return "up";
    case KEY_DOWN: return "down";
    case KEY_LEFT: return "left";
    case KEY_RIGHT: return "right";
    case KEY_HOME: return "home";
    case KEY_END: return "end";
    case KEY_PPAGE: return "pageup";
    case KEY_NPAGE: return "pagedown";
    case KEY_IC: return "insert";
    case KEY_DC: return "delete";
    case KEY_BACKSPACE: return "backspace";
    case KEY_ENTER: return "enter";
    case KEY_BTAB: return "S-tab";
    case KEY_SR: return "S-up";
    case KEY_SF: return "S-down";
    case KEY_SLEFT: return "S-left";
    case KEY_SRIGHT: return "S-right";
    case KEY_SHOME: return "S-home";
    case KEY_SEND: return "S-end";
    case KEY_SPREVIOUS: return "S-pageup";
    case KEY_SNEXT: return "S-pagedown";
    case KEY_SIC: return "S-insert";
    case KEY_SDC: return "S-delete";
    default: break;
    }
    if (KEY_F(1) <= key && key <= KEY_F(63))
    {
        // the sequence terminfo gives for it says which modifiers made it
        if (auto const seq = std::unique_ptr<char, decltype(&std::free)>{keybound(key, 0), &std::free})
        {
            if (auto named = keys::of_function_sequence(seq.get()))
            {
                return *std::move(named);
            }
        }
        return "f" + std::to_string(key - KEY_F0);
    }
    if (auto const name = keyname(key))
    {
        if (auto extended = keys::of_extended(name))
        {
            return *std::move(extended);
        }
        return name;
    }
    return "key-" + std::to_string(key);
}

/// A complete bracketed paste: on_paste(text)
auto do_paste(lua_State* const L, std::string_view const paste) -> void
{
    push_string(L, paste);
    lua_callback(L, "on_paste", 1);
}

/// A paste over the limit is dropped whole: on_paste(nil, size)
auto do_paste_discarded(lua_State* const L, std::size_t const size) -> void
{
    lua_pushnil(L);
    lua_pushinteger(L, static_cast<lua_Integer>(size));
    lua_callback(L, "on_paste", 2);
}

/// A paste being read. Keypad mode is off meanwhile, so the end marker
/// arrives as raw bytes; this turns it back on however the reader ends, so
/// the next reader decodes keys again.
struct PasteMode
{
    bool on = false;
    PasteBuffer buffer;

    /// A paste began: read raw bytes until its end marker
    auto start() -> void
    {
        on = true;
        keypad(stdscr, FALSE);
    }

    /// The paste was delivered or dropped: forget it and decode keys again
    auto stop() -> void
    {
        on = false;
        buffer.clear();
        keypad(stdscr, TRUE);
    }

    /// Restores keypad mode if the reader ends mid-paste
    ~PasteMode()
    {
        if (on)
        {
            keypad(stdscr, TRUE);
        }
    }
};

} // namespace

Terminal::Terminal(boost::asio::io_context& io_context, lua_State* const L)
    : io_context_{io_context}
    , L_{L}
    , stdin_poll_{io_context}
{
}

Terminal::~Terminal()
{
    // stdin is never closed: a closed fd 0 would be reused by the next socket
    // or pipe while ncurses still reads it
    stdin_poll_.release();
}

auto Terminal::restore() -> void
{
    if (uses_terminal)
    {
        endwin();
        BracketedPaste::disable();
    }
}

auto Terminal::open() -> void
{
    if (open_ || closed_)
    {
        return;
    }
    // Registered only now: on Linux every fork for a child process
    // re-registers it with epoll, which fails for /dev/null or a file
    stdin_poll_.assign(STDIN_FILENO);
    open_ = true;
    uses_terminal = true;
    input_running_ = true;

    // The character encoding alone: Lua writes and compares numbers and text
    // by the other categories
    setlocale(LC_CTYPE, "");
    initscr();
    start_color();
    use_default_colors();
    raw(); // pass through all the keys
    noecho(); // no echo input to screen
    nonl(); // no newline on pressing return
    curs_set(0); // no cursor
    mousemask(BUTTON1_CLICKED | BUTTON4_PRESSED | BUTTON5_PRESSED | BUTTON_SHIFT, nullptr);
    set_escdelay(25);
    nodelay(stdscr, TRUE); // nonblocking input reads
    intrflush(stdscr, FALSE);
    keypad(stdscr, TRUE); // process keyboard input escape sequences
    BracketedPaste::install();
    BracketedPaste::enable();

    if (running_)
    {
        spawn_reader();
    }
}

auto Terminal::run() -> void
{
    running_ = true;
    if (input_running_)
    {
        spawn_reader();
    }
}

auto Terminal::spawn_reader() -> void
{
    boost::asio::co_spawn(io_context_, reader(++input_generation_), rethrow);
}

auto Terminal::start_input() -> void
{
    if (not open_ || closed_ || input_running_)
    {
        return;
    }
    input_running_ = true;
    BracketedPaste::enable();
    if (running_)
    {
        spawn_reader();
    }

    if (resize_pending_)
    {
        resize_pending_ = false;
        // Not inline: the caller is in the middle of a Lua call
        boost::asio::post(io_context_, [this] { resized(); });
    }
}

auto Terminal::stop_input() -> void
{
    if (not open_ || closed_ || not input_running_)
    {
        return;
    }
    input_running_ = false;
    ++input_generation_;
    boost::system::error_code ignored;
    stdin_poll_.cancel(ignored);
    endwin();
    BracketedPaste::disable();
}

auto Terminal::set_title(std::string_view const title) -> void
{
    if (not input_running_)
    {
        return;
    }
    std::fputs("\x1b]0;", stdout);
    for (auto const c : title)
    {
        auto const u = static_cast<unsigned char>(c);
        if (u >= 0x20 && u != 0x7f)
        {
            std::fputc(u, stdout);
        }
    }
    std::fputc('\a', stdout);
    std::fflush(stdout);
}

auto Terminal::resized() -> void
{
    // While input is stopped a child process may own the tty, so curses
    // must not touch it; start_input() catches up
    if (input_running_)
    {
        resize();
    }
    else if (not closed_)
    {
        resize_pending_ = true;
    }
}

auto Terminal::before_stop() -> void
{
    if (input_running_)
    {
        endwin();
        BracketedPaste::disable();
    }
}

auto Terminal::after_continue() -> void
{
    if (input_running_)
    {
        BracketedPaste::enable();
    }
}

/// Pending waits are canceled, and the reader also checks the flag, which
/// covers a reader that isn't waiting right now (the caller may be one of
/// its callbacks).
auto Terminal::close() -> void
{
    closed_ = true;
    input_running_ = false;
    boost::system::error_code ignored;
    stdin_poll_.cancel(ignored);
    restore();
}

auto Terminal::resize() -> void
{
    endwin();
    refresh();
    // Setting the size globals can run a __newindex metamethod
    lua_pushcfunction(L_, [](lua_State* const L) -> int {
        l_ncurses_resize(L);
        return 0;
    });
    safecall(L_, "resize", 0);
    lua_callback(L_, "on_resize", 0);
}

/// Whether a descriptor is readable only because its input has ended: the
/// terminal has hung up, or a pipe has closed
static auto at_end(int const fd) -> bool
{
    pollfd p{.fd = fd, .events = POLLIN, .revents = 0};
    if (::poll(&p, 1, 0) != 1 || not(p.revents & (POLLIN | POLLHUP | POLLERR)))
    {
        return false;
    }
    int waiting = 0;
    return ::ioctl(fd, FIONREAD, &waiting) == -1 || waiting == 0;
}

/// Decodes bracketed pastes, mouse and focus events, Alt-modified keys and
/// multibyte characters
auto Terminal::reader(unsigned const generation) -> boost::asio::awaitable<void>
{
    auto const L = L_;
    PasteMode paste;
    mbstate_t mbstate{};

    // Any callback may stop input or close the terminal, and a later
    // start_input() makes a new generation; this reader must then not read
    // another key
    auto const live = [this, generation] {
        return not closed_ && generation == input_generation_;
    };

    // Esc before a key is Meta on the key after it, however many bytes
    // that takes to arrive
    bool meta = false;
    auto const key = [L, &meta](std::string const& name) {
        auto const was_meta = std::exchange(meta, false);
        do_key(L, was_meta ? keys::with_meta(name) : name);
    };

    for (;;)
    {
        auto const [ec] = co_await stdin_poll_.async_wait(stdin_poll_.wait_read, boost::asio::as_tuple(boost::asio::use_awaitable));
        if (not live() || is_stop(ec))
        {
            co_return;
        }
        if (ec)
        {
            throw boost::system::system_error{ec};
        }
        bool any = false;
        for (int code; live() && (code = getch(), ERR != code);)
        {
            any = true;
            if (paste.on)
            {
                // Keypad mode is off, so anything above a byte (KEY_RESIZE)
                // didn't come from the terminal
                if (code <= 0xff && paste.buffer.add(static_cast<char>(code)))
                {
                    if (paste.buffer.discarding())
                    {
                        auto const size = paste.buffer.size();
                        paste.stop();
                        do_paste_discarded(L, size);
                    }
                    else
                    {
                        auto const text = std::move(paste.buffer.text());
                        paste.stop();
                        do_paste(L, text);
                    }
                }
                continue;
            }

            // An Esc after Esc is the key, with Meta
            if (code == '\x1b' && not meta)
            {
                auto const next = getch();
                if (ERR == next || BracketedPaste::start_paste == next || BracketedPaste::focus_gained == next ||
                    BracketedPaste::focus_lost == next || KEY_MOUSE == next)
                {
                    // Not Meta: a plain Esc, then any event as usual
                    if (ERR != next)
                    {
                        ungetch(next);
                    }
                    key("esc");
                }
                else
                {
                    ungetch(next);
                    meta = true;
                }
            }
            else if (KEY_MOUSE == code)
            {
                meta = false;
                MEVENT ev;
                if (OK == getmouse(&ev))
                {
                    if (ev.bstate & BUTTON1_CLICKED)
                    {
                        do_mouse(L, ev.y, ev.x, ev.bstate & BUTTON_SHIFT);
                    }
                    else if (ev.bstate & BUTTON4_PRESSED)
                    {
                        do_wheel(L, ev.y, ev.x, 1);
                    }
                    else if (ev.bstate & BUTTON5_PRESSED)
                    {
                        do_wheel(L, ev.y, ev.x, -1);
                    }
                }
            }
            else if (BracketedPaste::start_paste == code)
            {
                meta = false;
                paste.start();
            }
            else if (BracketedPaste::focus_gained == code || BracketedPaste::focus_lost == code)
            {
                meta = false;
                do_focus(L, BracketedPaste::focus_gained == code);
            }
            else if (KEY_RESIZE == code)
            {
                // Queued by ncurses when resize() finds a new size, which
                // it has reported already
            }
            else if (code > 0xff)
            {
                key(special_key_name(code));
            }
            else if (isascii(code))
            {
                key(keys::of_code_point(static_cast<char32_t>(code)));
            }
            else
            {
                // A byte past ASCII, decoded by mbrtowc in the locale
                // open() set. Fed a byte at a time, it keeps a partial
                // sequence in mbstate and returns (size_t)-2 until the
                // last byte, then 1. It returns (size_t)-1 for a byte that
                // can't continue the sequence. Never 0: NUL is ASCII. Its
                // wchar_t is taken to be the Unicode code point, as it is
                // in a UTF-8 locale on glibc and macOS, and to be a valid
                // one: both decoders reject overlong forms, surrogates and
                // anything past U+10FFFF.
                char const c = code;
                wchar_t wide;
                size_t const r = mbrtowc(&wide, &c, 1, &mbstate);
                if (r == (size_t)-1)
                {
                    // After EILSEQ the state is unspecified
                    mbstate = {};
                    meta = false;
                }
                else if (r < (size_t)-2)
                {
                    key(keys::of_code_point(static_cast<char32_t>(wide)));
                }
                continue;
            }

            // Any other key interrupts a partial multibyte sequence
            mbstate = {};
        }
        // At the end of input every wait completes at once with no key
        if (not live() || (not any && at_end(STDIN_FILENO)))
        {
            co_return;
        }
    }
}
