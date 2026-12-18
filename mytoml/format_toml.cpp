/**
 * @file format_toml.cpp
 * @brief format_toml: Lua tables to TOML text, written as the layouts that
 * parse_toml's layout mode gave them say
 *
 */
#include "format_toml.hpp"
#include "layout.hpp"
#include "toml.hpp"

#include <utf8.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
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

using Value = toml::ordered_value;

// Deeper nesting than this is refused; configuration is a few levels deep
constexpr int max_depth = 100;

/// Stack positions of the field names a layout is read by. They are pushed
/// before anything is read, so reading never pushes a new string: none of
/// the Lua calls the Reader makes can raise, and C++ objects can't be
/// skipped by a Lua error.
struct Names
{
    int toml, kind, fmt, comments, order, items, type, value;
};

auto string_at(lua_State* const L, int const idx) -> std::string_view
{
    std::size_t len;
    auto const s = lua_tolstring(L, idx, &len);
    return {s, len};
}

/// The fewest significant digits that write x so it reads back as x;
/// toml11's default, 6, would round most numbers
auto shortest_precision(double const x) -> std::size_t
{
    char buf[64];
    for (int prec = 1; prec < 17; ++prec)
    {
        std::snprintf(buf, sizeof buf, "%.*g", prec, x);
        if (std::strtod(buf, nullptr) == x) { return static_cast<std::size_t>(prec); }
    }
    return 17;
}

/// The precision to write x with: the shortest that reads back, widened to
/// the digits before the point, since %g, as toml11 writes, uses an
/// exponent when there are more of those than the precision: 100.0 would
/// be 1e+02. Up to 16 of them; numbers larger than that keep the exponent.
auto float_precision(double const x) -> std::size_t
{
    auto const prec = shortest_precision(x);
    char buf[64];
    std::snprintf(buf, sizeof buf, "%.*e", static_cast<int>(prec) - 1, x);
    auto const e = std::strchr(buf, 'e');
    if (e == nullptr) { return prec; } // inf or nan
    auto const exponent = std::strtol(e + 1, nullptr, 10);
    if (exponent < 0 || exponent >= 16) { return prec; }
    return std::max(prec, static_cast<std::size_t>(exponent) + 1);
}

/// TOML text is UTF-8, so a string or key that isn't would make a file
/// that can't be read back
auto is_utf8(std::string_view const text) -> bool
{
    return valid_utf8_prefix(text) == text.size();
}

/// Append key to out as TOML writes it: bare when it can be, else quoted,
/// so a key holding a dot isn't read as two
auto append_key(std::string& out, std::string_view const key) -> void
{
    auto const bare = [](unsigned char const c) {
        return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
            || c == '_' || c == '-';
    };
    if (not key.empty() && std::ranges::all_of(key, bare))
    {
        out += key;
        return;
    }
    out += '"';
    for (unsigned char const c : key)
    {
        if (c == '"' || c == '\\')
        {
            out += '\\';
            out += static_cast<char>(c);
        }
        else if (c < 0x20 || c == 0x7f)
        {
            char buf[8];
            std::snprintf(buf, sizeof buf, "\\u%04X", c);
            out += buf;
        }
        else
        {
            out += static_cast<char>(c);
        }
    }
    out += '"';
}

class Reader
{
    lua_State* L;
    Names names;
    std::vector<std::string> path;

public:
    std::string error;

    Reader(lua_State* const L, Names const names) : L{L}, names{names} {}

    /// The table at idx as a TOML table, as the top level must be. An
    /// empty one reads as an empty array, but here can only be a document
    /// with nothing in it.
    auto root(int const idx, Value& out) -> bool
    {
        if (not convert(idx, out, 0)) { return false; }
        if (out.is_array() && out.as_array().empty()) { out = Value(toml::ordered_table{}); }
        if (not out.is_table()) { return fail("the top level must be a table"); }
        return true;
    }

private:
    auto fail(std::string_view const what) -> bool
    {
        std::string where;
        for (auto const& p : path)
        {
            if (not where.empty()) { where += '.'; }
            append_key(where, p);
        }
        error = where.empty() ? std::string{what} : where + ": " + std::string{what};
        return false;
    }

    /// Push field `name` of the table at idx, raw, which may be nil
    auto field(int const idx, int const name) -> int
    {
        lua_pushvalue(L, name);
        return lua_rawget(L, idx);
    }

    /// Push the layout of the table at idx and return its position, or
    /// return 0 and push nothing when it has none
    auto push_layout(int const idx) -> int
    {
        if (not lua_getmetatable(L, idx)) { return 0; }
        if (field(lua_gettop(L), names.toml) != LUA_TTABLE)
        {
            lua_pop(L, 2);
            return 0;
        }
        lua_remove(L, -2); // the metatable
        return lua_gettop(L);
    }

