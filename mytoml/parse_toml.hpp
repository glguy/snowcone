/**
 * @file parse_toml.hpp
 * @brief The Lua function that turns TOML text into Lua tables
 *
 */
#pragma once

struct lua_State;

namespace mytoml {
/// parse_toml(text): parse text as a TOML 1.1 document. Returns the root
/// table, or nil and a message naming the positions of at most five
/// problems. Arrays become sequences, tables string-keyed tables, and
/// booleans, integers, floats and strings the matching Lua values (an empty
/// array and an empty table are both {}). Dates and times are rejected.
///
/// parse_toml(text, {layout = true}) also gives each table and array a
/// metatable whose __toml says how it is written, for format_toml:
///   kind      'table' or 'array'
///   fmt       how it is written, an opaque string
///   comments  the comment lines attached to it, if any
///   order     a table's keys, in the order of the file
///   items     by key or index, {type, fmt, comments, value} for each value
///             in it that isn't a table or array; type is 'string',
///             'integer', 'floating' or 'boolean', and value is a number's
///             value, since its format is kept only while it is unchanged
///
/// Raises an error only when text is not a string or number, or the
/// options are not a table.
auto l_parse_toml(lua_State*) -> int;
}
