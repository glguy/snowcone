// Runs the client on a pseudo-terminal: tests/terminal/*.lua report what
// the client's terminal layer delivers, one line per event on descriptor 3,
// and these tests compare that with the bytes they typed. libvterm keeps
// the screen the client draws, for the tests of what it shows.

#include <gtest/gtest.h>

#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#include <vterm.h>

#if __has_include(<pty.h>)
#include <pty.h>
#else
#include <util.h>
#endif

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <mutex>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <system_error>
#include <thread>
#include <vector>

extern char** environ;

namespace {

using namespace std::chrono_literals;
using steady = std::chrono::steady_clock;

auto check(int const result, char const* const what) -> int
{
    if (result == -1)
    {
        throw std::system_error{errno, std::generic_category(), what};
    }
    return result;
}

auto set_cloexec(int const fd) -> void
{
    check(::fcntl(fd, F_SETFD, FD_CLOEXEC), "fcntl");
}

#ifdef __APPLE__
constexpr char const* utf8_locale = "LC_ALL=en_US.UTF-8";
#else
constexpr char const* utf8_locale = "LC_ALL=C.UTF-8";
#endif

/// A script in tests/terminal
auto script(std::string_view const name) -> std::string
{
    return std::string{TERMINAL_SCRIPTS} + "/" + std::string{name};
}

/// The environment for the client: this one (PATH lets the sanitizers find
/// their symbolizer, LUA_PATH finds Penlight) without what would change the
/// terminal or the configuration, then the given settings
auto client_environment(std::vector<std::string> const& extra) -> std::vector<std::string>
{
    std::vector<std::string> result;
    for (auto e = environ; *e; ++e)
    {
        std::string_view const entry{*e};
        auto const name = entry.substr(0, entry.find('='));
        if (name != "TERM" && name != "TERMINFO" && name != "LINES" && name != "COLUMNS" && name != "LANG"
            && not name.starts_with("LC_") && name != "HOME" && not name.starts_with("XDG_"))
        {
            result.emplace_back(entry);
        }
    }
    result.emplace_back("TERM=xterm-256color");
    result.emplace_back(utf8_locale);
    result.emplace_back("HOME=/nonexistent");
    result.insert(result.end(), extra.begin(), extra.end());
    return result;
}

/// The text of a cell as UTF-8
auto cell_text(VTermScreenCell const& cell) -> std::string
{
    std::string result;
    for (int i = 0; i < VTERM_MAX_CHARS_PER_CELL && cell.chars[i] != 0; ++i)
    {
        auto const c = cell.chars[i];
        if (c < 0x80)
        {
            result += static_cast<char>(c);
        }
        else if (c < 0x800)
        {
            result += static_cast<char>(0xc0 | c >> 6);
            result += static_cast<char>(0x80 | (c & 0x3f));
        }
        else if (c < 0x10000)
        {
            result += static_cast<char>(0xe0 | c >> 12);
            result += static_cast<char>(0x80 | (c >> 6 & 0x3f));
            result += static_cast<char>(0x80 | (c & 0x3f));
        }
        else
        {
            result += static_cast<char>(0xf0 | c >> 18);
            result += static_cast<char>(0x80 | (c >> 12 & 0x3f));
            result += static_cast<char>(0x80 | (c >> 6 & 0x3f));
            result += static_cast<char>(0x80 | (c & 0x3f));
        }
    }
    return result.empty() ? " " : result;
}

/// snowcone running a script on a terminal of its own
class Terminal
{
    pid_t pid_ = -1;
    int master_ = -1;
    int events_ = -1;
    std::string pending_; // event bytes read past the last line
    std::thread reader_;
    std::atomic<bool> drained_ = false; // the reader has read all there is
    mutable std::mutex mutex_; // for output_, vterm_ and altscreen_
    std::string output_; // everything the client wrote to the terminal
    std::unique_ptr<VTerm, decltype(&vterm_free)> vterm_{nullptr, vterm_free};
    VTermScreen* screen_ = nullptr;
    bool altscreen_ = false;
    std::optional<int> status_;

    static auto settermprop(VTermProp const prop, VTermValue* const val, void* const user) -> int
    {
        if (prop == VTERM_PROP_ALTSCREEN)
        {
            static_cast<Terminal*>(user)->altscreen_ = val->boolean;
        }
        return 1;
    }

    static constexpr VTermScreenCallbacks callbacks{.settermprop = settermprop};

public:
    /// Run tests/terminal/<name> on a 24x80 terminal
    explicit Terminal(char const* const name)
        : Terminal{{script(name)}}
    {
    }

