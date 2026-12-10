-- The ECDSA-NIST256P-CHALLENGE SASL mechanism (Atheme): the response is
-- the challenge signed with the account's NIST P-256 key.

local check <const> = require 'hub.lib.check'

return function(authzid, authcid, key)
    -- NUL separates authcid from authzid in the initial response.
    -- Check before SASLprep, which takes C strings and would truncate at NUL.
    check(not authcid:find('\0', 1, true), 'authcid must not contain NUL')
    check(not (authzid and authzid:find('\0', 1, true)), 'authzid must not contain NUL')

    if mystringprep then
        authcid = mystringprep.stringprep(authcid, 'SASLprep')
        authzid = authzid and mystringprep.stringprep(authzid, 'SASLprep')
    end

    return coroutine.create(function()
        local first = authcid
        if authzid then
            first = first .. '\0' .. authzid
        end
        -- Atheme's challenge is 32 random bytes, signed as they are
        local challenge = coroutine.yield(first)
        check(#challenge == 32, 'bad challenge length')
        return key:sign(challenge)
    end)
end
