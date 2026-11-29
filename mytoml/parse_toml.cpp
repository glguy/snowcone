/**
 * @file parse_toml.cpp
 * @brief parse_toml: TOML text to Lua values, with error messages that
 * give positions but not the text of the file
 *
 */
#include "parse_toml.hpp"
#include "layout.hpp"
#include "toml.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdio>
#include <exception>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

namespace {

// An error message lists this many problems at most, then counts the rest;
// the later ones are usually consequences of the first.
constexpr std::size_t max_reported_errors = 5;

/// "line L, column C" for the start of location, both counted from 1
auto position(toml::source_location const& location) -> std::string
{
    return "line " + std::to_string(location.first_line_number())
        + ", column " + std::to_string(location.first_column_number());
}

/// Drop the leading "toml::function:" from an error title, if present:
/// "toml::parse_array: missing bracket" becomes "missing bracket"
auto strip_function_name(std::string_view title) -> std::string_view
{
    if (title.starts_with("toml::")) {
        auto const colon = title.find(':', 6);
        if (colon != title.npos) {
            title.remove_prefix(colon + 1);
            title.remove_prefix(std::min(title.find_first_not_of(' '), title.size()));
        }
    }
    return title;
}

/// One error as a single line: its first position and title, then each
/// position with its note. Only positions and the library's own words:
/// toml::format_error would quote the source line, and configuration files
/// can hold secrets.
auto describe(toml::error_info const& error) -> std::string
{
    std::string result;
    auto const title = strip_function_name(error.title());
    bool first = true;
    for (auto const& [location, note] : error.locations())
    {
        if (first) {
            result += position(location) + ": ";
            result += title;
            first = false;
        } else {
            result += "; " + position(location);
        }
        // one note spells out CR LF, which would break up the line
        auto const printable = std::ranges::none_of(
            note, [](unsigned char const c) { return c < 0x20; });
        if (printable && note != "here") {
            result += " (" + note + ")";
        }
    }
    return result;
}

/// All errors, one per line, skipping a line that repeats the one before.
/// After max_reported_errors lines, the rest are counted: "and N more".
auto describe(std::vector<toml::error_info> const& errors) -> std::string
{
    std::string result;
    std::string previous;
    std::size_t reported = 0;
    std::size_t more = 0;
    for (auto const& error : errors)
    {
        // recovery can report one mistake at several levels of nesting
        auto line = describe(error);
        if (line == previous) { continue; }

        if (reported == max_reported_errors) {
            ++more;
        } else {
            if (reported > 0) { result += '\n'; }
            result += line;
            ++reported;
        }
        previous = std::move(line);
    }
    if (more > 0) {
        result += "\nand " + std::to_string(more) + " more";
    }
    return result;
}

/// Set field `name` of the table on top to the value's comments, if it
/// has any
template <typename Value>
auto set_comments(lua_State* const L, Value const& value) -> void
{
    auto const& comments = value.comments();
    if (comments.empty()) { return; }
    lua_createtable(L, static_cast<int>(comments.size()), 0);
    lua_Integer i = 1;
    for (auto const& comment : comments)
    {
        lua_pushlstring(L, comment.data(), comment.size());
        lua_rawseti(L, -2, i++);
    }
    lua_setfield(L, -2, "comments");
}

/// Set field `fmt` of the table on top to how the value is written
template <typename Value>
auto set_fmt(lua_State* const L, Value const& value) -> void
{
    char buf[64];
    mytoml::layout::encode(value, buf, sizeof buf);
    lua_pushstring(L, buf);
    lua_setfield(L, -2, "fmt");
}

/// Push the layout of a value that isn't a table or array, for its
/// parent's `items`: {type, fmt, comments, value}
template <typename Value>
auto push_item_layout(lua_State* const L, Value const& value) -> void
{
    lua_createtable(L, 0, 3);
    lua_pushstring(L, mytoml::layout::type_name(value.type()));
    lua_setfield(L, -2, "type");
    set_fmt(L, value);
    set_comments(L, value);
    // a number's format fits only the number it was written for
    if (value.is_integer()) {
        lua_pushinteger(L, value.as_integer());
        lua_setfield(L, -2, "value");
    } else if (value.is_floating()) {
        lua_pushnumber(L, value.as_floating());
        lua_setfield(L, -2, "value");
    }
}

/// Push value converted to Lua (see l_parse_toml). Returns null, or the
/// value it couldn't convert: a date or time, or a table or array nested
/// past the room on the Lua stack. Values pushed before are left on the
/// stack. Nothing here needs destroying, so a Lua error can unwind it.
/// With `layout`, each table and array gets a metatable whose __toml is
/// how it is written (see parse_toml.hpp).
template <typename Value>
auto push_toml(lua_State* const L, Value const& value, bool const layout) -> Value const*
{
    // Each level of nesting holds its table, with layout its layout, order
    // and items, and for a TOML table the key being set, on the stack
    if (not lua_checkstack(L, 8))
    {
        return &value;
    }

    switch (value.type()) {
        case toml::value_t::array: {
            auto const & array = value.as_array();
            lua_createtable(L, array.size(), 0);
            auto const t = lua_gettop(L);
            if (layout) {
                lua_createtable(L, 0, 4);
                lua_pushliteral(L, "array");
                lua_setfield(L, -2, "kind");
                set_fmt(L, value);
                set_comments(L, value);
                lua_newtable(L); // items
            }
            lua_Integer i = 1;
            for (auto& x : array)
            {
                if (auto const unconverted = push_toml(L, x, layout))
                {
                    return unconverted;
                }
                lua_rawseti(L, t, i);
                if (layout && not x.is_array() && not x.is_table()) {
                    push_item_layout(L, x);
                    lua_rawseti(L, -2, i);
                }
                ++i;
            }
            if (layout) {
                lua_setfield(L, -2, "items");
                lua_createtable(L, 0, 1);
                lua_insert(L, -2);
                lua_setfield(L, -2, "__toml");
                lua_setmetatable(L, t);
            }
            return nullptr;
        }

        case toml::value_t::table: {
            auto const & table = value.as_table();
            lua_createtable(L, 0, table.size());
            auto const t = lua_gettop(L);
            if (layout) {
                lua_createtable(L, 0, 5);
                lua_pushliteral(L, "table");
                lua_setfield(L, -2, "kind");
                set_fmt(L, value);
                set_comments(L, value);
                lua_createtable(L, table.size(), 0); // order, at t + 2
                lua_newtable(L); // items, at t + 3
            }
            lua_Integer i = 1;
            for (auto& [k, v] : table)
            {
                lua_pushlstring(L, k.data(), k.length());
                if (layout) {
                    lua_pushvalue(L, -1);
                    lua_rawseti(L, t + 2, i++);
                }
                if (auto const unconverted = push_toml(L, v, layout))
                {
                    return unconverted;
                }
                if (layout && not v.is_array() && not v.is_table()) {
                    lua_pushvalue(L, -2);
                    push_item_layout(L, v);
                    lua_rawset(L, t + 3);
                }
                lua_settable(L, t);
            }
            if (layout) {
                lua_setfield(L, t + 1, "items");
                lua_setfield(L, t + 1, "order");
                lua_createtable(L, 0, 1);
                lua_insert(L, -2);
                lua_setfield(L, -2, "__toml");
                lua_setmetatable(L, t);
            }
            return nullptr;
        }

        case toml::value_t::boolean:
            lua_pushboolean(L, value.as_boolean());
            return nullptr;

        case toml::value_t::floating:
            lua_pushnumber(L, value.as_floating());
            return nullptr;

        case toml::value_t::integer:
            lua_pushinteger(L, value.as_integer());
            return nullptr;

        case toml::value_t::string: {
            auto const & string = value.as_string();
            lua_pushlstring(L, string.data(), string.size());
            return nullptr;
        }

        default:
            return &value;
    }
}

/// Why push_toml couldn't convert value
template <typename Value>
auto unconverted_message(Value const& value) -> std::string
{
    if (value.is_array() || value.is_table())
    {
        return "toml nesting too deep";
    }
    return position(value.location()) + ": " + toml::to_string(value.type()) + " values are not supported";
}

/// A document to convert, and what of it push_toml couldn't convert
template <typename Value>
struct Conversion
{
    Value const* document;
    bool layout;
    Value const* unconverted;
};

/// Lua function: convert the Conversion that the light userdata at 1
/// points to, and return the value. l_parse_toml runs it in protected mode,
/// so a memory error can't skip the destructors of the C++ objects it holds.
template <typename Value>
auto convert(lua_State* const L) -> int
{
    auto& conversion = *static_cast<Conversion<Value>*>(lua_touserdata(L, 1));
    conversion.unconverted = push_toml(L, *conversion.document, conversion.layout);
    return 1;
}

/// parse's status when it pushed the value
constexpr int pushed = -1;

/// Parse src as TOML 1.1 with the type config TC, and push the value,
/// returning `pushed`. Otherwise give set_message the message and return
/// LUA_OK, or return the status of a conversion that raised, its error on
/// top.
template <typename TC, typename SetMessage>
auto parse(lua_State* const L, char const* const src, std::size_t const len, bool const layout,
    SetMessage const& set_message) -> int
{
    using Value = toml::basic_value<TC>;
    auto const result = toml::try_parse<TC>(
        std::vector<unsigned char>(src, src + len), "", toml::spec::v(1, 1, 0));
    if (result.is_err())
    {
        set_message(describe(result.as_err()));
        return LUA_OK;
    }
    Conversion<Value> conversion{&result.as_ok(), layout, nullptr};
    lua_pushcfunction(L, convert<Value>);
    lua_pushlightuserdata(L, &conversion);
    auto const status = lua_pcall(L, 1, 1, 0);
    if (status == LUA_OK)
    {
        if (nullptr == conversion.unconverted)
        {
            return pushed;
        }
        lua_pop(L, 1); // what was converted
        set_message(unconverted_message(*conversion.unconverted));
    }
    return status;
}

} // namespace

auto mytoml::l_parse_toml(lua_State* const L) -> int
{
    std::size_t len;
    auto const src = luaL_checklstring(L, 1, &len);
    bool layout = false;
    if (not lua_isnoneornil(L, 2))
    {
        luaL_checktype(L, 2, LUA_TTABLE);
        lua_getfield(L, 2, "layout");
        layout = lua_toboolean(L, -1);
        lua_pop(L, 1);
    }

    // Lua calls that can raise come after every C++ object here is gone,
    // or run in protected mode: the error message is copied out to push
    char message[2048];
    auto const set_message = [&message](std::string const& text) {
        std::snprintf(message, sizeof message, "%s", text.c_str());
    };
    auto status = LUA_OK;
    try
    {
        // with layout, keys keep the order of the file
        status = layout
            ? parse<toml::ordered_type_config>(L, src, len, true, set_message)
            : parse<toml::type_config>(L, src, len, false, set_message);
    }
    catch (std::exception const& err)
    {
        set_message(err.what());
    }

    if (status == pushed)
    {
        return 1;
    }
    if (status != LUA_OK)
    {
        return lua_error(L); // the conversion's error, on top
    }
    luaL_pushfail(L);
    lua_pushstring(L, message);
    return 2;
}
