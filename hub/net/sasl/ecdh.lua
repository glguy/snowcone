-- The ECDH-X25519-CHALLENGE SASL mechanism (Atheme): the server sends its
-- X25519 public key, a salt and a challenge masked with a key derived
-- from the shared secret; the unmasked challenge is the response.
-- https://github.com/atheme/atheme/blob/master/doc/SASL-ECDH-X25519-CHALLENGE

local check   = require 'hub.lib.check'
local prepare = require 'hub.net.sasl.prepare'
local sha256  = myopenssl.get_digest 'sha256'
local xor = myopenssl.xor

return function(authzid, authcid, client_seckey)
    authzid = prepare('authzid', authzid)
    authcid = prepare('authcid', authcid)

    return coroutine.create(function()
        local first = authcid
        if authzid then
            first = first ..'\0' .. authzid
        end
        local server_response = coroutine.yield(first)

        check(#server_response == 96, 'bad server response length')

        local server_pubkey_raw, session_salt, masked_challenge =
            string.sub(server_response, 1, 32),
            string.sub(server_response, 33, 64),
            string.sub(server_response, 65, 96)

        local server_pubkey = myopenssl.read_raw(myopenssl.types.EVP_PKEY_X25519, false, server_pubkey_raw)
        local client_pubkey_raw = client_seckey:export().pub
        local shared_secret = client_seckey:derive(server_pubkey)

        -- ECDH_X25519_KDF()
        local ikm = sha256:digest(shared_secret .. client_pubkey_raw .. server_pubkey_raw)
        local prk = sha256:hmac(ikm, session_salt)
        local better_secret = sha256:hmac("ECDH-X25519-CHALLENGE\1", prk)

        return xor(masked_challenge, better_secret)
    end)
end