    /// Run snowcone with these arguments and settings added to its
    /// environment
    explicit Terminal(
        std::vector<std::string> const& args,
        unsigned short const rows = 24,
        unsigned short const cols = 80,
        std::vector<std::string> const& env = {})
    {
        vterm_.reset(vterm_new(rows, cols));
        vterm_set_utf8(vterm_.get(), 1);
        screen_ = vterm_obtain_screen(vterm_.get());
        vterm_screen_enable_altscreen(screen_, 1);
        vterm_screen_set_callbacks(screen_, &callbacks, this);
        vterm_screen_reset(screen_, 1);

        int pipe[2];
        check(::pipe(pipe), "pipe");
        set_cloexec(pipe[0]);
        set_cloexec(pipe[1]);
        events_ = pipe[0];

        // Built before the fork: the child may only make async-signal-safe
        // calls
        std::vector<std::string> arg_strings{SNOWCONE_PATH};
        arg_strings.insert(arg_strings.end(), args.begin(), args.end());
        std::vector<char const*> argv;
        for (auto const& a : arg_strings)
        {
            argv.push_back(a.c_str());
        }
        argv.push_back(nullptr);
        auto const env_strings = client_environment(env);
        std::vector<char const*> envp;
        for (auto const& e : env_strings)
        {
            envp.push_back(e.c_str());
        }
        envp.push_back(nullptr);

        winsize ws{};
        ws.ws_row = rows;
        ws.ws_col = cols;
        pid_ = check(::forkpty(&master_, nullptr, nullptr, &ws), "forkpty");
        if (pid_ == 0)
        {
            // dup2 clears close-on-exec on the copy
            if (::dup2(pipe[1], 3) == -1)
            {
                ::_exit(126);
            }
            ::execve(argv[0], const_cast<char* const*>(argv.data()), const_cast<char* const*>(envp.data()));
            ::_exit(127);
        }
        ::close(pipe[1]);
        set_cloexec(master_);

        // The client blocks once the terminal's buffer is full, so its
        // output is drained all along. The read fails (EIO on Linux) or
        // ends once the child has exited.
        reader_ = std::thread{[this] {
            char buffer[4096];
            for (;;)
            {
                auto const n = ::read(master_, buffer, sizeof buffer);
                if (n > 0)
                {
                    std::lock_guard lock{mutex_};
                    output_.append(buffer, n);
                    vterm_input_write(vterm_.get(), buffer, n);
                }
                else if (n == 0 || errno != EINTR)
                {
                    drained_ = true;
                    return;
                }
            }
        }};
    }

    Terminal(Terminal const&) = delete;
    auto operator=(Terminal const&) -> Terminal& = delete;

    ~Terminal()
    {
        if (not status_)
        {
            ::kill(pid_, SIGKILL);
            int status;
            ::waitpid(pid_, &status, 0);
        }
        reader_.join();
        ::close(master_);
        ::close(events_);
    }

    /// Type bytes, as one write where the terminal takes them at once
    auto send(std::string_view bytes) -> void
    {
        while (not bytes.empty())
        {
            auto const n = ::write(master_, bytes.data(), bytes.size());
            if (n == -1 && errno == EINTR)
            {
                continue;
            }
            check(static_cast<int>(n), "write");
            bytes.remove_prefix(n);
        }
    }

    /// Change the terminal's size; the kernel sends SIGWINCH
    auto resize(unsigned short const rows, unsigned short const cols) -> void
    {
        {
            std::lock_guard lock{mutex_};
            vterm_set_size(vterm_.get(), rows, cols);
        }
        winsize ws{};
        ws.ws_row = rows;
        ws.ws_col = cols;
        check(::ioctl(master_, TIOCSWINSZ, &ws), "TIOCSWINSZ");
    }

    auto signal(int const sig) const -> void
    {
        check(::kill(pid_, sig), "kill");
    }

    /// The terminal's modes, which the client sets on its side
    auto modes() const -> termios
    {
        termios t;
        check(::tcgetattr(master_, &t), "tcgetattr");
        return t;
    }

    /// Row y of the screen, without trailing blanks
    auto row(int const y) const -> std::string
    {
        std::lock_guard lock{mutex_};
        int rows, cols;
        vterm_get_size(vterm_.get(), &rows, &cols);
        std::string result;
        for (int x = 0; x < cols;)
        {
            VTermScreenCell cell;
            vterm_screen_get_cell(screen_, {.row = y, .col = x}, &cell);
            result += cell_text(cell);
            x += cell.width > 0 ? cell.width : 1;
        }
        return result.substr(0, result.find_last_not_of(' ') + 1);
    }

    /// The whole screen, for failure messages
    auto screen() const -> std::string
    {
        int rows, cols;
        {
            std::lock_guard lock{mutex_};
            vterm_get_size(vterm_.get(), &rows, &cols);
        }
        std::string result;
        for (int y = 0; y < rows; ++y)
        {
            result += "|" + row(y) + "\n";
        }
        return result;
    }

    auto cell(int const y, int const x) const -> VTermScreenCell
    {
        std::lock_guard lock{mutex_};
        VTermScreenCell cell;
        vterm_screen_get_cell(screen_, {.row = y, .col = x}, &cell);
        return cell;
    }

    auto altscreen() const -> bool
    {
        std::lock_guard lock{mutex_};
        return altscreen_;
    }

    /// Whether the condition holds within the timeout
    auto wait_until(std::function<bool()> const& condition, std::chrono::milliseconds const timeout = 5s) const -> bool
    {
        auto const deadline = steady::now() + timeout;
        while (not condition())
        {
            if (steady::now() >= deadline)
            {
                return false;
            }
            std::this_thread::sleep_for(10ms);
        }
        return true;
    }

    /// The next event line, or nothing once the timeout passes or the
    /// script closes its end
    auto event(std::chrono::milliseconds const timeout = 5s) -> std::optional<std::string>
    {
        auto const deadline = steady::now() + timeout;
        for (;;)
        {
            if (auto const nl = pending_.find('\n'); nl != std::string::npos)
            {
                auto line = pending_.substr(0, nl);
                pending_.erase(0, nl + 1);
                return line;
            }
            auto const left = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - steady::now());
            if (left <= 0ms)
            {
                return std::nullopt;
            }
            pollfd pfd{events_, POLLIN, 0};
            if (::poll(&pfd, 1, static_cast<int>(left.count())) <= 0)
            {
                continue;
            }
            char buffer[4096];
            auto const n = ::read(events_, buffer, sizeof buffer);
            if (n <= 0)
            {
                return std::nullopt;
            }
            pending_.append(buffer, n);
        }
    }

