/***
public/private key object, from myopenssl.read_pem, read_raw, gen_pkey,
pkey_from_store or x509:get_pubkey

Closing (or collecting) a key frees it, and later use raises
"pkey already closed".

@classmod pkey
*/

#include "pkey.hpp"
#include "bignum.hpp"
#include "digest.hpp"
#include "errors.hpp"
#include "invoke.hpp"
#include "owned.hpp"
#include "transfer.hpp"

#include <luahelpers/strings.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
}

#include <openssl/core_names.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/params.h>
#include <openssl/pem.h>
#include <openssl/store.h>
#include <openssl/ui.h>
#include <openssl/x509.h>

#include <climits>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <string_view>

namespace myopenssl {

/// Registry name of the pkey metatable
static char const pkey_name[] = "EVP_PKEY*";

auto check_pkey(lua_State* const L, int const arg) -> EVP_PKEY*
{
    auto const pkey = *static_cast<EVP_PKEY**>(luaL_checkudata(L, arg, pkey_name));
    luaL_argcheck(L, nullptr != pkey, arg, "pkey already closed");
    return pkey;
}

auto test_pkey(lua_State* const L, int const arg) -> EVP_PKEY*
{
    auto const pkey = static_cast<EVP_PKEY**>(luaL_testudata(L, arg, pkey_name));
    return pkey ? *pkey : nullptr;
}

namespace {

    using PkeyCtx = Owned<EVP_PKEY_CTX, EVP_PKEY_CTX_free>;
    using MdCtx = Owned<EVP_MD_CTX, EVP_MD_CTX_free>;
    using Params = Owned<OSSL_PARAM, OSSL_PARAM_free>;
    using Cipher = Owned<EVP_CIPHER, EVP_CIPHER_free>;

    /// __gc and __close: free the key and mark the userdata closed. Safe to
    /// run again on a closed key.
    auto l_gc(lua_State* const L) -> int
    {
        auto const pkeyPtr = static_cast<EVP_PKEY**>(luaL_checkudata(L, 1, pkey_name));
        EVP_PKEY_free(*pkeyPtr);
        *pkeyPtr = nullptr;
        return 0;
    }

    /// Push a bignum with value
    auto push_int64(lua_State* const L, std::int64_t const value) -> void
    {
        auto const r = new_bignum(L);
        // the magnitude, as unsigned arithmetic, so INT64_MIN works too
        auto magnitude = value < 0 ? 0 - static_cast<std::uint64_t>(value) : static_cast<std::uint64_t>(value);
        unsigned char bytes[8];
        for (int i = 7; i >= 0; i--)
        {
            bytes[i] = static_cast<unsigned char>(magnitude & 0xff);
            magnitude >>= 8;
        }
        if (nullptr == BN_bin2bn(bytes, sizeof bytes, r))
        {
            openssl_failure(L, "BN_bin2bn");
        }
        BN_set_negative(r, value < 0);
    }

    /// Raise an argument error about the option called name
    [[noreturn]]
    auto option_error(lua_State* const L, int const arg, char const* const name, char const* const problem) -> void
    {
        luaL_argerror(L, arg, lua_pushfstring(L, "option '%s' %s", name, problem));
        std::abort(); // luaL_argerror doesn't return
    }

    /// The entry for name in settable, the parameters an operation takes, or
    /// null when there is none. One can be listed with several types, as
    /// pad-mode is for its names and its old numbers: the text is preferred,
    /// wherever it is in the list, as that is what the options document.
    auto find_settable(OSSL_PARAM const* const settable, char const* const name) -> OSSL_PARAM const*
    {
        OSSL_PARAM const* found = nullptr;
        for (auto known = settable; known && known->key; known++)
        {
            if (0 == strcmp(name, known->key))
            {
                if (OSSL_PARAM_UTF8_STRING == known->data_type)
                {
                    return known;
                }
                if (nullptr == found)
                {
                    found = known;
                }
            }
        }
        return found;
    }

    /// Raise unless each name in the table of options at arg is in settable,
    /// the parameters an operation takes, or null when it takes none
    auto check_option_names(lua_State* const L, int const arg, OSSL_PARAM const* const settable) -> void
    {
        for (lua_pushnil(L); lua_next(L, arg); lua_pop(L, 1))
        {
            auto const name = to_string_view(L, -2);
            luaL_argcheck(L, name && not has_nul(*name), arg, "option names must be strings without a NUL byte");
            if (nullptr == find_settable(settable, name->data()))
            {
                option_error(L, arg, name->data(), "is not one this operation takes");
            }
        }
    }

