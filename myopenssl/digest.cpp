/***
digest object, from myopenssl.get_digest

Closing (or collecting) a digest frees it, and later use raises
"digest already closed".

@classmod digest
*/

#include "digest.hpp"
#include "errors.hpp"
#include "owned.hpp"

#include <luahelpers/strings.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>

#include <climits>
#include <cstddef>

namespace myopenssl {

/// Registry name of the digest metatable
static char const digest_name[] = "EVP_MD*";

auto check_digest(lua_State* const L, int const arg) -> EVP_MD const*
{
    auto const md = *static_cast<EVP_MD const**>(luaL_checkudata(L, arg, digest_name));
    luaL_argcheck(L, nullptr != md, arg, "digest already closed");
    return md;
}

auto test_digest(lua_State* const L, int const arg) -> EVP_MD const*
{
    auto const md = static_cast<EVP_MD const**>(luaL_testudata(L, arg, digest_name));
    return md ? *md : nullptr;
}

namespace {

    using MdCtx = Owned<EVP_MD_CTX, EVP_MD_CTX_free>;

    /// Whether the digest is an extendable-output function (SHAKE), whose
    /// output can be any length
    auto is_xof(EVP_MD const* const type) -> bool
    {
        return 0 != (EVP_MD_get_flags(type) & EVP_MD_FLAG_XOF);
    }

    /// Push the digest of data in `length` bytes, from an XOF
    auto push_xof(lua_State* const L, EVP_MD const* const type, char const* const data, std::size_t const count, lua_Integer const length) -> void
    {
        auto& ctx = MdCtx::push(L);
        ctx = EVP_MD_CTX_new();
        if (nullptr == ctx)
        {
            openssl_failure(L, "EVP_MD_CTX_new");
        }
        if (1 != EVP_DigestInit_ex(ctx, type, nullptr))
        {
            openssl_failure(L, "EVP_DigestInit_ex");
        }
        if (1 != EVP_DigestUpdate(ctx, data, count))
        {
            openssl_failure(L, "EVP_DigestUpdate");
        }

        luaL_Buffer B;
        auto const md = reinterpret_cast<unsigned char*>(luaL_buffinitsize(L, &B, length));
        if (1 != EVP_DigestFinalXOF(ctx, md, static_cast<std::size_t>(length)))
        {
            openssl_failure(L, "EVP_DigestFinalXOF");
        }
        luaL_pushresultsize(&B, length);
        MdCtx::reset(ctx);
        lua_remove(L, -2); // the empty box
    }

    luaL_Reg const DigestMethods[]{

        /***
        Compute digest on input text

        @function digest:digest
        @tparam string data data to digest
        @tparam[opt] integer length output length in bytes, 1 to INT_MAX:
        required for an XOF (digest:xof) with no default length, and
        refused for any other digest
        @treturn string digest bytes
        @raise on a length for a digest that isn't an XOF, or openssl
        error on failure
        */
        {"digest", [](auto const L) {
             // Process arguments
             auto const type = check_digest(L, 1);
             std::size_t count;
             auto const data = luaL_checklstring(L, 2, &count);

             if (not lua_isnoneornil(L, 3))
             {
                 auto const length = luaL_checkinteger(L, 3);
                 luaL_argcheck(L, is_xof(type), 3, "not an XOF");
                 luaL_argcheck(L, 1 <= length && length <= INT_MAX, 3, "out of range");
                 push_xof(L, type, data, count, length);
                 return 1;
             }

             // Prepare the buffer
             luaL_Buffer B;
             auto const md = reinterpret_cast<unsigned char*>(luaL_buffinitsize(L, &B, EVP_MAX_MD_SIZE));

             // Perform the digest
             unsigned int size;
             auto const success = EVP_Digest(data, count, md, &size, type, nullptr);

             if (0 >= success)
             {
                 openssl_failure(L, "EVP_Digest");
             }

             // Push results
             luaL_pushresultsize(&B, size);
             return 1;
         }},

        /***
        Compute HMAC given data and key

        @function digest:hmac
        @tparam string data data to digest
        @tparam string key secret key
        @treturn string digest bytes
        @raise openssl error on failure
        */
        {"hmac", [](auto const L) {
             auto const type = check_digest(L, 1);
             std::size_t data_len;
             auto const data = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 2, &data_len));
             std::size_t key_len;
             auto const key = luaL_checklstring(L, 3, &key_len);
             luaL_argcheck(L, key_len <= INT_MAX, 3, "too long");

             luaL_Buffer B;
             auto const md = reinterpret_cast<unsigned char*>(luaL_buffinitsize(L, &B, EVP_MAX_MD_SIZE));

             unsigned int md_len;
             if (nullptr == HMAC(type, key, key_len, data, data_len, md, &md_len))
             {
                 openssl_failure(L, "HMAC");
             }

             luaL_pushresultsize(&B, md_len);
             return 1;
         }},