    /// The exit status, once the client exits within the timeout and the
    /// last of its output is read
    auto wait(std::chrono::milliseconds const timeout = 10s) -> std::optional<int>
    {
        auto const deadline = steady::now() + timeout;
        while (not status_ && steady::now() < deadline)
        {
            int status;
            if (check(::waitpid(pid_, &status, WNOHANG), "waitpid") == pid_)
            {
                status_ = status;
            }
            else
            {
                std::this_thread::sleep_for(10ms);
            }
        }
        while (not drained_ && steady::now() < deadline)
        {
            std::this_thread::sleep_for(1ms);
        }
        return status_;
    }

    auto output() const -> std::string
    {
        std::lock_guard lock{mutex_};
        return output_;
    }

    /// Whether the client writes text to the terminal within the timeout
    auto wait_output(std::string_view const text) const -> bool
    {
        return wait_until([&] { return output().find(text) != std::string::npos; });
    }
};

/// What the client wrote, escaped, for failure messages
auto shown(std::string const& output) -> std::string
{
    std::string result;
    for (unsigned char const c : output)
    {
        if (c == '\n' || (0x20 <= c && c < 0x7f))
        {
            result += static_cast<char>(c);
        }
        else
        {
            char hex[5];
            std::snprintf(hex, sizeof hex, "\\x%02x", c);
            result += hex;
        }
    }
    return result;
}

/// Wait for each expected event in order
auto expect_events(Terminal& term, std::vector<std::string> const& expected) -> void
{
    for (auto const& want : expected)
    {
        auto const got = term.event();
        ASSERT_TRUE(got) << "no event; expected " << want << "\nterminal output:\n" << shown(term.output());
        ASSERT_EQ(want, *got);
    }
}

/// The terminal is as the client found it: each mode it turned on is
/// turned off again later
auto expect_restored(Terminal& term) -> void
{
    auto const output = term.output();
    EXPECT_FALSE(term.altscreen()) << term.screen();
    for (auto const& [on, off] : {
             std::pair{"\x1b[?2004h", "\x1b[?2004l"}, // bracketed paste
             std::pair{"\x1b[?1004h", "\x1b[?1004l"}, // focus reporting
             std::pair{"\x1b[?1000h", "\x1b[?1000l"}, // mouse
         })
    {
        auto const last_on = output.rfind(on);
        if (last_on != std::string::npos)
        {
            EXPECT_NE(std::string::npos, output.find(off, last_on)) << shown(on) << " left on\n" << shown(output);
        }
    }
    auto const modes = term.modes();
    EXPECT_TRUE(modes.c_lflag & ICANON) << "not in canonical mode";
    EXPECT_TRUE(modes.c_lflag & ECHO) << "not echoing";
}

/// The client must exit successfully and restore the terminal
auto expect_clean_exit(Terminal& term) -> void
{
    auto const status = term.wait();
    ASSERT_TRUE(status) << "the client did not exit\n" << shown(term.output());
    ASSERT_TRUE(WIFEXITED(*status) && WEXITSTATUS(*status) == 0) << "exit status " << *status << "\n" << shown(term.output());
    expect_restored(term);
}

/// The client must die of the signal and restore the terminal
auto expect_killed_by(Terminal& term, int const sig) -> void
{
    auto const status = term.wait();
    ASSERT_TRUE(status) << "the client did not exit\n" << shown(term.output());
    ASSERT_TRUE(WIFSIGNALED(*status) && WTERMSIG(*status) == sig) << "exit status " << *status << "\n" << shown(term.output());
    expect_restored(term);
}

/// End the client with ^D
/// How many times text appears in the output
auto occurrences(std::string const& output, std::string_view const text) -> int
{
    int n = 0;
    for (auto at = output.find(text); at != std::string::npos; at = output.find(text, at + text.size()))
    {
        ++n;
    }
    return n;
}

auto finish(Terminal& term) -> void
{
    term.send("\x04");
    expect_clean_exit(term);
}

/// A client running tests/terminal/input.lua, ready for input
struct Input : testing::Test
{
    Terminal term{"input.lua"};

    void SetUp() override
    {
        expect_events(term, {"ready"});
    }
};

TEST_F(Input, Characters)
{
    term.send("a");
    term.send("Z");
    term.send(" ");
    expect_events(term, {"key a", "key Z", "key \\x20"});
    finish(term);
}

TEST_F(Input, ControlCharacters)
{
    // raw mode: ^C, ^Z and ^\ arrive as keys, not signals
    term.send("\x03");
    term.send("\x1a");
    term.send("\x1c");
    term.send("\r");
    term.send("\t");
    term.send("\x7f"); // xterm's backspace
    expect_events(term, {"key C-c", "key C-z", "key C-\\", "key enter", "key tab", "key backspace"});
    finish(term);
}

TEST_F(Input, CursesKeys)
{
    term.send("\x1bOA"); // xterm's keys in keypad mode
    term.send("\x1bOB");
    term.send("\x1b[5~");
    term.send("\x1b[6~");
    term.send("\x1bOP");
    term.send("\x1b[24~");
    term.send("\x1b[Z");
    term.send("\x1b[3~");
    expect_events(term, {"key up", "key down", "key pageup", "key pagedown", "key f1", "key f12", "key S-tab",
                         "key delete"});
    finish(term);
}

