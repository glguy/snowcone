#pragma once
/**
 * @file message.hpp
 * @brief IRC messages in Lua: parsing them, pushing them, and case mapping
 */

extern "C" {
#include <lauxlib.h>
}

#include <vector>

struct irctag;
struct ircmsg;

/// Push a table mapping each tag key to its value; a repeated key keeps its
/// last value
auto pushtags(lua_State* L, std::vector<irctag> const& tags) -> void;

/// Push a message table: `tags` (always present), `source` (only when
/// non-empty), `command` (an integer when the whole command parses as a
/// decimal integer, as numerics do, else the string) and the arguments at 1..n
auto pushircmsg(lua_State* L, ircmsg const& msg) -> void;

/// snowcone.parse_irc(line) --> message | nil, error;
/// snowcone.parse_irc_tags(tags) --> table | nil, error;
/// snowcone.irccase(text) --> text in RFC 1459 upper case
extern luaL_Reg const message_lib[];
