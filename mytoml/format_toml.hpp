/**
 * @file format_toml.hpp
 * @brief The Lua function that turns Lua tables into TOML text
 *
 */
#pragma once

struct lua_State;

namespace mytoml {
/// format_toml(table): write table as a TOML 1.1 document. Returns the
/// text, or nil and a message naming where the value that couldn't be
/// written is. A table written as parse_toml's layout mode read it keeps
/// its layout: the order of its keys, their comments, and how each value
/// was written, so far as it fits: a changed number takes the default
/// format, and a changed string basic quotes when its own can't write it.
/// A table put in place of a value keeps that value's comments when it
/// has none of its own. Keys it didn't have come after, sorted, in
/// toml11's default format. A table with keys is an array when it has a
/// length; an empty one is what its layout says, else an array. A table
/// under a key holding only subtables with headers, and without comments,
/// is written through their headers alone, with no [header] of its own.
/// The text ends in one line break. Raises an error only when the
/// argument is not a table.
auto l_format_toml(lua_State*) -> int;
}