TEST_F(Input, Alt)
{
    term.send("\x1b" "a");
    term.send("\x1b" "Z");
    term.send("\x1b" "1");
    expect_events(term, {"key M-a", "key M-Z", "key M-1"});
    finish(term);
}

TEST_F(Input, AltWithOtherKeys)
{
    term.send("\x1b\r");
    term.send("\x1b\x7f");
    term.send("\x1b\x01");
    term.send("\x1b\xc3\xa9");
    term.send("\x1b\x1bOA"); // Esc before a special key
    expect_events(term, {"key M-enter", "key M-backspace", "key M-C-a", "key M-\xc3\xa9", "key M-up"});
    finish(term);
}

TEST_F(Input, ModifiedSpecialKeys)
{
    // xterm's encoding of modifiers: 2 Shift, 3 Alt, 5 Ctrl, 7 Ctrl and Alt
    term.send("\x1b[1;5A");
    term.send("\x1b[1;2D");
    term.send("\x1b[1;3H");
    term.send("\x1b[3;7~");
    expect_events(term, {"key C-up", "key S-left", "key M-home", "key M-C-delete"});
    finish(term);
}

TEST_F(Input, ModifiedFunctionKeys)
{
    // terminfo numbers these past F12 (kf13, kf29, kf48); they are named by
    // their modifiers, and an unmodified key by its number
    term.send("\x1bOP");
    term.send("\x1b[1;2P");
    term.send("\x1b[15;5~");
    term.send("\x1b[24;6~");
    term.send("\x1b\x1b[1;2P"); // Esc before it
    expect_events(term, {"key f1", "key S-f1", "key C-f5", "key C-S-f12", "key M-S-f1"});
    finish(term);
}

TEST_F(Input, PlainEscape)
{
    // Esc alone arrives once the escape delay passes
    term.send("\x1b");
    expect_events(term, {"key esc"});
    term.send("a");
    expect_events(term, {"key a"});
    finish(term);
}

TEST_F(Input, Utf8)
{
    term.send("\xc3\xa9");
    term.send("\xe2\x82\xac");
    term.send("\xf0\x9f\x98\x80");
    expect_events(term, {"key \xc3\xa9", "key \xe2\x82\xac", "key \xf0\x9f\x98\x80"});
    finish(term);
}

TEST_F(Input, Utf8SplitAcrossWrites)
{
    term.send("\xe2");
    std::this_thread::sleep_for(50ms);
    term.send("\x82\xac");
    expect_events(term, {"key \xe2\x82\xac"});
    finish(term);
}

TEST_F(Input, InvalidUtf8)
{
    // Invalid bytes are dropped; what follows still arrives
    term.send("\xff");
    term.send("a");
    term.send("\xc3"); // a sequence cut short by ASCII
    term.send("b");
    term.send("\xa9");
    term.send("\xc3\xa9");
    expect_events(term, {"key a", "key b", "key \xc3\xa9"});
    finish(term);
}

TEST_F(Input, Paste)
{
    term.send("\x1b[200~hello world\x1b[201~");
    expect_events(term, {"paste 11 hello\\x20world"});
    finish(term);
}

TEST_F(Input, PasteKeepsEscapesAndControls)
{
    // Inside a paste nothing is decoded as a key
    term.send("\x1b[200~\x1bOA\x03\r\n\xc3\xa9\x1b[201~");
    expect_events(term, {"paste 8 \\x1bOA\\x03\\x0d\\x0a\\xc3\\xa9"});
    term.send("\x1bOA");
    expect_events(term, {"key up"});
    finish(term);
}

TEST_F(Input, PasteEndSplitAcrossWrites)
{
    term.send("\x1b[200~abc\x1b[2");
    std::this_thread::sleep_for(50ms);
    term.send("01~");
    expect_events(term, {"paste 3 abc"});
    finish(term);
}

TEST_F(Input, EmptyPaste)
{
    term.send("\x1b[200~\x1b[201~");
    expect_events(term, {"paste 0 "});
    finish(term);
}

TEST_F(Input, PasteAtTheLimit)
{
    std::string const text(64 * 1024, 'x');
    term.send("\x1b[200~" + text + "\x1b[201~");
    expect_events(term, {"paste 65536 xxxxxxxx...xxxxxxxx"});
    finish(term);
}

TEST_F(Input, PasteOverTheLimit)
{
    std::string const text(64 * 1024 + 1, 'x');
    term.send("\x1b[200~" + text + "\x1b[201~");
    expect_events(term, {"discarded 65537"});
    term.send("\x1b[200~" + text + text + "\x1b[201~");
    expect_events(term, {"discarded 131074"});
    // input carries on as usual
    term.send("a");
    expect_events(term, {"key a"});
    finish(term);
}

TEST_F(Input, Focus)
{
    term.send("\x1b[I");
    term.send("\x1b[O");
    expect_events(term, {"focus true", "focus false"});
    finish(term);
}

