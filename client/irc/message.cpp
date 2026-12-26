#include "irc/message.hpp"

#include <luahelpers/boundary.hpp>
#include <luahelpers/strings.hpp>

#include <ircmsg.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <charconv> // from_chars
#include <cstring>
#include <system_error>

auto pushircmsg(lua_State* const L, ircmsg const& msg) -> void
{
    lua_createtable(L, msg.args.size(), 3);
    pushtags(L, msg.tags);
    lua_setfield(L, -2, "tags");

    if (not msg.source.empty())
    {
        push_string(L, msg.source);
        lua_setfield(L, -2, "source");
    }

    // The parser lets a command be only letters or exactly three digits
    if (lua_Integer code; msg.command.size() == 3
        && std::from_chars(msg.command.begin(), msg.command.end(), code).ec == std::errc{})
    {
        lua_pushinteger(L, code);
    }
    else
    {
        push_string(L, msg.command);
    }
    lua_setfield(L, -2, "command");

    int argix = 1;
    for (auto const arg : msg.args)
    {
        push_string(L, arg);
        lua_rawseti(L, -2, argix++);
    }
}

auto pushtags(lua_State* const L, std::vector<irctag> const& tags) -> void
{
    lua_createtable(L, 0, tags.size());
    for (auto&& tag : tags)
    {
        push_string(L, tag.key);
        push_string(L, tag.val);
        lua_settable(L, -3);
    }
}

namespace {

/**
 * @brief Parses a string using IRC tags format.
 *
 * IRC tags are key-value pairs separated by ';'. Each key is optionally
 * followed by a value. The value is delimited with an '='. Escaped characters
 * in the value position are unescaped. Omitted values are treated as empty
 * string values.
 *
 * Example: key1=value1;key2=value2
 *
 * param:       string input Tag input string
 * return[1]:   table key/value pairs
 * return[2]:   nil failure indicator
 * return[2]:   string failure reason
 *
 * @param L Lua state
 * @return int 1 on success; 2 on failure
 */
auto l_parse_irc_tags(lua_State* const L) -> int
{
    // The parser works on a NUL-terminated copy, so a NUL would end the line
    auto const txt = check_c_string(L, 1);

    try
    {
        luaL_Buffer B;
        auto const buf = luaL_buffinitsize(L, &B, txt.size() + 1);
        std::memcpy(buf, txt.data(), txt.size() + 1);
        pushtags(L, parse_irc_tags(buf));
        return 1;
    }
    catch (irc_parse_error const& e)
    {
        luaL_pushfail(L);
        lua_pushstring(L, e.what());
        return 2;
    }
}

/**
 * @brief Parses one IRC message line, without its CR LF terminator.
 *
 * The parsed message has the following keys:
 * - "tags": a required, potentially empty table of the key-value pairs of the tags of the message
 * - "source": an optional field containing the source of the message
 * - "command": a required field containing the string name or integer numeric of the command
 * - [1..]: arguments of the command are stored in integer fields starting a 1
 * 
 * param:       string input IRC message line
 * return[1]:   table IRC message
 * return[2]:   nil failure indicator
 * return[2]:   string failure reason
 *
 * @param L Lua state
 * @return int 1 on success; 2 on failure
 */
auto l_parse_irc(lua_State* const L) -> int
{
    // The parser works on a NUL-terminated copy, so a NUL would end the line
    auto const txt = check_c_string(L, 1);
    try
    {
        luaL_Buffer B;
        auto const buf = luaL_buffinitsize(L, &B, txt.size() + 1);
        std::memcpy(buf, txt.data(), txt.size() + 1);
        pushircmsg(L, parse_irc_message(buf));
        return 1;
    }
    catch (irc_parse_error const& e)
    {
        luaL_pushfail(L);
        lua_pushstring(L, e.what());
        return 2;
    }
}

} // namespace

luaL_Reg const message_lib[]{
    {"parse_irc", boundary<l_parse_irc>},
    {"parse_irc_tags", boundary<l_parse_irc_tags>},
    {}
};
