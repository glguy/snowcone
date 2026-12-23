#pragma once

// Lua digest userdata wrapping an OpenSSL EVP_MD fetched by name.

struct lua_State;

#include <openssl/evp.h>

namespace myopenssl {

/// Lua myopenssl.get_digest: see the LDoc in myopenssl.cpp.
auto l_get_digest(lua_State* L) -> int;
/// The digest at arg, or raise an argument error. Borrowed: the userdata
/// frees it when collected, so keep the userdata alive while it is used.
auto check_digest(lua_State* L, int arg) -> EVP_MD const*;
/// Like check_digest, but null when the value at arg isn't a digest
auto test_digest(lua_State* L, int arg) -> EVP_MD const*;

} // namespace myopenssl
