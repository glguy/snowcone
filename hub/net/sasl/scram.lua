-- Salted Challenge Response Authentication Mechanism (SCRAM) SASL and GSS-API Mechanisms
-- https://datatracker.ietf.org/doc/html/rfc5802

-- A server-reported failure (`e=`) is raised as {server_error = text}. The
-- server follows it with its own failure numeric, so the driver records the
-- failure without sending an abort of its own.

-- minimum length nonce we should accept from the server
local MIN_NONCE_LEN = 8

-- https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html#pbkdf2
-- Derived from twice the recommendation as of February 2024
local PBKDF2_ITERATION_MAX = {
    sha1   = 2 * 1300000,
    sha256 = 2 *  600000,
    sha512 = 2 *  210000,
}

local PBKDF2_ITERATION_MIN = {
    sha1   = 4096, -- Minimum specified in RFC7677
    sha256 = 4096, -- Minimum specified in RFC7677
    sha512 = 10000, -- draft-melnikov-scram-sha-512-05
}

local check = require 'hub.lib.check'

local xor = myopenssl.xor
local to_base64 = mybase64.to_base64
local from_base64 = mybase64.from_base64

local function scram_encode_username(name)
    local table = {
        [','] = '=2C',
        ['='] = '=3D',
    }
    return (string.gsub(name, '[,=]', table))
end

local function startswith(s, prefix)
    return string.sub(s, 1, #prefix) == prefix
end

-- luacheck: ignore 631
return function(digest_name, authzid, authcid, password, nonce)
    local digest = myopenssl.get_digest(digest_name)
    local iteration_min = assert(PBKDF2_ITERATION_MIN[digest_name], 'no iteration limit defined')
    local iteration_max = assert(PBKDF2_ITERATION_MAX[digest_name], 'no iteration limit defined')

    if mystringprep then
        authcid = mystringprep.stringprep(authcid, 'SASLprep')
        authzid = authzid and mystringprep.stringprep(authzid, 'SASLprep')
        password = mystringprep.stringprep(password, 'SASLprep')
    end

    return coroutine.create(function()
        local gs2_header
        if authzid then
            gs2_header = 'n,a=' .. scram_encode_username(authzid) .. ','
        else
            gs2_header = 'n,,'
        end
        local cbind_input = to_base64(gs2_header)
        local client_nonce = nonce or to_base64(myopenssl.rand(32))
        local client_first_bare = 'n=' .. scram_encode_username(authcid) .. ',r=' .. client_nonce
        local client_first = gs2_header .. client_first_bare

        --------------------------------------------------
        local server_first = coroutine.yield(client_first)
        if startswith(server_first, 'e=') then
            error({server_error = server_first:sub(3)}, 0)
        end

        local server_nonce, salt, iterations = string.match(server_first, '^r=([!-+--~]*),s=([%w+/]*=?=?),i=(%d+)$')
        check(server_nonce, 'bad server initial')
        salt = check(from_base64(salt), 'bad salt encoding')
        check(startswith(server_nonce, client_nonce), 'server nonce does not match client nonce')
        check(#server_nonce - #client_nonce >= MIN_NONCE_LEN, 'server nonce too short')
        iterations = check(math.tointeger(tonumber(iterations)), 'server pbkdf2 iteration count invalid')
        check(iterations >= iteration_min, 'server pbkdf2 iteration count too low')
        check(iterations <= iteration_max, 'server pbkdf2 iteration count too high')

        local salted_password = digest:pbkdf2(password, salt, iterations, digest:size())
        local client_key = digest:hmac('Client Key', salted_password)
        local server_key = digest:hmac('Server Key', salted_password)
        local stored_key = digest:digest(client_key)

        local client_final_without_proof = 'c=' .. cbind_input .. ',r=' .. server_nonce
        local auth_message = client_first_bare .. ',' .. server_first .. ',' .. client_final_without_proof
        local client_signature = digest:hmac(auth_message, stored_key)
        local server_signature = digest:hmac(auth_message, server_key)

        local client_proof = xor(client_key, client_signature)
        local proof = 'p=' .. to_base64(client_proof)
        local client_final = client_final_without_proof .. ',' .. proof

        --------------------------------------------------
        local server_final = coroutine.yield(client_final, true)
        if startswith(server_final, 'e=') then
            error({server_error = server_final:sub(3)}, 0)
        end

        local sig64 = check(string.match(server_final, '^v=([%w+/]*=?=?)$'), 'bad server final')
        local sig = check(from_base64(sig64), 'bad server final signature base64')
        check(server_signature == sig, 'bad server final signature')
        return ''
    end)
end