TEST_F(Input, MouseClick)
{
    // A press and release together make a click; the encoding depends on
    // the mode ncurses asked for, which it may do only at the first read
    ASSERT_TRUE(term.wait_output("1000h")) << shown(term.output());
    if (term.output().find("\x1b[?1006") != std::string::npos)
    {
        term.send("\x1b[<0;11;4M\x1b[<0;11;4m");
        expect_events(term, {"mouse 3 10 false"});
        // ncurses makes clicks within its interval a double click
        std::this_thread::sleep_for(250ms);
        term.send("\x1b[<4;2;1M\x1b[<4;2;1m"); // with shift
    }
    else
    {
        term.send("\x1b[M\x20\x2b\x24\x1b[M\x23\x2b\x24");
        expect_events(term, {"mouse 3 10 false"});
        std::this_thread::sleep_for(250ms);
        term.send("\x1b[M\x24\x22\x21\x1b[M\x27\x22\x21");
    }
    expect_events(term, {"mouse 0 1 true"});
    finish(term);
}

TEST_F(Input, MouseWheel)
{
    // The wheel is a press of button 4 (up) or 5 (down) with no release
    ASSERT_TRUE(term.wait_output("1000h")) << shown(term.output());
    if (term.output().find("\x1b[?1006") != std::string::npos)
    {
        term.send("\x1b[<64;11;4M");
        expect_events(term, {"wheel 3 10 1"});
        term.send("\x1b[<65;2;1M");
    }
    else
    {
        term.send("\x1b[M\x60\x2b\x24");
        expect_events(term, {"wheel 3 10 1"});
        term.send("\x1b[M\x61\x22\x21");
    }
    expect_events(term, {"wheel 0 1 -1"});
    finish(term);
}

TEST_F(Input, Resize)
{
    // Each is reported once, and nothing else arrives in between; the
    // first may come before the client takes SIGWINCH from ncurses
    term.resize(30, 100);
    expect_events(term, {"resize 100 30"});
    std::this_thread::sleep_for(100ms);
    term.resize(20, 60);
    expect_events(term, {"resize 60 20"});
    term.send("a");
    expect_events(term, {"key a"});
    finish(term);
}

TEST(Bindings, EveryCall)
{
    Terminal term{"bindings.lua"};
    std::string failures;
    for (;;)
    {
        auto const event = term.event();
        ASSERT_TRUE(event) << "no event\n" << failures << shown(term.output());
        if (*event == "done")
        {
            break;
        }
        failures += *event + "\n";
    }
    EXPECT_EQ("", failures);
    expect_clean_exit(term);
}

/// Run an example of the handbook's page on ncurses, by its number there
auto handbook_example(char const* const number) -> std::unique_ptr<Terminal>
{
    return std::make_unique<Terminal>(
        std::vector<std::string>{script("handbook.lua")}, 24, 80,
        std::vector<std::string>{std::string{"HANDBOOK_EXAMPLE="} + number});
}

TEST(Handbook, KeysProgram)
{
    auto const term = handbook_example("1");
    ASSERT_TRUE(term->wait_until([&] { return term->row(2) == "Last key: none yet"; })) << term->screen();
    EXPECT_EQ("Press a key, or q to quit", term->row(0));
    term->send("x");
    ASSERT_TRUE(term->wait_until([&] { return term->row(2) == "Last key: x"; })) << term->screen();
    term->send("q");
    expect_clean_exit(*term);
}

TEST(Handbook, Pad)
{
    auto const term = handbook_example("2");
    // from row 40 of the pad on, which has lines from 1
    ASSERT_TRUE(term->wait_until([&] { return term->row(23) == "line 64"; })) << term->screen();
    EXPECT_EQ("line 41", term->row(0));
    term->send("x");
    expect_clean_exit(*term);
}

/// A client running tests/terminal/screen.lua, drawn
struct Screen : testing::Test
{
    Terminal term{"screen.lua"};

    void SetUp() override
    {
        expect_events(term, {"drawn 80 24", "ready"});
        ASSERT_TRUE(term.wait_until([&] { return term.row(23) == "bottom 80x24"; })) << term.screen();
    }
};

TEST_F(Screen, Draws)
{
    EXPECT_TRUE(term.altscreen());
    EXPECT_EQ("hello", term.row(0));
    EXPECT_EQ("bold reverse red orange", term.row(1));
    EXPECT_TRUE(term.cell(1, 0).attrs.bold);
    EXPECT_FALSE(term.cell(1, 4).attrs.reverse);
    EXPECT_TRUE(term.cell(1, 5).attrs.reverse);
    EXPECT_FALSE(term.cell(1, 5).attrs.bold);
    auto const red = term.cell(1, 13).fg;
    EXPECT_TRUE(VTERM_COLOR_IS_INDEXED(&red) && red.indexed.idx == 1);
    auto const orange = term.cell(1, 17);
    EXPECT_TRUE(VTERM_COLOR_IS_INDEXED(&orange.fg) && orange.fg.indexed.idx == 208);
    EXPECT_TRUE(VTERM_COLOR_IS_INDEXED(&orange.bg) && orange.bg.indexed.idx == 17);
    auto const plain = term.cell(0, 0).fg;
    EXPECT_TRUE(VTERM_COLOR_IS_DEFAULT_FG(&plain));
    finish(term);
}