        /***
        Whether this digest is an extendable-output function, such as
        SHAKE, whose output can be any length
        @function digest:xof
        @treturn boolean
        */
        {"xof", [](auto const L) {
             lua_pushboolean(L, is_xof(check_digest(L, 1)));
             return 1;
         }},

        /***
        Size of this digest's output
        @function digest:size
        @treturn integer size in bytes (-1 if OpenSSL doesn't know it)
        */
        {"size", [](auto const L) {
             auto const digest = check_digest(L, 1);
             lua_pushinteger(L, EVP_MD_get_size(digest));
             return 1;
         }},

        /***
        Derive a key from a password with PBKDF2-HMAC
        @function digest:pbkdf2
        @tparam string password
        @tparam string salt
        @tparam integer iterations 1 to INT_MAX
        @tparam integer keylen output length in bytes, 0 to INT_MAX
        @treturn string derived key
        @raise openssl error on failure
        */
        {"pbkdf2", [](auto const L) {
             auto const digest = check_digest(L, 1);
             std::size_t passlen;
             auto const pass = luaL_checklstring(L, 2, &passlen);
             std::size_t saltlen;
             auto const salt = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 3, &saltlen));
             auto const iter = luaL_checkinteger(L, 4);
             auto const keylen = luaL_checkinteger(L, 5);
             luaL_argcheck(L, passlen <= INT_MAX, 2, "too long");
             luaL_argcheck(L, saltlen <= INT_MAX, 3, "too long");
             luaL_argcheck(L, 1 <= iter && iter <= INT_MAX, 4, "out of range");
             luaL_argcheck(L, 0 <= keylen && keylen <= INT_MAX, 5, "out of range");

             luaL_Buffer B;
             auto const out = reinterpret_cast<unsigned char*>(luaL_buffinitsize(L, &B, keylen));

             auto const result = PKCS5_PBKDF2_HMAC(pass, passlen, salt, saltlen, iter, digest, keylen, out);
             if (result == 0)
             {
                 openssl_failure(L, "PKCS5_PBKDF2_HMAC");
             }

             luaL_pushresultsize(&B, keylen);
             return 1;
         }},

        {}
    };

    /// __gc and __close: free the fetched digest
    auto l_gc(lua_State* const L) -> int
    {
        auto const digestPtr = static_cast<EVP_MD**>(luaL_checkudata(L, 1, digest_name));
        EVP_MD_free(*digestPtr);
        *digestPtr = nullptr;
        return 0;
    }

    /// Digest metamethods, registered without the dispatch boundary, so
    /// they leave the OpenSSL error queue alone
    luaL_Reg const DigestMT[]{
        {"__gc", l_gc},
        {"__close", l_gc},
        {}
    };

    /// Push an empty digest userdata and return its slot. A digest stored
    /// there is owned by the userdata and freed by its __gc, so store a
    /// fetched one there before anything else can raise.
    auto push_digest(lua_State* const L) -> EVP_MD*&
    {
        auto& digest = *static_cast<EVP_MD**>(lua_newuserdatauv(L, sizeof(EVP_MD*), 0));
        digest = nullptr;

        if (luaL_newmetatable(L, digest_name))
        {
            luaL_setfuncs(L, DigestMT, 0);
            luaL_newlibtable(L, DigestMethods);
            setfuncs(L, DigestMethods);
            lua_setfield(L, -2, "__index");
        }
        lua_setmetatable(L, -2);
        return digest;
    }

} // namespace

auto l_get_digest(lua_State* const L) -> int
{
    // Process arguments
    auto const name = check_c_string(L, 1).data();

    // Fetched rather than looked up with EVP_get_digestbyname, which in
    // some OpenSSL 3.0 releases (3.0.13, in Ubuntu 24.04) knows only the
    // legacy names: sha256, not SHA2-256 or SHA-256
    auto& digest = push_digest(L);
    digest = EVP_MD_fetch(nullptr, name, nullptr);
    if (digest == nullptr)
    {
        ERR_clear_error(); // the reason is that it has no such digest
        return luaL_error(L, "unknown digest '%s'", name);
    }

    return 1;
}

} // namespace myopenssl