    /// The option at the top of the stack as a parameter of the type known
    /// describes. The parameter points into that stack slot's value, which
    /// can be replaced by its text, or to integer, so both must outlive it.
    auto option_param(lua_State* const L, int const arg, OSSL_PARAM const& known, std::int64_t& integer) -> OSSL_PARAM
    {
        switch (known.data_type)
        {
        case OSSL_PARAM_UTF8_STRING: {
            if (auto const md = test_digest(L, -1))
            {
                lua_pushstring(L, EVP_MD_get0_name(md));
                lua_replace(L, -2);
            }
            else if (lua_isinteger(L, -1))
            {
                lua_tostring(L, -1); // a salt length, which OpenSSL takes in decimal
            }
            auto const str = to_string_view(L, -1);
            if (not str || has_nul(*str))
            {
                option_error(L, arg, known.key, "must be a string without a NUL byte, an integer or a digest");
            }
            return OSSL_PARAM_construct_utf8_string(known.key, const_cast<char*>(str->data()), 0);
        }
        case OSSL_PARAM_OCTET_STRING: {
            auto const str = to_string_view(L, -1);
            if (not str)
            {
                option_error(L, arg, known.key, "must be a string");
            }
            return OSSL_PARAM_construct_octet_string(known.key, const_cast<char*>(str->data()), str->size());
        }
        case OSSL_PARAM_INTEGER:
        case OSSL_PARAM_UNSIGNED_INTEGER:
            if (not lua_isinteger(L, -1))
            {
                option_error(L, arg, known.key, "must be an integer");
            }
            integer = lua_tointeger(L, -1);
            return OSSL_PARAM_construct_int64(known.key, &integer);
        default:
            option_error(L, arg, known.key, "has an unsupported type");
        }
    }

    /// Raise unless ctx has the text param that was set on it. OpenSSL can
    /// ignore a pad-mode it doesn't know and carry on with its default, so
    /// a misspelled "pss" would sign as "pkcs1".
    auto check_taken(lua_State* const L, int const arg, EVP_PKEY_CTX* const ctx, OSSL_PARAM const& param) -> void
    {
        char taken[32] = "";
        OSSL_PARAM query[]{
            OSSL_PARAM_construct_utf8_string(param.key, taken, sizeof taken),
            OSSL_PARAM_construct_end(),
        };
        if (0 >= EVP_PKEY_CTX_get_params(ctx, query) || 0 != strcmp(taken, static_cast<char const*>(param.data)))
        {
            ERR_clear_error();
            option_error(L, arg, param.key, "has a value this operation doesn't take");
        }
    }

    /// Set the options in the table at arg, if there is one, on a started
    /// operation. Which there are, and their types, is up to the provider
    /// that implements the operation. They are set all at once, as some mean
    /// something only alongside others, and a table has no order.
    ///
    /// An RSA key must be given a pad-mode: the schemes don't interoperate,
    /// and OpenSSL's default is the oldest of them.
    ///
    /// Leaves values on the stack. A box must own ctx, since this raises.
    auto set_options(lua_State* const L, EVP_PKEY* const pkey, EVP_PKEY_CTX* const ctx, int const arg) -> void
    {
        auto const rsa = 1 == EVP_PKEY_is_a(pkey, "RSA");
        if (lua_isnoneornil(L, arg))
        {
            if (rsa)
            {
                option_error(L, arg, OSSL_PKEY_PARAM_PAD_MODE, "is required for an RSA key");
            }
            return;
        }
        luaL_checktype(L, arg, LUA_TTABLE);

        auto const settable = EVP_PKEY_CTX_settable_params(ctx);
        check_option_names(L, arg, settable);

        int most = 0;
        for (auto known = settable; known && known->key; known++)
        {
            most++;
        }

        // The values stay on the stack while the parameters point to them
        luaL_checkstack(L, most + LUA_MINSTACK, "too many options");
        auto const params = static_cast<OSSL_PARAM*>(lua_newuserdatauv(L, (most + 1) * sizeof(OSSL_PARAM), 0));
        auto const integers = static_cast<std::int64_t*>(lua_newuserdatauv(L, most * sizeof(std::int64_t), 0));

        auto end = params;
        for (int i = 0; i < most; i++)
        {
            auto const& known = settable[i];
            if (&known != find_settable(settable, known.key))
            {
                continue;
            }
            if (LUA_TNIL == lua_getfield(L, arg, known.key))
            {
                lua_pop(L, 1);
                continue;
            }
            *end++ = option_param(L, arg, known, integers[i]);
        }
        *end = OSSL_PARAM_construct_end();

        auto const pad_mode = OSSL_PARAM_locate_const(params, OSSL_PKEY_PARAM_PAD_MODE);
        if (rsa && nullptr == pad_mode)
        {
            option_error(L, arg, OSSL_PKEY_PARAM_PAD_MODE, "is required for an RSA key");
        }

        if (params == end)
        {
            return;
        }
        if (0 >= EVP_PKEY_CTX_set_params(ctx, params))
        {
            openssl_failure(L, "EVP_PKEY_CTX_set_params");
        }

        if (pad_mode)
        {
            check_taken(L, arg, ctx, *pad_mode);
        }
        if (auto const saltlen = OSSL_PARAM_locate_const(params, OSSL_SIGNATURE_PARAM_PSS_SALTLEN))
        {
            check_taken(L, arg, ctx, *saltlen);
        }
    }

