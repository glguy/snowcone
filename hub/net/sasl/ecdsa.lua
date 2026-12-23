-- The ECDSA-NIST256P-CHALLENGE SASL mechanism (Atheme): the response is
-- the challenge signed with the account's NIST P-256 key.

local check <const> = require 'hub.lib.check'
local prepare <const> = require 'hub.net.sasl.prepare'

return function(authzid, authcid, key)
    authzid = prepare('authzid', authzid)
    authcid = prepare('authcid', authcid)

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
