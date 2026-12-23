-- The PLAIN Simple Authentication and Security Layer (SASL) Mechanism
-- https://datatracker.ietf.org/doc/html/rfc4616

local prepare <const> = require 'hub.net.sasl.prepare'

return function(authzid, authcid, password)
    authzid = prepare('authzid', authzid)
    authcid = prepare('authcid', authcid)
    password = prepare('password', password)

    return coroutine.create(function()
        return (authzid or '') .. '\0' .. authcid .. '\0' .. password, true -- true for secret
    end)
end