    /// Push a context for an operation on pkey, started by init, with the
    /// options at argument options_arg
    auto push_pkey_ctx(
        lua_State* const L, EVP_PKEY* const pkey, int const options_arg, int (*const init)(EVP_PKEY_CTX*), char const* const init_name
    ) -> EVP_PKEY_CTX*&
    {
        lua_settop(L, options_arg);
        auto& ctx = PkeyCtx::push(L);
        ctx = EVP_PKEY_CTX_new(pkey, nullptr);
        if (nullptr == ctx)
        {
            openssl_failure(L, "EVP_PKEY_CTX_new");
        }
        check_success<PkeyCtx>(L, ctx, init(ctx), init_name);
        set_options(L, pkey, ctx, options_arg);
        return ctx;
    }

    /// Push a context for signing or verifying what md digests with pkey,
    /// started by init: EVP_DigestSignInit or EVP_DigestVerifyInit, with the
    /// options at argument options_arg
    template <typename Init>
    auto push_md_ctx(
        lua_State* const L, EVP_PKEY* const pkey, int const options_arg, EVP_MD const* const md, Init const init, char const* const init_name
    ) -> EVP_MD_CTX*&
    {
        lua_settop(L, options_arg);
        auto& ctx = MdCtx::push(L);
        ctx = EVP_MD_CTX_new();
        if (nullptr == ctx)
        {
            openssl_failure(L, "EVP_MD_CTX_new");
        }
        EVP_PKEY_CTX* pkey_ctx = nullptr; // ctx owns it
        check_success<MdCtx>(L, ctx, init(ctx, &pkey_ctx, md, nullptr, pkey), init_name);
        set_options(L, pkey, pkey_ctx, options_arg);
        return ctx;
    }

    /// Push whether a signature verified, from what the function that
    /// verified it returned. Once a context is set up every failure is the
    /// signature's: some key types report a malformed one as an error, others
    /// as a mismatch.
    auto push_verified(lua_State* const L, int const success) -> void
    {
        // A signature that doesn't verify queues errors too
        ERR_clear_error();
        lua_pushboolean(L, 1 == success);
    }

    /// pkey:encrypt and pkey:decrypt, by OpenSSL's functions for each: the
    /// key, the text and the options are arguments 1 to 3
    auto crypt(
        lua_State* const L,
        int (*const init)(EVP_PKEY_CTX*), char const* const init_name,
        int (*const run)(EVP_PKEY_CTX*, unsigned char*, std::size_t*, unsigned char const*, std::size_t), char const* const run_name
    ) -> int
    {
        auto const pkey = check_pkey(L, 1);
        std::size_t in_len;
        auto const in = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 2, &in_len));