// A pad drawn in one frame with more pairs than the screen's rows are given
// keeps the colors of the rows shown, though they were drawn first
TEST_F(Screen, PadKeepsItsColors)
{
    term.send("p");
    expect_events(term, {"padded"});
    ASSERT_TRUE(term.wait_until([&] { return term.row(23) == std::string(80, 'x'); })) << term.screen();
    std::string wrong;
    for (int y = 0; y < 24; ++y)
    {
        for (int x = 0; x < 80; ++x)
        {
            auto const k = y * 200 + x;
            auto const cell = term.cell(y, x);
            auto const fore_ok = VTERM_COLOR_IS_INDEXED(&cell.fg) && cell.fg.indexed.idx == k % 256;
            auto const back_ok = VTERM_COLOR_IS_INDEXED(&cell.bg) && cell.bg.indexed.idx == k / 256;
            if (not fore_ok || not back_ok)
            {
                wrong += " " + std::to_string(y) + "," + std::to_string(x);
            }
        }
    }
    EXPECT_EQ("", wrong);
    finish(term);
}

TEST_F(Screen, WideCharacters)
{
    EXPECT_EQ("wide: \u00e9\u20ac\U0001f600\u6f22\u5b57|", term.row(2));
    EXPECT_EQ(2, term.cell(2, 8).width);
    EXPECT_EQ("|", cell_text(term.cell(2, 14))) << term.screen();
    finish(term);
}

// ncurses would send a wide character whose second half is past the edge,
// for the terminal to wrap onto the next row
TEST_F(Screen, WideCharactersCutAtTheEdgesOfAPad)
{
    term.send("w");
    expect_events(term, {"cut 4 5"}); // the pad's cursor stays
    ASSERT_TRUE(term.wait_until([&] { return term.row(4) == "next"; })) << term.screen();
    auto const repeat = [](std::string const& text, int const n) {
        std::string result;
        for (int i = 0; i < n; ++i) result += text;
        return result;
    };
    EXPECT_EQ(repeat("a", 79), term.row(0));
    // libvterm drops what doesn't fit, so look at what it was sent
    EXPECT_EQ(std::string::npos, term.output().find("a\u6f22")) << shown(term.output());
    EXPECT_EQ(repeat("b", 78) + "\u6f22", term.row(1));
    EXPECT_EQ(repeat("\u6f22", 40), term.row(2));
    EXPECT_EQ(" " + repeat("\u6f22", 39), term.row(3));
    finish(term);
}

TEST_F(Screen, Resize)
{
    term.resize(30, 100);
    expect_events(term, {"drawn 100 30"});
    EXPECT_TRUE(term.wait_until([&] { return term.row(29) == "bottom 100x30"; })) << term.screen();
    term.resize(10, 40);
    expect_events(term, {"drawn 40 10"});
    EXPECT_TRUE(term.wait_until([&] { return term.row(9) == "bottom 40x10"; })) << term.screen();
    EXPECT_EQ("hello", term.row(0));
    finish(term);
}

TEST_F(Screen, StopInputGivesBackTheTerminal)
{
    term.send("s");
    expect_events(term, {"stopped"});
    EXPECT_TRUE(term.wait_until([&] { return not term.altscreen(); })) << term.screen();
    EXPECT_TRUE(term.modes().c_lflag & ICANON);
    EXPECT_TRUE(term.modes().c_lflag & ECHO);
    expect_events(term, {"drawn 80 24", "started"});
    EXPECT_TRUE(term.wait_until([&] { return term.altscreen() && term.row(0) == "hello"; })) << term.screen();
    EXPECT_FALSE(term.modes().c_lflag & ICANON);
    EXPECT_FALSE(term.modes().c_lflag & ECHO);
    finish(term);
}

TEST_F(Screen, SuspendWhereItCannotStop)
{
    // The client is the leader of its own session here, as under
    // tmux new-session or exec from a login shell: its process group is
    // orphaned, so the kernel discards SIGTSTP and the client carries on.
    // The screen must come back without a SIGCONT.
    term.send("z");
    EXPECT_TRUE(term.wait_until([&] { return term.altscreen() && term.row(23) == "bottom 80x24"; })) << term.screen();
    // and input carries on
    term.send("s");
    expect_events(term, {"stopped", "drawn 80 24", "started"});
    finish(term);
}

TEST_F(Screen, TitleIsSavedAndRestored)
{
    term.send("t");
    expect_events(term, {"titled"});
    EXPECT_TRUE(term.wait_output("\x1b]0;screen test\a")) << shown(term.output());
    finish(term);
    auto const out = term.output();
    EXPECT_EQ(1, occurrences(out, "\x1b[22;0t")) << shown(out);
    EXPECT_EQ(1, occurrences(out, "\x1b[23;0t")) << shown(out);
    EXPECT_LT(out.find("\x1b[22;0t"), out.find("\x1b]0;"));
    EXPECT_LT(out.find("\x1b]0;"), out.find("\x1b[23;0t"));
}

TEST_F(Screen, StoppedInputLeavesTheTitleAlone)
{
    term.send("s");
    expect_events(term, {"stopped", "drawn 80 24", "started"});
    finish(term);
    EXPECT_EQ(std::string::npos, term.output().find("while stopped")) << shown(term.output());
}

// A child given the terminal would read pastes and focus changes as keys
TEST_F(Screen, StoppedInputTurnsPasteAndFocusReportingOff)
{
    term.send("s");
    expect_events(term, {"stopped", "drawn 80 24", "started"});
    for (std::string const mode : {"\x1b[?2004", "\x1b[?1004"})
    {
        // the events can come before the output written ahead of them
        EXPECT_TRUE(term.wait_until([&] {
            auto const output = term.output();
            auto const off = output.find(mode + "l");
            return off != std::string::npos && output.find(mode + "h", off) != std::string::npos;
        })) << shown(mode) << '\n' << shown(term.output());
    }
    finish(term);
}

