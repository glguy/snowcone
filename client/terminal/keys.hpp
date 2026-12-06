#pragma once
/**
 * @file keys.hpp
 * @brief The names keys are delivered to Lua by
 *
 * A key is a string. A single character is that character, UTF-8 encoded:
 * "a", "A", "é", " ". Everything else is a name of more than one
 * character, so text and other keys never mix:
 * - the controls: "enter", "tab", "esc", "backspace" (DEL), "C-space"
 *   (NUL), and "C-a" to "C-z", "C-\\", "C-]", "C-^", "C-_" for the rest;
 *   a C1 control as "U+0085"
 * - the special keys: "up", "down", "left", "right", "home", "end",
 *   "pageup", "pagedown", "insert", "delete", "f1" to "f12", and "S-tab"
 * - modifiers before the name, always in the order "M-C-S-": "M-a",
 *   "M-enter", "C-up", "M-C-S-left". Meta is Alt, sent as Esc before the
 *   key, or encoded by the terminal with Ctrl and Shift for a special key.
 * - any other key the terminal sends: ncurses' name for it, such as
 *   "KEY_A1", or a terminfo name such as "kUP9" for a modifier combination
 *   past the ones above; "key-" and its number when ncurses has no name.
 *   These depend on the terminal and the ncurses build.
 *
 * A function key with modifiers is named by them, "S-f1" or "C-f5", when
 * the sequence terminfo gives for it carries xterm's modifier parameter
 * (of_function_sequence), whatever number ncurses gives the key: xterm's
 * kf13 is S-F1. A function key past F12 that the terminal sends
 * another way keeps its number, "f13", and what it means depends on the
 * terminal. Only the modifiers listed above become a prefix.
 */

#include <cstddef>
#include <optional>
#include <string>
#include <string_view>