        auto& ctx = push_pkey_ctx(L, pkey, 3, init, init_name);
        push_output<PkeyCtx>(L, ctx, run_name, [&](auto const out, auto const len) {
            return run(ctx, out, len, in, in_len);
        });
        return 1;
    }

    /// Whether type names a key type that has raw keys and needs nothing
    /// more to generate one. OpenSSL would also take other spellings, and
    /// MACs as if they were keys.
    auto is_raw_type(char const* const type) -> bool
    {
        for (auto const name : {
                 "X25519", "X448", "ED25519", "ED448",
                 "ML-DSA-44", "ML-DSA-65", "ML-DSA-87", // from OpenSSL 3.5; an older one fails to make them
             })
        {
            if (0 == strcmp(name, type))
            {
                return true;
            }
        }
        return false;
    }

    /// Pkey metamethods, registered without the dispatch boundary
    luaL_Reg const PkeyMT[]{
        {"__gc", l_gc},
        {"__close", l_gc},
        {}
    };

    /***
    Signing, verifying, encrypting, decrypting and deriving take a table of
    options, by OpenSSL's names for its parameters. Which there are depends on
    the operation, the key's type and the version of OpenSSL; one that
    doesn't apply raises. OpenSSL's manual lists them, in provider-signature(7),
    provider-asym_cipher(7), provider-keyexch(7) and each algorithm's page,
    such as EVP_SIGNATURE-RSA(7).

    An option for text takes a string or an integer, or a digest object for
    its name; one for bytes takes a string, and one for a number an integer.

    An RSA key must be given `pad-mode`. For encryption it is "oaep",
    "pkcs1" (v1.5) or "none", and OAEP takes `digest` (SHA-1 by default),
    `mgf1-digest` (the same as `digest`) and `oaep-label`. For signatures
    it is "pss", "pkcs1", "x931" or "none", and PSS takes `mgf1-digest` and
    `saltlen`: a length, "digest", "max" or "auto".

    Among other keys' options are `nonce-type` = 1 for deterministic ECDSA
    (OpenSSL 3.2), `instance` and `context-string` for EdDSA's variants (3.2),
    and `context-string` and `deterministic` for ML-DSA (3.5).

    @usage
    local sig = key:digest_sign(sha256, msg, {['pad-mode'] = 'pss', saltlen = 'digest'})
    local secret = key:decrypt(data, {['pad-mode'] = 'oaep', digest = sha256})

    @type pkey
    */

    /// Pkey methods, the metatable's __index
    luaL_Reg const PkeyMethods[]{
        /***
        Sign data with a private key directly (no digest: data is
        typically already a digest). An RSA key signs data as it is unless
        the `digest` option says which digest it is.
        @function pkey:sign
        @tparam string data to sign
        @tparam[opt] table options
        @treturn string signature bytes
        @raise openssl error on failure
        */
        {"sign", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             std::size_t data_len;
             auto const data = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 2, &data_len));

             auto& ctx = push_pkey_ctx(L, pkey, 3, EVP_PKEY_sign_init, "EVP_PKEY_sign_init");
             push_output<PkeyCtx>(L, ctx, "EVP_PKEY_sign", [&](auto const out, auto const len) {
                 return EVP_PKEY_sign(ctx, out, len, data, data_len);
             });
             return 1;
         }},

        /***
        Sign a message using a private key, digesting it first
        @function pkey:digest_sign
        @tparam[opt] digest digest to use; nil for the key type's default,
        and required to be nil for ED25519 and ED448
        @tparam string data to sign
        @tparam[opt] table options
        @treturn string signature bytes
        @raise openssl error on failure
        */
        {"digest_sign", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             auto const md = luaL_opt(L, check_digest, 2, nullptr);
             std::size_t data_len;
             auto const data = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 3, &data_len));

             auto& ctx = push_sign_ctx(L, pkey, 4, md);
             push_output<MdCtx>(L, ctx, "EVP_DigestSign", [&](auto const out, auto const len) {
                 return EVP_DigestSign(ctx, out, len, data, data_len);
             });
             return 1;
         }},

        /***
        Verify a message signature using a public key
        @function pkey:digest_verify
        @tparam[opt] digest digest to use; nil as for digest_sign
        @tparam string signature
        @tparam string signed data
        @tparam[opt] table options as given to digest_sign
        @treturn boolean whether the signature verifies: false for a
        mismatch and for a malformed signature alike
        @raise on a bad option, or openssl error when the key or digest can't
        verify at all
        */
        {"digest_verify", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             auto const md = luaL_opt(L, check_digest, 2, nullptr);
             std::size_t sig_len;
             auto const sig = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 3, &sig_len));
             std::size_t data_len;
             auto const data = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 4, &data_len));

             auto& ctx = push_md_ctx(L, pkey, 5, md, EVP_DigestVerifyInit, "EVP_DigestVerifyInit");
             auto const success = EVP_DigestVerify(ctx, sig, sig_len, data, data_len);
             MdCtx::reset(ctx);
             push_verified(L, success);
             return 1;
         }},

        /***
        Verify a signature made by pkey:sign, using a public key
        @function pkey:verify
        @tparam string signature
        @tparam string signed data
        @tparam[opt] table options as given to sign
        @treturn boolean whether the signature verifies: false for a
        mismatch and for a malformed signature alike
        @raise on a bad option, or openssl error when the key can't verify at
        all
        */
        {"verify", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             std::size_t sig_len;
             auto const sig = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 2, &sig_len));
             std::size_t data_len;
             auto const data = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 3, &data_len));

             auto& ctx = push_pkey_ctx(L, pkey, 4, EVP_PKEY_verify_init, "EVP_PKEY_verify_init");
             auto const success = EVP_PKEY_verify(ctx, sig, sig_len, data, data_len);
             PkeyCtx::reset(ctx);
             push_verified(L, success);
             return 1;
         }},

        /***
        Recover the data an RSA signature signs, using a public key
        @function pkey:verify_recover
        @tparam string signature
        @tparam[opt] table options as given to sign
        @treturn ?string the data, or nil when the signature doesn't verify
        @raise on a bad option, or openssl error when the key can't recover
        at all
        */
        {"verify_recover", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             std::size_t sig_len;
             auto const sig = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 2, &sig_len));

             auto& ctx = push_pkey_ctx(L, pkey, 3, EVP_PKEY_verify_recover_init, "EVP_PKEY_verify_recover_init");
             std::size_t len;
             check_success<PkeyCtx>(L, ctx, EVP_PKEY_verify_recover(ctx, nullptr, &len, sig, sig_len), "EVP_PKEY_verify_recover");

             luaL_Buffer B;
             auto const out = reinterpret_cast<unsigned char*>(luaL_buffinitsize(L, &B, len));
             auto const success = EVP_PKEY_verify_recover(ctx, out, &len, sig, sig_len);
             PkeyCtx::reset(ctx);
             if (0 >= success)
             {
                 // as in push_verified, the failure is the signature's
                 ERR_clear_error();
                 lua_pushnil(L);
                 return 1;
             }
             luaL_pushresultsize(&B, len);
             return 1;
         }},

        /***
        Decrypt a message using a private key
        @function pkey:decrypt
        @tparam string ciphertext
        @tparam[opt] table options
        @treturn string plaintext
        @raise on a bad option, or openssl error on failure
        */
        {"decrypt", [](auto const L) {
             return crypt(L, EVP_PKEY_decrypt_init, "EVP_PKEY_decrypt_init", EVP_PKEY_decrypt, "EVP_PKEY_decrypt");
         }},

        /***
        Encrypt a message using a public key
        @function pkey:encrypt
        @tparam string plaintext
        @tparam[opt] table options
        @treturn string ciphertext
        @raise on a bad option, or openssl error on failure
        */
        {"encrypt", [](auto const L) {
             return crypt(L, EVP_PKEY_encrypt_init, "EVP_PKEY_encrypt_init", EVP_PKEY_encrypt, "EVP_PKEY_encrypt");
         }},

        /***
        Derive a shared secret given our private key and a given public key
        @function pkey:derive
        @tparam pkey public key
        @tparam[opt] table options
        @treturn string secret bytes
        @raise openssl error on failure
        */
        {"derive", [](auto const L) {
             auto const priv = check_pkey(L, 1);
             auto const pub = check_pkey(L, 2);

             auto& ctx = push_pkey_ctx(L, priv, 3, EVP_PKEY_derive_init, "EVP_PKEY_derive_init");
             check_success<PkeyCtx>(L, ctx, EVP_PKEY_derive_set_peer(ctx, pub), "EVP_PKEY_derive_set_peer");
             push_output<PkeyCtx>(L, ctx, "EVP_PKEY_derive", [&](auto const out, auto const len) {
                 return EVP_PKEY_derive(ctx, out, len);
             });
             return 1;
         }},

        /***
        Encode the private key in PEM format, encrypted when a cipher and
        password are given
        @function pkey:to_private_pem
        @tparam[opt] string cipher OpenSSL cipher name, such as "aes256"
        @tparam[opt] string password required exactly when cipher is given,
        at most 1024 bytes
        @treturn string PEM text
        @raise when only one of cipher and password is given, on a longer
        password, or openssl error on failure, including an unknown cipher
        */
        {"to_private_pem", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             auto const cipher_name = lua_isnoneornil(L, 2) ? nullptr : check_c_string(L, 2).data();
             std::size_t pass_len;
             auto const pass = reinterpret_cast<unsigned char const*>(luaL_optlstring(L, 3, nullptr, &pass_len));

             // the longest that OpenSSL asks for when reading a PEM
             luaL_argcheck(L, pass_len <= PEM_BUFSIZE, 3, "too long");

             if (nullptr == cipher_name && nullptr != pass)
             {
                 return luaL_argerror(L, 2, "missing cipher");
             }

             if (nullptr != cipher_name && nullptr == pass)
             {
                 return luaL_argerror(L, 3, "missing password");
             }

             auto& cipher = Cipher::push(L);
             if (nullptr != cipher_name)
             {
                 cipher = EVP_CIPHER_fetch(nullptr, cipher_name, nullptr);
                 if (nullptr == cipher)
                 {
                     openssl_failure(L, "EVP_CIPHER_fetch");
                 }
             }

             push_written(L, "PEM_write_bio_PrivateKey", [&](auto const bio) {
                 return PEM_write_bio_PrivateKey(bio, pkey, cipher, pass, static_cast<int>(pass_len), nullptr, nullptr);
             });
             Cipher::reset(cipher);
             return 1;
         }},

        /***
        Encode the public key in PEM format
        @function pkey:to_public_pem
        @treturn string PEM text
        @raise openssl error on failure
        */
        {"to_public_pem", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             push_written(L, "PEM_write_bio_PUBKEY", [&](auto const bio) { return PEM_write_bio_PUBKEY(bio, pkey); });
             return 1;
         }},

        /***
        The key's type, as OpenSSL names it: "RSA", "EC", "X25519",
        "ED25519" and so on
        @function pkey:type_name
        @treturn string
        @raise when OpenSSL has no name for it
        */
        {"type_name", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             auto const name = EVP_PKEY_get0_type_name(pkey);
             if (nullptr == name)
             {
                 return luaL_error(L, "key type has no name");
             }
             lua_pushstring(L, name);
             return 1;
         }},

        /***
        Encode the public key in DER format, as a SubjectPublicKeyInfo
        @function pkey:to_public_der
        @treturn string DER bytes
        @raise openssl error on failure
        */
        {"to_public_der", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             auto const len = i2d_PUBKEY(pkey, nullptr);
             if (len <= 0)
             {
                 openssl_failure(L, "i2d_PUBKEY");
             }
             luaL_Buffer B;
             auto out = reinterpret_cast<unsigned char*>(luaL_buffinitsize(L, &B, len));
             if (len != i2d_PUBKEY(pkey, &out))
             {
                 openssl_failure(L, "i2d_PUBKEY");
             }
             luaL_pushresultsize(&B, len);
             return 1;
         }},

        /***
        Export the key's parameters, such as `pub` and `priv`
        @function pkey:export
        @treturn table parameter name to value: integers as bignums,
        everything else as raw bytes in a string
        @raise openssl error on failure
        */
        {"export", [](auto const L) {
             auto const pkey = check_pkey(L, 1);

             auto& params = Params::push(L);
             if (0 == EVP_PKEY_todata(pkey, EVP_PKEY_KEYPAIR, &params))
             {
                 openssl_failure(L, "EVP_PKEY_todata");
             }

             lua_newtable(L);
             for (auto cursor = params; cursor->key; cursor++)
             {
                 switch (cursor->data_type)
                 {
                 case OSSL_PARAM_UNSIGNED_INTEGER: {
                     auto& r = push_bignum(L);
                     if (0 == OSSL_PARAM_get_BN(cursor, &r))
                     {
                         openssl_failure(L, "OSSL_PARAM_get_BN");
                     }
                     break;
                 }
                 case OSSL_PARAM_INTEGER: {
                     // OSSL_PARAM_get_BN takes signed integers only from
                     // OpenSSL 3.2, and EC keys have int parameters
                     std::int64_t value;
                     if (0 != OSSL_PARAM_get_int64(cursor, &value))
                     {
                         push_int64(L, value);
                     }
                     else
                     {
                         auto& r = push_bignum(L);
                         if (0 == OSSL_PARAM_get_BN(cursor, &r))
                         {
                             openssl_failure(L, "OSSL_PARAM_get_BN");
                         }
                     }
                     break;
                 }
                 default:
                     lua_pushlstring(L, static_cast<char const*>(cursor->data), cursor->data_size);
                     break;
                 }
                 lua_setfield(L, -2, cursor->key);
             }
             Params::reset(params);
             return 1;
         }},

        /***
        Set one of the key's settable parameters, such as "point-format"
        @function pkey:set_param
        @tparam string name parameter name
        @tparam string|integer value a string for string parameters, an
        integer in C int range for integer ones
        @raise on an unknown parameter or unsupported parameter type, or
        openssl error on failure
        */
        {"set_param", [](auto const L) {
             auto const pkey = check_pkey(L, 1);
             auto const name = check_c_string(L, 2).data();

             auto const settable = EVP_PKEY_settable_params(pkey);
             if (nullptr == settable)
             {
                 openssl_failure(L, "EVP_PKEY_settable_params");
             }

             auto const param = OSSL_PARAM_locate_const(settable, name);
             if (nullptr == param)
             {
                 return luaL_error(L, "unknown parameter %s", name);
             }

             switch (param->data_type)
             {
             default:
                 return luaL_error(L, "type not supported %d", param->data_type);
             case OSSL_PARAM_UTF8_STRING: {
                 auto const str = check_c_string(L, 3).data();
                 auto const success = EVP_PKEY_set_utf8_string_param(pkey, name, str);
                 if (not success)
                 {
                     openssl_failure(L, "EVP_PKEY_set_utf8_string_param");
                 }
                 return 0;
             }
             case OSSL_PARAM_OCTET_STRING: {
                 std::size_t len;
                 auto const str = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 3, &len));
                 auto const success = EVP_PKEY_set_octet_string_param(pkey, name, str, len);
                 if (not success)
                 {
                     openssl_failure(L, "EVP_PKEY_set_octet_string_param");
                 }
                 return 0;
             }
             case OSSL_PARAM_UNSIGNED_INTEGER:
             case OSSL_PARAM_INTEGER: {
                 auto const n = luaL_checkinteger(L, 3);
                 luaL_argcheck(L, INT_MIN <= n && n <= INT_MAX, 3, "out of range");
                 auto const success = EVP_PKEY_set_int_param(pkey, name, static_cast<int>(n));
                 if (not success)
                 {
                     openssl_failure(L, "EVP_PKEY_set_int_param");
                 }
                 return 0;
             }
             }
         }},

        {}
    };

} // namespace

