#pragma once

// Moving bytes between OpenSSL and Lua strings, by the ways OpenSSL has of
// giving and taking them.
//
// A callable given to these runs where a Lua error may longjmp past it, so
// it and what it captures must need no destructor.

#include "errors.hpp"
#include "invoke.hpp"
#include "owned.hpp"

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <openssl/bio.h>
#include <openssl/pem.h>

#include <climits>
#include <cstddef>
#include <cstring>

namespace myopenssl {

/// Raise a Lua error naming func, unless success says it worked: OpenSSL
/// returns 0 or less for a failure. The object in slot, boxed by Box, is
/// freed first.
template <typename Box, typename T>
auto check_success(lua_State* const L, T*& slot, int const success, char const* const func) -> void
{
    if (0 >= success)
    {
        Box::reset(slot);
        openssl_failure(L, func);
    }
}

/// Push what an OpenSSL function writes that is asked for its size first:
/// call(out, &len) with a null out sets len to the most it will write, and
/// again with a buffer of that size writes it, and sets len to its length.
/// Then, or on a failure, the context in slot is freed.
template <typename Box, typename T, typename F>
auto push_output(lua_State* const L, T*& slot, char const* const func, F const call) -> void
{
    std::size_t len;
    check_success<Box>(L, slot, call(nullptr, &len), func);

    luaL_Buffer B;
    auto const out = reinterpret_cast<unsigned char*>(luaL_buffinitsize(L, &B, len));
    check_success<Box>(L, slot, call(out, &len), func);

    Box::reset(slot);
    luaL_pushresultsize(&B, len);
}

using Bio = Owned<BIO, BIO_free_all>;

/// Push what write(bio) writes to a BIO
template <typename F>
auto push_written(lua_State* const L, char const* const func, F const write) -> void
{
    auto& bio = Bio::push(L);
    bio = BIO_new(BIO_s_mem());
    if (nullptr == bio)
    {
        openssl_failure(L, "BIO_new");
    }
    check_success<Bio>(L, bio, write(bio), func);

    char* data;
    auto const len = BIO_get_mem_data(bio, &data);
    lua_pushlstring(L, data, len);
    Bio::reset(bio);
}

/// Push the object in the PEM text at argument 1, decrypted by the password
/// at argument pass_arg when it is encrypted; without one the password is
/// empty, so OpenSSL never asks the terminal for it. push pushes an empty
/// userdata for the object, and read, named func, is the PEM_read_bio
/// function for its type.
template <typename T>
auto push_pem(
    lua_State* const L, int const pass_arg, T*& (*const push)(lua_State*),
    T* (*const read)(BIO*, T**, pem_password_cb*, void*), char const* const func
) -> void
{
    std::size_t text_len;
    auto const text = luaL_checklstring(L, 1, &text_len);
    std::size_t pass_len;
    auto const pass = luaL_optlstring(L, pass_arg, "", &pass_len);
    luaL_argcheck(L, text_len <= INT_MAX, 1, "too long");

    auto const cb = [pass, pass_len](char* const buf, int const size, int) -> int {
        if (size < 0 || static_cast<std::size_t>(size) < pass_len)
        {
            return -1; // the password doesn't fit
        }
        std::memcpy(buf, pass, pass_len);
        return static_cast<int>(pass_len);
    };

    auto& object = push(L);
    auto& bio = Bio::push(L);
    bio = BIO_new_mem_buf(text, static_cast<int>(text_len));
    if (nullptr == bio)
    {
        openssl_failure(L, "BIO_new_mem_buf");
    }

    using Invoker = Invoke<decltype(cb)>;
    object = read(bio, nullptr, Invoker::invoke, Invoker::prep(cb));
    Bio::reset(bio);

    if (nullptr == object)
    {
        openssl_failure(L, func);
    }
    lua_pop(L, 1); // the empty BIO box
}

} // namespace myopenssl