// A child given the terminal may be asking for a password
TEST_F(Screen, AnErrorWhileInputIsStoppedLeavesTheModesAlone)
{
    term.send("e");
    expect_events(term, {"echo off", "drawn 80 24"});
    EXPECT_TRUE(term.wait_output("while stopped")) << shown(term.output());
    term.send("\x04");
    auto const status = term.wait();
    ASSERT_TRUE(status) << "the client did not exit\n" << shown(term.output());
    EXPECT_TRUE(WIFEXITED(*status) && WEXITSTATUS(*status) == 1) << "exit status " << *status; // for the error
    expect_restored(term);
}

TEST_F(Screen, Sigterm)
{
    term.signal(SIGTERM);
    expect_killed_by(term, SIGTERM);
}

TEST(Error, ControlCStillEnds)
{
    Terminal term{"error.lua"};
    ASSERT_TRUE(term.wait_output("boom")) << shown(term.output());
    // With no module to take it, ^C raises SIGINT
    term.send("\x03");
    expect_killed_by(term, SIGINT);
    // the report stays on the screen
    EXPECT_NE(std::string::npos, term.screen().find("error.lua:7:")) << term.screen();
}

/// A directory of its own for the hub's configuration and saved state
struct TempDir
{
    std::string path;

    TempDir()
    {
        std::string templ = std::filesystem::temp_directory_path() / "snowcone-test.XXXXXX";
        path = ::mkdtemp(templ.data()) ? templ : throw std::system_error{errno, std::generic_category(), "mkdtemp"};
    }

    ~TempDir()
    {
        std::error_code ignored;
        std::filesystem::remove_all(path, ignored);
    }
};

/// hub, with tests/terminal/hub.toml
struct Hub : testing::Test
{
    TempDir config;
    Terminal term{
        {SOURCE_DIR "/hub/init.lua", "--config", script("hub.toml")},
        24,
        80,
        {"XDG_CONFIG_HOME=" + config.path}};
};

TEST_F(Hub, CommandLineHelpResizeAndQuit)
{
    auto const status = [&](int const row, std::string_view const text) {
        return term.wait_until([&] { return term.row(row).starts_with(text); });
    };
    std::string const sep = "\ue0b0"; // the status bar's powerline separator

    // With no networks it opens on the console
    ASSERT_TRUE(status(23, "console")) << term.screen();
    EXPECT_EQ("No network selected", term.row(0));

    // A paste goes into the command line
    term.send("/");
    ASSERT_TRUE(status(23, "console " + sep + " command")) << term.screen();
    term.send("\x1b[200~help\x1b[201~");
    ASSERT_TRUE(status(23, "console " + sep + " command " + sep + " help")) << term.screen();
    term.send("\r");
    ASSERT_TRUE(status(23, "help")) << term.screen();
    EXPECT_TRUE(term.row(0).starts_with("  C-s: search;")) << term.screen();

    // C-s searches it as you type
    term.send("\x13");
    ASSERT_TRUE(status(23, "help    " + sep + " filter")) << term.screen();
    term.send("key_show\r");
    ASSERT_TRUE(status(23, "help")) << term.screen();

    // The help wraps under its column at the terminal's width, and again
    // after a resize
    auto const has_row = [&](std::string_view const text) {
        return term.wait_until([&] {
            for (int y = 0; y < 30; ++y)
            {
                if (term.row(y) == text) return true;
            }
            return false;
        });
    };
    EXPECT_TRUE(has_row("  /key_show file [method]     Show a key file's public key, or with a method"))
        << term.screen();
    EXPECT_TRUE(has_row("                              (sha512, spki_sha256...) a certificate's")) << term.screen();
    EXPECT_TRUE(has_row("                              fingerprint")) << term.screen();
    term.resize(30, 120);
    ASSERT_TRUE(status(29, "help")) << term.screen();
    EXPECT_TRUE(has_row("  /key_show file [method]     Show a key file's public key, or with a method (sha512, spki_sha256...) a certificate's"))
        << term.screen();

    term.send("/quit\r");
    expect_clean_exit(term);
}

/// hub as first started: no configuration file, and no --config
struct HubWithoutConfig : testing::Test
{
    TempDir config;
    Terminal term{{SOURCE_DIR "/hub/init.lua"}, 24, 80, {"XDG_CONFIG_HOME=" + config.path}};
};

TEST_F(HubWithoutConfig, StartsEmptyAndWritesNothing)
{
    // With no file, the configuration is empty: no networks, the console
    ASSERT_TRUE(term.wait_until([&] { return term.row(23).starts_with("console"); })) << term.screen();
    EXPECT_EQ("No network selected", term.row(0));

    term.send("/quit\r");
    expect_clean_exit(term);
    // nothing written until a save
    EXPECT_FALSE(std::filesystem::exists(config.path + "/snowcone/hub.toml"));
}

/// hub from a copy of its source, for tests that break it
struct BrokenHub : testing::Test
{
    TempDir dir;
    std::string const root = dir.path + "/hub";

    void SetUp() override
    {
        std::filesystem::copy(SOURCE_DIR "/hub", root, std::filesystem::copy_options::recursive);
    }

    /// Replace a module's source
    auto write(std::string_view const file, std::string_view const source) const -> void
    {
        std::ofstream out{root + "/" + std::string{file}};
        out << source;
        out.close();
        ASSERT_TRUE(out) << file;
    }