auto push_sign_ctx(lua_State* const L, EVP_PKEY* const pkey, int const options_arg, EVP_MD const* const md) -> EVP_MD_CTX*&
{
    return push_md_ctx(L, pkey, options_arg, md, EVP_DigestSignInit, "EVP_DigestSignInit");
}

auto push_evp_pkey(lua_State* const L) -> EVP_PKEY*&
{
    auto& pkey = *static_cast<EVP_PKEY**>(lua_newuserdatauv(L, sizeof(EVP_PKEY*), 0));
    pkey = nullptr;
    if (luaL_newmetatable(L, pkey_name))
    {
        setfuncs(L, PkeyMT);

        luaL_newlibtable(L, PkeyMethods);
        setfuncs(L, PkeyMethods);
        lua_setfield(L, -2, "__index");
    }
    lua_setmetatable(L, -2);
    return pkey;
}

auto l_read_raw(lua_State* const L) -> int
{
    auto const type = check_c_string(L, 1).data();
    auto const priv = lua_toboolean(L, 2);
    std::size_t raw_len;
    auto const raw = reinterpret_cast<unsigned char const*>(luaL_checklstring(L, 3, &raw_len));
    if (not is_raw_type(type))
    {
        return luaL_error(L, "unknown key type '%s'", type);
    }

    auto& pkey = push_evp_pkey(L);
    pkey = (priv ? EVP_PKEY_new_raw_private_key_ex : EVP_PKEY_new_raw_public_key_ex)(nullptr, type, nullptr, raw, raw_len);
    if (nullptr == pkey)
    {
        openssl_failure(L, priv ? "EVP_PKEY_new_raw_private_key_ex" : "EVP_PKEY_new_raw_public_key_ex");
    }
    return 1;
}