    /// Give value the comments, and unless `comments_only` the format, in
    /// the layout at idx (a table's own, or an item's), and leave the stack
    /// as it was
    auto apply(int const idx, Value& value, bool const comments_only = false) -> void
    {
        auto const top = lua_gettop(L);
        if (not comments_only && field(idx, names.fmt) == LUA_TSTRING)
        {
            mytoml::layout::decode(lua_tostring(L, -1), value);
        }
        if (field(idx, names.comments) == LUA_TTABLE)
        {
            auto const comments = lua_gettop(L);
            for (lua_Integer i = 1; lua_rawgeti(L, comments, i) == LUA_TSTRING; ++i)
            {
                value.comments().push_back(std::string{string_at(L, -1)});
                lua_pop(L, 1);
            }
        }
        lua_settop(L, top);
    }

    /// Give the value at idx, converted to value, the layout `items` holds
    /// for it: its comments, and its format when that was made for a value
    /// of its type and, for a number, for this number, since a precision or
    /// digit grouping is only right for the number it was written for. The
    /// key is on top, and stays.
    auto apply_item(int const items, int const idx, Value& value) -> void
    {
        if (items == 0) { return; }
        auto const top = lua_gettop(L);
        lua_pushvalue(L, top);
        if (lua_rawget(L, items) == LUA_TTABLE)
        {
            auto const item = top + 1;
            auto fits = field(item, names.type) == LUA_TSTRING
                && string_at(L, -1) == mytoml::layout::type_name(value.type());
            if (fits && (value.is_integer() || value.is_floating()))
            {
                field(item, names.value);
                fits = lua_rawequal(L, -1, idx);
            }
            apply(item, value, not fits);
        }
        lua_settop(L, top);
        if (value.is_string()) { fit_string_format(value); }
    }

    /// A string style the text can't be written in becomes basic, which
    /// can write anything: a literal string can't hold its own quote or a
    /// control character, nor a single-line one a line break, nor a
    /// multiline one a carriage return, even in CR LF, which a reader may
    /// turn into LF; basic quotes write it as \r. A multiline
    /// string whose text starts with a line break needs one after the
    /// quotes, which TOML drops.
    static auto fit_string_format(Value& value) -> void
    {
        auto const& text = value.as_string();
        auto& f = value.as_string_fmt();
        auto const has_control = [&text](bool const multiline) {
            for (std::size_t i = 0; i < text.size(); ++i)
            {
                auto const c = static_cast<unsigned char>(text[i]);
                if (c == '\t') { continue; }
                if (multiline && c == '\n') { continue; }
                if (c < 0x20 || c == 0x7f) { return true; }
            }
            return false;
        };
        switch (f.fmt) {
            case toml::string_format::literal:
                if (text.find('\'') != text.npos || has_control(false)) {
                    f.fmt = toml::string_format::basic;
                }
                break;
            case toml::string_format::multiline_literal:
                if (text.find("\'\'\'") != text.npos || has_control(true)) {
                    f.fmt = toml::string_format::multiline_basic;
                }
                break;
            default:
                break;
        }
        if ((f.fmt == toml::string_format::multiline_basic || f.fmt == toml::string_format::multiline_literal)
            && (text.starts_with('\n') || text.starts_with("\r\n")))
        {
            f.start_with_newline = true;
        }
    }

    /// Whether the table at idx is an array: by its keys, or when it has
    /// none by its layout, else it is an empty array. [] and {} both read
    /// as an empty table, which may since have been given keys.
    auto is_array(int const idx, int const layout) -> bool
    {
        lua_pushnil(L);
        if (lua_next(L, idx))
        {
            lua_pop(L, 2);
            return lua_rawlen(L, idx) > 0;
        }
        if (layout != 0 && field(layout, names.kind) == LUA_TSTRING)
        {
            auto const array = string_at(L, -1) == "array";
            lua_pop(L, 1);
            return array;
        }
        if (layout != 0) { lua_pop(L, 1); }
        return true;
    }

