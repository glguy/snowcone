-- TLS key pins: a digest of the public key in a server's certificate,
-- its DER SubjectPublicKeyInfo, written as the digest's name, a colon
-- and the digest in hex (sha256:9f86...). Any digest OpenSSL knows will
-- do; the name says which. An extendable-output function (SHAKE) has
-- no one length, so its pin's hex says how long it is.

local M = {}

local function hex(bytes)
    return (bytes:gsub('.', function(c) return string.format('%02x', c:byte()) end))
end

--- A pin's digest and value, each in lower case. Raises, at level 0, for
--- a digest OpenSSL doesn't know or a value not the digest's length (an
--- XOF's: any whole number of bytes).
---@param pin string
---@return string name
---@return string hex
function M.parse(pin)
    local name, value = pin:match '^([^:]+):(%x+)$'
    if not name then error('expected NAME:HEX, as sha256:HEX', 0) end
    name, value = name:lower(), value:lower()
    local ok, digest = pcall(myopenssl.get_digest, name)
    if not ok then error('unknown digest ' .. name, 0) end
    if digest:xof() then
        if #value % 2 ~= 0 then
            error(string.format('a %s is whole bytes, not %d hex digits', name, #value), 0)
        end
    else
        local want = 2 * digest:size()
        if #value ~= want then
            error(string.format('a %s is %d hex digits, not %d', name, want, #value), 0)
        end
    end
    return name, value
end

--- The DER SubjectPublicKeyInfo of a certificate's key, which pins digest.
---@param der string DER certificate
---@return string
function M.spki(der)
    local x509 <close> = myopenssl.read_x509_der(der)
    local pkey <close> = x509:get_pubkey()
    return pkey:to_public_der()
end

--- The pin of a key with the named digest, in lower case.
---@param spki string DER SubjectPublicKeyInfo (M.spki)
---@param name string digest name, as OpenSSL knows it
---@param bytes integer|nil the output length of an XOF, which needs one
---@return string pin NAME:HEX
function M.of(spki, name, bytes)
    name = name:lower()
    return name .. ':' .. hex(myopenssl.get_digest(name):digest(spki, bytes))
end

--- The pin of a key in another pin's digest and length, to compare with it.
---@param spki string DER SubjectPublicKeyInfo (M.spki)
---@param pin string a pin that M.parse accepts
---@return string pin NAME:HEX
function M.like(spki, pin)
    local name, value = M.parse(pin)
    local xof = myopenssl.get_digest(name):xof()
    return M.of(spki, name, xof and #value // 2 or nil)
end

return M