auto l_read_pem(lua_State* const L) -> int
{
    if (lua_toboolean(L, 2))
    {
        push_pem(L, 3, push_evp_pkey, PEM_read_bio_PrivateKey, "PEM_read_bio_PrivateKey");
    }
    else
    {
        push_pem(L, 3, push_evp_pkey, PEM_read_bio_PUBKEY, "PEM_read_bio_PUBKEY");
    }
    return 1;
}

auto l_gen_pkey(lua_State* const L) -> int
{
    auto const type = check_c_string(L, 1).data();

    if (0 == strcmp("RSA", type))
    {
        auto const bits = luaL_checkinteger(L, 2);
        luaL_argcheck(L, 0 < bits && bits <= INT_MAX, 2, "out of range");
        auto& pkey = push_evp_pkey(L);
        pkey = EVP_PKEY_Q_keygen(nullptr, nullptr, type, static_cast<std::size_t>(bits));
    }
    else if (0 == strcmp("EC", type))
    {
        auto const curve = check_c_string(L, 2).data();
        auto& pkey = push_evp_pkey(L);
        pkey = EVP_PKEY_Q_keygen(nullptr, nullptr, type, curve);
    }
    else if (is_raw_type(type) || 0 == strcmp("SM2", type))
    {
        auto& pkey = push_evp_pkey(L);
        pkey = EVP_PKEY_Q_keygen(nullptr, nullptr, type);
    }
    else
    {
        return luaL_error(L, "unknown key type '%s'", type);
    }

    if (nullptr == test_pkey(L, -1))
    {
        openssl_failure(L, "EVP_PKEY_Q_keygen");
    }
    return 1;
}