    /// Add code to the end of a module, before it returns M
    auto append(std::string_view const file, std::string_view const code) const -> void
    {
        std::ifstream in{root + "/" + std::string{file}};
        std::string source{std::istreambuf_iterator<char>{in}, {}};
        auto const at = source.rfind("return M");
        ASSERT_NE(std::string::npos, at) << file;
        write(file, source.insert(at, std::string{code} + "\n"));
    }

    auto start() const -> std::unique_ptr<Terminal>
    {
        return std::make_unique<Terminal>(
            std::vector<std::string>{root + "/init.lua", "--config", script("hub.toml")},
            24,
            80,
            std::vector<std::string>{"XDG_CONFIG_HOME=" + dir.path});
    }

    /// The client must fail, saying why on the restored terminal
    auto expect_fails_to_start(std::string_view const message) const -> void
    {
        auto const term = start();
        auto const status = term->wait();
        ASSERT_TRUE(status) << "the client did not exit\n" << shown(term->output());
        EXPECT_TRUE(WIFEXITED(*status) && WEXITSTATUS(*status) == EXIT_FAILURE) << "exit status " << *status;
        EXPECT_TRUE(term->wait_output(message)) << shown(term->output());
        expect_restored(*term);
    }

    /// Break a module under a running client and reload: the status view
    /// must show the message, without leaving the screen
    auto expect_reload_reports(
        std::string_view const file, std::string_view const source, std::string_view const message) const -> void
    {
        auto const term = start();
        ASSERT_TRUE(term->wait_until([&] { return term->row(23).starts_with("console"); })) << term->screen();
        write(file, source);
        term->signal(SIGUSR1);
        EXPECT_TRUE(term->wait_until([&] {
            return term->row(23).starts_with("status") && term->screen().find(message) != std::string::npos;
        })) << term->screen();
        EXPECT_EQ(1, occurrences(term->output(), "\x1b[?1049h")) << "left the screen\n" << shown(term->output());
        term->send("/quit\r");
        expect_clean_exit(*term);
    }
};

// Stands in for runtime/geoip.lua, which activates before the UI
constexpr char const* fails_to_activate = "return {init_state = function(S) S.geoip = S.geoip or {} end,\n"
                                          "activate = function() error('cannot activate', 0) end}\n";

TEST_F(BrokenHub, LoaderAtStart)
{
    write("runtime/loader.lua", "return {");
    expect_fails_to_start("loader.lua:1:");
}

TEST_F(BrokenHub, TracebackAtStart)
{
    write("lib/traceback.lua", "return {");
    expect_fails_to_start("traceback.lua:1:");
}

TEST_F(BrokenHub, ActivationAtStart)
{
    write("runtime/geoip.lua", fails_to_activate);
    expect_fails_to_start("cannot activate");
}

TEST_F(BrokenHub, LoaderOnReload)
{
    expect_reload_reports("runtime/loader.lua", "return {", "reload: ");
}

TEST_F(BrokenHub, TracebackOnReload)
{
    expect_reload_reports("lib/traceback.lua", "return {", "reload: ");
}

TEST_F(BrokenHub, ActivationOnReload)
{
    expect_reload_reports("runtime/geoip.lua", fails_to_activate, "reload: cannot activate");
}

TEST_F(BrokenHub, UiActivationOnReload)
{
    auto const term = start();
    ASSERT_TRUE(term->wait_until([&] { return term->row(23).starts_with("console"); })) << term->screen();
    append("ui/control.lua", "M.ensure_usable_view = function() error('cannot activate', 0) end");
    term->signal(SIGUSR1);
    EXPECT_TRUE(term->wait_until([&] {
        return term->row(23).starts_with("status")
            && term->screen().find("reload: cannot activate") != std::string::npos;
    })) << term->screen();
    term->send("/quit\r");
    expect_clean_exit(*term);
}

TEST_F(BrokenHub, DrawingOnReload)
{
    auto const term = start();
    ASSERT_TRUE(term->wait_until([&] { return term->row(23).starts_with("console"); })) << term->screen();
    append("ui/statusbar.lua", "M.draw = function() error('cannot draw', 0) end");
    term->signal(SIGUSR1);
    EXPECT_TRUE(term->wait_until([&] {
        return term->row(0) == "The screen could not be drawn: cannot draw";
    })) << term->screen();

    // Once fixed, a reload typed blind brings the screen back
    std::filesystem::copy_file(SOURCE_DIR "/hub/ui/statusbar.lua", root + "/ui/statusbar.lua",
        std::filesystem::copy_options::overwrite_existing);
    term->send("/reload\r");
    EXPECT_TRUE(term->wait_until([&] {
        return term->row(23).starts_with("console") && term->row(0) == "No network selected";
    })) << term->screen();
    term->send("/quit\r");
    expect_clean_exit(*term);
}

TEST_F(BrokenHub, WindowsOnReload)
{
    auto const term = start();
    ASSERT_TRUE(term->wait_until([&] { return term->row(23).starts_with("console"); })) << term->screen();
    // neither the activation nor a frame gets a window
    append("ui/pads.lua", "M.width = 'wide'");
    term->signal(SIGUSR1);
    EXPECT_TRUE(term->wait_until([&] {
        return term->row(0).starts_with("The screen could not be drawn: ")
            && term->screen().find("The last reload failed: ") != std::string::npos;
    })) << term->screen();
    term->send("/quit\r");
    expect_clean_exit(*term);
}

} // namespace