    /// The value at idx, then the layout `items` holds for it (0 for none)
    /// when the key it has there is on top. `keyed` is for a value under a
    /// key of a table, rather than in an array or the top level.
    auto convert(int const idx, Value& out, int const depth, int const items = 0, bool const keyed = false) -> bool
    {
        switch (lua_type(L, idx)) {
            case LUA_TBOOLEAN:
                out = Value(static_cast<bool>(lua_toboolean(L, idx)));
                break;
            case LUA_TNUMBER:
                if (lua_isinteger(L, idx)) {
                    out = Value(static_cast<std::int64_t>(lua_tointeger(L, idx)));
                } else {
                    auto const x = static_cast<double>(lua_tonumber(L, idx));
                    out = Value(x);
                    out.as_floating_fmt().prec = float_precision(x);
                }
                break;
            case LUA_TSTRING: {
                auto const text = string_at(L, idx);
                if (not is_utf8(text)) { return fail("a string isn't UTF-8, as TOML requires"); }
                out = Value(std::string{text});
                break;
            }
            case LUA_TTABLE:
                if (not convert_table(idx, out, depth + 1, keyed)) { return false; }
                // a table that has no comments of its own keeps those of
                // the value it took the place of, as a secret changing form
                if (out.comments().empty()) { apply_item(items, idx, out); }
                // where a comment goes there must be a header
                if (out.is_table() && not out.comments().empty()
                    && out.as_table_fmt().fmt == toml::table_format::implicit)
                {
                    out.as_table_fmt().fmt = toml::table_format::multiline;
                }
                return true;
            default:
                return fail(std::string{lua_typename(L, lua_type(L, idx))} + " values can't be written");
        }
        apply_item(items, idx, out);
        return true;
    }

    auto convert_table(int const idx, Value& out, int const depth, bool const keyed) -> bool
    {
        // the table's layout, order and items, a key and a value, then an
        // item's layout and four of its fields
        if (depth > max_depth || not lua_checkstack(L, 12))
        {
            return fail("nested too deeply");
        }
        auto const top = lua_gettop(L);
        auto const layout = push_layout(idx);
        auto const ok = is_array(idx, layout)
            ? convert_array(idx, out, layout, depth)
            : convert_record(idx, out, layout, depth, keyed);
        lua_settop(L, top);
        return ok;
    }

    auto convert_array(int const idx, Value& out, int const layout, int const depth) -> bool
    {
        out = Value(toml::ordered_array{});
        if (layout != 0) { apply(layout, out); }
        auto const items = layout != 0 && field(layout, names.items) == LUA_TTABLE ? lua_gettop(L) : 0;

        auto const n = static_cast<lua_Integer>(lua_rawlen(L, idx));
        lua_Integer count = 0;
        lua_pushnil(L);
        while (lua_next(L, idx))
        {
            lua_pop(L, 1);
            if (not lua_isinteger(L, -1) || lua_tointeger(L, -1) < 1 || lua_tointeger(L, -1) > n)
            {
                lua_pop(L, 1);
                return fail("an array has keys that aren't 1 to its length");
            }
            ++count;
        }
        if (count != n) { return fail("an array has holes"); }

        auto& array = out.as_array();
        array.reserve(static_cast<std::size_t>(n));
        for (lua_Integer i = 1; i <= n; ++i)
        {
            path.push_back(std::to_string(i));
            lua_rawgeti(L, idx, i);
            lua_pushinteger(L, i); // the key, for its layout in items
            Value element;
            if (not convert(lua_gettop(L) - 1, element, depth, items)) { return false; }
            lua_pop(L, 2);
            array.push_back(std::move(element));
            path.pop_back();
        }

        // [[headers]] only for an array of tables, with one to write
        auto& fmt = out.as_array_fmt();
        if (fmt.fmt == toml::array_format::array_of_tables
            && (array.empty()
                || not std::ranges::all_of(array, [](Value const& v) { return v.is_table(); })))
        {
            fmt.fmt = toml::array_format::default_format;
        }
        return true;
    }