auto l_pkey_from_store(lua_State* const L) -> int
{
    auto const key_name = check_c_string(L, 1).data();
    auto const priv = lua_toboolean(L, 2);
    std::size_t pass_len;
    auto const pass = luaL_optlstring(L, 3, "", &pass_len);

    auto const cb = [pass, pass_len](char* const buf, int const size, int) -> int {
        if (size < 0 || size_t(size) < pass_len)
        {
            return -1; // -1:error due to password not fitting
        }
        memcpy(buf, pass, pass_len);
        return pass_len;
    };
    auto& pkey = push_evp_pkey(L);

    using Invoker = Invoke<decltype(cb)>;
    auto const ui_method = UI_UTIL_wrap_read_pem_callback(Invoker::invoke, 0);
    if (nullptr == ui_method)
    {
        openssl_failure(L, "UI_UTIL_wrap_read_pem_callback");
    }
    auto const store = OSSL_STORE_open(key_name, ui_method, Invoker::prep(cb), nullptr, nullptr);
    if (nullptr == store)
    {
        UI_destroy_method(ui_method);
        openssl_failure(L, "OSSL_STORE_open");
    }

    // A null from OSSL_STORE_load can be an item that didn't decode, with
    // more to follow, so the loop runs until end of file
    while (nullptr == pkey && not OSSL_STORE_eof(store))
    {
        auto const info = OSSL_STORE_load(store);
        if (nullptr == info)
        {
            continue;
        }
        auto const ty = OSSL_STORE_INFO_get_type(info);
        if (priv && OSSL_STORE_INFO_PKEY == ty)
        {
            pkey = OSSL_STORE_INFO_get1_PKEY(info);
        }
        else if (not priv && OSSL_STORE_INFO_PUBKEY == ty)
        {
            pkey = OSSL_STORE_INFO_get1_PUBKEY(info);
        }
        OSSL_STORE_INFO_free(info);
    }

    OSSL_STORE_close(store);
    UI_destroy_method(ui_method);

    if (nullptr == pkey)
    {
        // A wrong password or an undecodable file leaves its reason queued
        lua_pushfstring(L, "no %s key found in '%s'", priv ? "private" : "public", key_name);
        openssl_failure_message(L, lua_tostring(L, -1));
    }

    // Items skipped on the way to the key leave their errors queued
    ERR_clear_error();
    return 1;
}

} // namespace myopenssl
