-- A stand-in for snowcone.connect.
--
--   local fake = FakeTransport.new()
--   T.boot {transport = fake, config = ...}
--   local c = fake.last()
--   c:con()                          -- connection established
--   c:con {{type = 'tls', server_cert = der}}  -- after these layers, from 1
--   c:recv ':srv 001 me :Welcome'    -- a line from the server
--   c:take()                         -- lines sent since the last take
--   c:finish('reset')                -- connection ended

local M = {}

--- A new self-signed certificate, DER encoded, and the pin of its key:
--- the digest's name and the digest of its SubjectPublicKeyInfo, in
--- lowercase hex.
---@param cn string|nil subject common name
---@param digest string|nil digest name; sha256 when not given
---@param bytes integer|nil output length, for an XOF
---@return string der
---@return string pin
function M.cert(cn, digest, bytes)
    local key <close> = myopenssl.gen_pkey 'ED25519'
    local x509 <close> = myopenssl.new_x509()
    local name = {{'CN', cn or 'irc.example'}}
    x509:set_version(myopenssl.X509_VERSION_3)
    x509:set_serialNumber(1)
    x509:set_subjectName(name)
    x509:set_issuerName(name)
    x509:set_notBefore '20000101000000Z'
    x509:set_notAfter '20700101000000Z'
    x509:set_pubkey(key)
    x509:sign(key)
    digest = digest or 'sha256'
    local value = myopenssl.get_digest(digest):digest(key:to_public_der(), bytes)
    return x509:to_der(), digest .. ':' .. value:gsub('.', function(c) return string.format('%02x', c:byte()) end)
end

function M.new()
    local fake = {conns = {}}

    function fake.connect(host, port, layers, cb)
        local c = {host = host, port = port, layers = layers, cb = cb, sent = {}, closed = false}
        local handle = {}
        function handle:send(raw)
            assert(raw:sub(-2) == '\r\n', 'line without CRLF')
            table.insert(c.sent, raw:sub(1, -3))
        end
        function handle:close()
            c.closed = true
        end

        function c:progress(step, text, info)
            self.cb('PROGRESS', step, text, info)
        end
        ---@diagnostic disable-next-line: redefined-local
        function c:con(layers) -- luacheck: ignore 432
            for i, info in ipairs(layers or {}) do
                info.layer = i
                self:progress('done', info.type, info)
            end
            self.cb('CON')
        end
        --- Deliver one line; flush is false for all but the last of a read.
        --- A line that doesn't parse ends the session, as it does in C++.
        function c:recv(line, flush)
            local msg, err = snowcone.parse_irc(line)
            if msg then
                self.cb('MSG', msg, flush ~= false)
            else
                self.cb('END', err)
            end
        end
        function c:finish(err)
            self.cb('END', err)
        end
        function c:take()
            local sent = self.sent
            self.sent = {}
            return sent
        end

        table.insert(fake.conns, c)
        return handle
    end

    function fake.last()
        return fake.conns[#fake.conns]
    end

    return fake
end

return M
