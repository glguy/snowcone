-- The EXTERNAL SASL mechanism: authentication by what the connection
-- already proves, a TLS client certificate.
-- https://datatracker.ietf.org/doc/html/rfc4422#appendix-A

local prepare <const> = require 'hub.net.sasl.prepare'

return function(authzid)
    authzid = prepare('authzid', authzid)

    return coroutine.create(function()
        return authzid or ''
    end)
end
