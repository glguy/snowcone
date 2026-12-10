#include "irc/message.hpp"

#include <luahelpers/boundary.hpp>
#include <luahelpers/strings.hpp>

#include <ircmsg.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <algorithm>
#include <charconv> // from_chars
#include <cstdint>
#include <cstring>
#include <iterator>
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

    // a numeric is exactly three digits; 1, 0001 or -1 is no numeric
    lua_Integer code;
    auto const [last, ec] = std::from_chars(msg.command.begin(), msg.command.end(), code);
    if (msg.command.size() == 3 && msg.command.front() != '-' && ec == std::errc{} && last == msg.command.end())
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

/**
 * @brief Lua binding for RFC 1459 case mapping.
 *
 * Converts the input string to its uppercase form according to RFC 1459 rules,
 * which are used for case-insensitive comparisons in IRC. In addition to ASCII
 * uppercase conversion, '{', '}', '|' and '~' map to '[', ']', '\\' and '^'
 * respectively.
 *
 * param:   string input text to normalize
 * return:  string IRC case normalized text
 *
 * @param L Lua state
 * @return int 1
 */
auto l_irccase(lua_State* const L) -> int
{
    char const* const charmap = "\x00\x01\x02\x03\x04\x05\x06\x07"
                                "\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f"
                                "\x10\x11\x12\x13\x14\x15\x16\x17"
                                "\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f"
                                " !\"#$%&'()*+,-./0123456789:;<=>?"
                                "@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_"
                                "`ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^\x7f"
                                "\x80\x81\x82\x83\x84\x85\x86\x87"
                                "\x88\x89\x8a\x8b\x8c\x8d\x8e\x8f"
                                "\x90\x91\x92\x93\x94\x95\x96\x97"
                                "\x98\x99\x9a\x9b\x9c\x9d\x9e\x9f"
                                "\xa0\xa1\xa2\xa3\xa4\xa5\xa6\xa7"
                                "\xa8\xa9\xaa\xab\xac\xad\xae\xaf"
                                "\xb0\xb1\xb2\xb3\xb4\xb5\xb6\xb7"
                                "\xb8\xb9\xba\xbb\xbc\xbd\xbe\xbf"
                                "\xc0\xc1\xc2\xc3\xc4\xc5\xc6\xc7"
                                "\xc8\xc9\xca\xcb\xcc\xcd\xce\xcf"
                                "\xd0\xd1\xd2\xd3\xd4\xd5\xd6\xd7"
                                "\xd8\xd9\xda\xdb\xdc\xdd\xde\xdf"
                                "\xe0\xe1\xe2\xe3\xe4\xe5\xe6\xe7"
                                "\xe8\xe9\xea\xeb\xec\xed\xee\xef"
                                "\xf0\xf1\xf2\xf3\xf4\xf5\xf6\xf7"
                                "\xf8\xf9\xfa\xfb\xfc\xfd\xfe\xff";

    auto const str = check_string_view(L, 1);

    luaL_Buffer B;
    auto const output = luaL_buffinitsize(L, &B, str.size());
    std::transform(std::begin(str), std::end(str), output, [charmap](char c) {
        return charmap[uint8_t(c)];
    });
    luaL_pushresultsize(&B, str.size());
    return 1;
}

} // namespace

luaL_Reg const message_lib[]{
    {"irccase", boundary<l_irccase>},
    {"parse_irc", boundary<l_parse_irc>},
    {"parse_irc_tags", boundary<l_parse_irc_tags>},
    {}
};
