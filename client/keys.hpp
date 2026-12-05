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
 *   "pageup", "pagedown", "insert", "delete", "f1" to "f63", and "S-tab"
 * - modifiers before the name, always in the order "M-C-S-": "M-a",
 *   "M-enter", "C-up", "M-C-S-left". Meta is Alt, sent as Esc before the
 *   key, or encoded by the terminal with Ctrl and Shift for a special key.
 * - any other key the terminal sends: ncurses' name for it, such as
 *   "KEY_A1", or a terminfo name such as "kUP9" for a modifier combination
 *   past the ones above; "key-" and its number when ncurses has no name.
 *   These depend on the terminal and the ncurses build.
 *
 * Some names say less than they seem to. The terminal, not this code,
 * decides which function key a modifier makes: xterm's Shift-F1 is "f13"
 * and its Ctrl-F1 "f25", and others differ. Only the modifiers listed
 * above become a prefix.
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
    // xterm's modifier parameter, from 2: 1 + Shift(1) + Alt(2) + Ctrl(4)
    static constexpr std::string_view modifiers[]{
        "S-", "M-", "M-S-", "C-", "C-S-", "M-C-", "M-C-S-",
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
            return std::string{modifiers[digit - '2']} + std::string{key};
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