    auto convert_record(int const idx, Value& out, int const layout, int const depth, bool const keyed) -> bool
    {
        out = Value(toml::ordered_table{});
        if (layout != 0) { apply(layout, out); }
        auto const items = layout != 0 && field(layout, names.items) == LUA_TTABLE ? lua_gettop(L) : 0;
        auto& table = out.as_table();

        auto const add = [&](int const value_idx) -> bool {
            // the key is on top
            auto const key = std::string{string_at(L, -1)};
            if (not is_utf8(key)) { return fail("a key isn't UTF-8, as TOML requires"); }
            path.push_back(key);
            Value v;
            if (not convert(value_idx, v, depth, items, true)) { return false; }
            path.pop_back();
            table.push_back({key, std::move(v)});
            return true;
        };

        // first the keys the file had, in its order
        std::vector<std::string> placed;
        if (layout != 0 && field(layout, names.order) == LUA_TTABLE)
        {
            auto const order = lua_gettop(L);
            for (lua_Integer i = 1; lua_rawgeti(L, order, i) == LUA_TSTRING; ++i)
            {
                auto const key = std::string{string_at(L, -1)};
                lua_pushvalue(L, -1);
                if (std::ranges::find(placed, key) == placed.end()
                    && lua_rawget(L, idx) != LUA_TNIL)
                {
                    lua_insert(L, -2); // the value, then the key on top
                    if (not add(lua_gettop(L) - 1)) { return false; }
                    placed.push_back(key);
                }
                lua_pop(L, 2);
            }
            lua_pop(L, 1); // the nil ending order
        }

        // then the rest, sorted
        std::vector<std::string> rest;
        lua_pushnil(L);
        while (lua_next(L, idx))
        {
            lua_pop(L, 1);
            if (lua_type(L, -1) != LUA_TSTRING)
            {
                lua_pop(L, 1);
                return fail("a table has a key that isn't a string");
            }
            auto key = std::string{string_at(L, -1)};
            if (std::ranges::find(placed, key) == placed.end())
            {
                rest.push_back(std::move(key));
            }
        }
        std::ranges::sort(rest);
        for (auto const& key : rest)
        {
            // found again by walking the table: pushing the key could raise
            lua_pushnil(L);
            while (lua_next(L, idx))
            {
                if (string_at(L, -2) == key)
                {
                    lua_insert(L, -2); // the value, then the key on top
                    auto const ok = add(lua_gettop(L) - 1);
                    lua_pop(L, 2);
                    if (not ok) { return false; }
                    break;
                }
                lua_pop(L, 1);
            }
        }

        // A table is written through its subtables' headers alone just
        // when it holds only subtables with headers: one that holds a key
        // of its own, or a subtable without a header, gets a header, and
        // a [header] with nothing under it but other headers, and no
        // comment, isn't written. An array's tables keep their [[header]].
        auto const only_headed = not table.empty()
            && std::ranges::all_of(table, [](auto const& kv) {
                   auto const& v = kv.second;
                   if (v.is_table()) {
                       auto const f = v.as_table_fmt().fmt;
                       return f == toml::table_format::multiline || f == toml::table_format::implicit;
                   }
                   return v.is_array() && v.as_array_fmt().fmt == toml::array_format::array_of_tables;
               });
        auto& fmt = out.as_table_fmt();
        if (fmt.fmt == toml::table_format::implicit && not only_headed)
        {
            fmt.fmt = toml::table_format::multiline;
        }
        else if (fmt.fmt == toml::table_format::multiline && keyed && only_headed && out.comments().empty())
        {
            fmt.fmt = toml::table_format::implicit;
        }
        return true;
    }
};

/// Lua function: push the std::string that the light userdata at 1 points
/// to. l_format_toml runs it in protected mode, so a memory error can't
/// skip the destructors of the C++ objects it holds.
auto push_text(lua_State* const L) -> int
{
    auto const& text = *static_cast<std::string const*>(lua_touserdata(L, 1));
    lua_pushlstring(L, text.data(), text.size());
    return 1;
}

} // namespace

auto mytoml::l_format_toml(lua_State* const L) -> int
{
    luaL_checktype(L, 1, LUA_TTABLE);
    lua_settop(L, 1);
    // the field names, pushed before any C++ object exists
    Names const names{2, 3, 4, 5, 6, 7, 8, 9};
    lua_pushliteral(L, "__toml");
    lua_pushliteral(L, "kind");
    lua_pushliteral(L, "fmt");
    lua_pushliteral(L, "comments");
    lua_pushliteral(L, "order");
    lua_pushliteral(L, "items");
    lua_pushliteral(L, "type");
    lua_pushliteral(L, "value");

    char message[2048];
    auto status = LUA_OK;
    bool ok = false;
    try
    {
        Reader reader{L, names};
        Value root;
        if (reader.root(1, root))
        {
            auto text = toml::format(root, toml::spec::v(1, 1, 0));
            // one line break at the end, where toml11 leaves a blank line
            while (text.size() >= 2 && text.ends_with("\n\n")) { text.pop_back(); }
            lua_pushcfunction(L, push_text);
            lua_pushlightuserdata(L, const_cast<std::string*>(&text));
            status = lua_pcall(L, 1, 1, 0);
            ok = status == LUA_OK;
        }
        else
        {
            std::snprintf(message, sizeof message, "%s", reader.error.c_str());
        }
    }
    catch (std::exception const& err)
    {
        std::snprintf(message, sizeof message, "%s", err.what());
    }

    if (ok)
    {
        return 1;
    }
    if (status != LUA_OK)
    {
        return lua_error(L); // push_text's error, on top
    }
    luaL_pushfail(L);
    lua_pushstring(L, message);
    return 2;
}