namespace keys {

/// The name of a character key, a Unicode code point
inline auto of_code_point(char32_t const c) -> std::string
{
    switch (c)
    {
    case 0x00: return "C-space";
    case 0x09: return "tab";
    case 0x0d: return "enter";
    case 0x1b: return "esc";
    case 0x7f: return "backspace";
    default: break;
    }
    if (c < 0x20)
    {
        // 0x01 is C-a, and 0x1c to 0x1f follow Z in ASCII: \ ] ^ _
        auto const letter = c <= 0x1a ? static_cast<char>('a' - 1 + c) : static_cast<char>('@' + c);
        return std::string{"C-"} + letter;
    }
    if (0x80 <= c && c < 0xa0)
    {
        static constexpr char hex[] = "0123456789ABCDEF";
        return std::string{"U+00"} + hex[c >> 4] + hex[c & 0xf];
    }

    // UTF-8
    std::string text;
    if (c < 0x80)
    {
        text += static_cast<char>(c);
    }
    else if (c < 0x800)
    {
        text += static_cast<char>(0xc0 | (c >> 6));
        text += static_cast<char>(0x80 | (c & 0x3f));
    }
    else if (c < 0x10000)
    {
        text += static_cast<char>(0xe0 | (c >> 12));
        text += static_cast<char>(0x80 | ((c >> 6) & 0x3f));
        text += static_cast<char>(0x80 | (c & 0x3f));
    }
    else
    {
        text += static_cast<char>(0xf0 | (c >> 18));
        text += static_cast<char>(0x80 | ((c >> 12) & 0x3f));
        text += static_cast<char>(0x80 | ((c >> 6) & 0x3f));
        text += static_cast<char>(0x80 | (c & 0x3f));
    }
    return text;
}

// xterm's modifier parameter, from 2: 1 + Shift(1) + Alt(2) + Ctrl(4)
inline constexpr std::string_view modifier_prefixes[]{
    "S-", "M-", "M-S-", "C-", "C-S-", "M-C-", "M-C-S-",
};

/// The name of a special key the terminal sent with modifiers, from the
/// terminfo name ncurses gives it: xterm's "kUP5" is "C-up". nullopt for
/// any other name.
inline auto of_extended(std::string_view const name) -> std::optional<std::string>
{
    struct Base
    {
        std::string_view terminfo;
        std::string_view name;
    };
    static constexpr Base bases[]{
        {"kUP", "up"}, {"kDN", "down"}, {"kLFT", "left"}, {"kRIT", "right"},
        {"kHOM", "home"}, {"kEND", "end"}, {"kPRV", "pageup"}, {"kNXT", "pagedown"},
        {"kIC", "insert"}, {"kDC", "delete"},
    };
    if (name.size() < 2)
    {
        return std::nullopt;
    }
    auto const digit = name.back();
    if (digit < '2' || digit > '8')
    {
        return std::nullopt;
    }
    auto const base = name.substr(0, name.size() - 1);
    for (auto const& [terminfo, key] : bases)
    {
        if (base == terminfo)
        {
            return std::string{modifier_prefixes[digit - '2']} + std::string{key};
        }
    }
    return std::nullopt;
}

/// The name of a function key from the sequence the terminal sends for
/// it, when that sequence carries xterm's modifier parameter: "\x1b[1;2P"
/// (terminfo's kf13 for xterm) is "S-f1", "\x1b[15;5~" is "C-f5". F1 to
/// F4 come as "\x1b[1;<m>" or "\x1bO<m>" and P, Q, R or S, F5 to F12 as
/// "\x1b[<n>;<m>~". nullopt for a sequence without a modifier, or of
/// another form.
inline auto of_function_sequence(std::string_view seq) -> std::optional<std::string>
{
    // the number before ;<m>~ for F1 to F12; 16 and 22 are skipped
    static constexpr int tilde_codes[]{11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24};

    // a run of digits at the front of seq, taken off it; nullopt for none
    auto const number = [&seq]() -> std::optional<int> {
        int n = 0;
        std::size_t i = 0;
        while (i < seq.size() && i < 3 && '0' <= seq[i] && seq[i] <= '9')
        {
            n = 10 * n + (seq[i] - '0');
            ++i;
        }
        if (i == 0)
        {
            return std::nullopt;
        }
        seq.remove_prefix(i);
        return n;
    };
    auto const named = [](int const f, int const modifier) -> std::optional<std::string> {
        if (modifier < 2 || modifier > 8)
        {
            return std::nullopt;
        }
        return std::string{modifier_prefixes[modifier - 2]} + "f" + std::to_string(f);
    };
    auto const pqrs = [](char const c) { return 'P' <= c && c <= 'S' ? c - 'P' + 1 : 0; };

    if (seq.starts_with("\x1bO"))
    {
        seq.remove_prefix(2);
        auto const modifier = number();
        if (modifier && seq.size() == 1 && pqrs(seq[0]))
        {
            return named(pqrs(seq[0]), *modifier);
        }
        return std::nullopt;
    }
    if (not seq.starts_with("\x1b["))
    {
        return std::nullopt;
    }
    seq.remove_prefix(2);
    auto const code = number();
    if (not code || not seq.starts_with(';'))
    {
        return std::nullopt;
    }
    seq.remove_prefix(1);
    auto const modifier = number();
    if (not modifier || seq.size() != 1)
    {
        return std::nullopt;
    }
    if (*code == 1 && pqrs(seq[0]))
    {
        return named(pqrs(seq[0]), *modifier);
    }
    if (seq[0] == '~')
    {
        for (int i = 0; i < 12; ++i)
        {
            if (tilde_codes[i] == *code)
            {
                return named(i + 1, *modifier);
            }
        }
    }
    return std::nullopt;
}

/// name with Meta, which comes first of the modifiers
inline auto with_meta(std::string_view const name) -> std::string
{
    if (name.starts_with("M-"))
    {
        return std::string{name};
    }
    return "M-" + std::string{name};
}

} // namespace keys
