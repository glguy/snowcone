/**
 * @file layout.hpp
 * @brief How a TOML value is written, as a short string of numbers that
 * parse_toml hands to Lua and format_toml reads back
 *
 * Each string is the fields of one of toml11's format infos, in order,
 * separated by commas. Lua code treats it as opaque. A string that doesn't
 * read back is ignored, leaving the value in toml11's default format.
 * Suffixes, a toml11 extension that TOML itself doesn't have, are left out.
 */
#pragma once

#include "toml.hpp"

#include <cstddef>
#include <cstdio>

namespace mytoml::layout {

/// The name Lua sees for a type: string, integer, floating, boolean,
/// table or array
inline auto type_name(toml::value_t const type) -> char const*
{
    switch (type) {
        case toml::value_t::string:   return "string";
        case toml::value_t::integer:  return "integer";
        case toml::value_t::floating: return "floating";
        case toml::value_t::boolean:  return "boolean";
        case toml::value_t::table:    return "table";
        case toml::value_t::array:    return "array";
        default:                      return "other";
    }
}

/// The value's format into buf, which is always terminated. Writes "" for a
/// boolean, which has none.
template <typename Value>
auto encode(Value const& value, char* const buf, std::size_t const size) -> void
{
    buf[0] = '\0';
    switch (value.type()) {
        case toml::value_t::table: {
            auto const& f = value.as_table_fmt();
            std::snprintf(buf, size, "%d,%d,%d,%d,%d",
                static_cast<int>(f.fmt), static_cast<int>(f.indent_type),
                static_cast<int>(f.body_indent), static_cast<int>(f.name_indent),
                static_cast<int>(f.closing_indent));
            break;
        }
        case toml::value_t::array: {
            auto const& f = value.as_array_fmt();
            std::snprintf(buf, size, "%d,%d,%d,%d",
                static_cast<int>(f.fmt), static_cast<int>(f.indent_type),
                static_cast<int>(f.body_indent), static_cast<int>(f.closing_indent));
            break;
        }
        case toml::value_t::string: {
            auto const& f = value.as_string_fmt();
            std::snprintf(buf, size, "%d,%d",
                static_cast<int>(f.fmt), static_cast<int>(f.start_with_newline));
            break;
        }
        case toml::value_t::integer: {
            auto const& f = value.as_integer_fmt();
            std::snprintf(buf, size, "%d,%d,%zu,%zu",
                static_cast<int>(f.fmt), static_cast<int>(f.uppercase), f.width, f.spacer);
            break;
        }
        case toml::value_t::floating: {
            auto const& f = value.as_floating_fmt();
            std::snprintf(buf, size, "%d,%zu", static_cast<int>(f.fmt), f.prec);
            break;
        }
        default:
            break;
    }
}

/// Set the value's format from text made by encode, for a value of the
/// same type. Text that doesn't read back leaves the format as it is.
template <typename Value>
auto decode(char const* const text, Value& value) -> void
{
    int a = 0, b = 0, c = 0, d = 0, e = 0;
    std::size_t x = 0, y = 0;
    switch (value.type()) {
        case toml::value_t::table:
            if (std::sscanf(text, "%d,%d,%d,%d,%d", &a, &b, &c, &d, &e) == 5
                && a >= 0 && a <= 4 && b >= 0 && b <= 2) {
                auto& f = value.as_table_fmt();
                f.fmt = static_cast<toml::table_format>(a);
                f.indent_type = static_cast<toml::indent_char>(b);
                f.body_indent = c;
                f.name_indent = d;
                f.closing_indent = e;
            }
            break;
        case toml::value_t::array:
            if (std::sscanf(text, "%d,%d,%d,%d", &a, &b, &c, &d) == 4
                && a >= 0 && a <= 3 && b >= 0 && b <= 2) {
                auto& f = value.as_array_fmt();
                f.fmt = static_cast<toml::array_format>(a);
                f.indent_type = static_cast<toml::indent_char>(b);
                f.body_indent = c;
                f.closing_indent = d;
            }
            break;
        case toml::value_t::string:
            if (std::sscanf(text, "%d,%d", &a, &b) == 2 && a >= 0 && a <= 3) {
                auto& f = value.as_string_fmt();
                f.fmt = static_cast<toml::string_format>(a);
                f.start_with_newline = b != 0;
            }
            break;
        case toml::value_t::integer:
            if (std::sscanf(text, "%d,%d,%zu,%zu", &a, &b, &x, &y) == 4 && a >= 0 && a <= 3) {
                auto& f = value.as_integer_fmt();
                f.fmt = static_cast<toml::integer_format>(a);
                f.uppercase = b != 0;
                f.width = x;
                f.spacer = y;
            }
            break;
        case toml::value_t::floating:
            if (std::sscanf(text, "%d,%zu", &a, &x) == 2 && a >= 0 && a <= 3) {
                auto& f = value.as_floating_fmt();
                f.fmt = static_cast<toml::floating_format>(a);
                f.prec = x;
            }
            break;
        default:
            break;
    }
}

} // namespace mytoml::layout
