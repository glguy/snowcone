-- Keys and certificates for services and the ircd: /key_new makes a key,
-- /cert_new a self-signed certificate for one, and /key_show what is
-- registered for either. key_show's result is a log line that opens it
-- in the detail pane (ui/details/keys.lua); no command shows a private
-- key.

local file     <const> = require 'pl.file'
local bus      <const> = require 'hub.runtime.bus'
local config   <const> = require 'hub.runtime.config'
local fail     <const> = require 'hub.lib.fail'
local files    <const> = require 'hub.runtime.files'
local log      <const> = require 'hub.runtime.log'
local task     <const> = require 'hub.runtime.task'

local M = {}

-- A value, or the error that came with nil, raised for the user
local function check_ok(value, err)
    if value == nil then fail.raise(tostring(err)) end
    return value
end

local function hex(bytes)
    return (bytes:gsub('.', function(c) return string.format('%02x', c:byte()) end))
end

--- What /key_show found in a file.
---@class hub.Keys
---@field file string as typed
---@field type string the key's type, as OpenSSL names it: RSA, EC, X25519, ED25519...
---@field group string|nil an EC key's curve, as OpenSSL names it
---@field certificate boolean the file holds a certificate, which the key is from
---@field public_pem string
---@field public public string|nil base64, for a key services take as itself
---@field method string|nil the fingerprint method asked for
---@field fingerprint string|nil
---@field commands string[] to send to services

--- The key types /key_new makes, each a word, or a word and its size or
--- curve after a colon: a function of that which checks it and returns
--- what makes the key
---@type table<string, fun(arg: string|nil): fun(): myopenssl.Pkey>
local key_types <const> = {
    rsa = function(bits)
        local n = math.tointeger(tonumber(bits))
        if not n then fail.raise('rsa needs its size in bits, as rsa:4096') end
        return function() return myopenssl.gen_pkey('RSA', n) end
    end,
    ec = function(curve)
        if not curve then fail.raise('ec needs its curve, as ec:P-256') end
        return function() return myopenssl.gen_pkey('EC', curve) end
    end,
    -- ML-DSA (FIPS 204) by its parameter set; OpenSSL has it from 3.5
    ['ml-dsa'] = function(set)
        if set ~= '44' and set ~= '65' and set ~= '87' then
            fail.raise('ml-dsa needs its parameter set, as ml-dsa:65: 44, 65 or 87')
        end
        return function() return myopenssl.gen_pkey('ML-DSA-' .. set) end
    end,
}
for _, name in ipairs {'ed25519', 'ed448', 'x25519', 'x448'} do
    key_types[name] = function(arg)
        if arg then fail.raise(name .. ' takes no size') end
        return function() return myopenssl.gen_pkey(name:upper()) end
    end
end

-- Tab's candidates for the type, those with a size or curve as far as
-- the colon
-- The key types, for an error
local type_list <const> = 'rsa:BITS, ec:CURVE, ed25519, ed448, ml-dsa:SET, x25519, x448'
local type_words <const> = {'ec:', 'ec:P-256', 'ec:P-384', 'ec:P-521', 'ed25519', 'ed448',
    'ml-dsa:44', 'ml-dsa:65', 'ml-dsa:87', 'rsa:', 'x25519', 'x448'}

-- The fingerprint methods, as solanum's certfp_method names them. A
-- certificate's is in upper case, as hybrid writes it and compares it
-- in its configuration; an SPKI one is as solanum writes it, prefixed as
-- RFC 7218 names its digest. Solanum and atheme ignore the case.
local methods <const> = {
    sha1 = {digest = 'sha1'},
    sha256 = {digest = 'sha256'},
    sha512 = {digest = 'sha512'},
    spki_sha256 = {digest = 'sha256', prefix = 'SPKI:SHA2-256:'},
    spki_sha512 = {digest = 'sha512', prefix = 'SPKI:SHA2-512:'},
}
local method_words <const> = {'sha1', 'sha256', 'sha512', 'spki_sha256', 'spki_sha512'}

--- Tab's candidates: the words that start with seed
local function starting(words, seed)
    local t = {}
    for _, w in ipairs(words) do
        if w:sub(1, #seed) == seed then table.insert(t, w) end
    end
    return t
end

-- Ask for a PEM password; an empty one leaves the key unencrypted. Both
-- cipher and password are nil then: to_private_pem rejects a password
-- without a cipher, so '' would make every unencrypted key fail.
local function new_password(t)
    local password = t:prompt 'New private key PEM password'
    if password == nil then
        fail.raise('aborted')
    end
    if password == '' then
        return nil, nil
    end
    return 'aes256', password
end

-- The private key in PEM text, asking for its password when it has one
local function read_private(t, pem)
    local ok, key = pcall(myopenssl.read_pem, pem, true)
    if ok then return key end
    if not pem:find('ENCRYPTED', 1, true) then
        fail.raise('no private key')
    end
    local password = t:prompt 'Private key PEM password'
    if password == nil then fail.raise('aborted') end
    ok, key = pcall(myopenssl.read_pem, pem, true, password)
    if not ok then fail.raise('wrong password') end
    return key
end

-- One DER element at i: its tag, where its contents start, and where the
-- next element starts
local function der_element(der, i)
    local tag, len = der:byte(i, i + 1)
    local at = i + 2
    if len >= 0x80 then
        local n = len - 0x80
        len = 0
        for j = 0, n - 1 do len = len * 256 + der:byte(at + j) end
        at = at + n
    end
    return tag, at, at + len
end

-- The key identifier of a public key, as RFC 5280 4.2.1.2 method (1)
-- makes it: SHA-1 of the subjectPublicKey bit string's value, read out of
-- the SubjectPublicKeyInfo SEQUENCE { AlgorithmIdentifier, BIT STRING }
local function key_id(pkey)
    local spki = pkey:to_public_der()
    local _, inner = der_element(spki, 1)
    local _, _, after = der_element(spki, inner)
    local _, bits, stop = der_element(spki, after)
    -- the bit string's first byte counts its unused bits
    return myopenssl.get_digest 'sha1':digest(spki:sub(bits + 1, stop - 1))
end

--- What is registered for the key or certificate in a PEM file: with a
--- method, the certificate's fingerprint; without, the public key, and
--- the services command when services take it as itself.
---@param t any the task, to ask for a password
---@param filename string as typed
---@param method string|nil
---@return hub.Keys
local function show(t, filename, method)
    local how = method and methods[method]
    local pem = check_ok(file.read(config.user_path(filename)))

    -- a certificate's key, else a public key, else the private key's
    local x509, pkey
    local cert_ok, cert = pcall(myopenssl.read_x509, pem)
    if cert_ok then
        x509 = cert
        pkey = cert:get_pubkey()
    else
        local pub_ok, pub = pcall(myopenssl.read_pem, pem, false)
        pkey = pub_ok and pub or read_private(t, pem)
    end

    local type = pkey:type_name()
    ---@type hub.Keys
    local keys = {file = filename, type = type, certificate = x509 ~= nil,
        public_pem = pkey:to_public_pem(), method = method, commands = {}}
    if type == 'EC' then keys.group = pkey:export().group end

    if how and how.prefix then
        keys.fingerprint = how.prefix .. hex(myopenssl.get_digest(how.digest):digest(pkey:to_public_der()))
    elseif how then
        if not x509 then fail.raise(method .. ' fingerprints a certificate; ' .. filename .. ' has none') end
        keys.fingerprint = hex(x509:fingerprint(myopenssl.get_digest(how.digest))):upper()
    end

    if keys.fingerprint then
        keys.commands = {'/msg NickServ CERT ADD ' .. keys.fingerprint}
    elseif keys.group == 'prime256v1' then
        -- ECDSA-NIST256P-CHALLENGE, with the point compressed
        pkey:set_param('point-format', 'compressed')
        keys.public = mybase64.to_base64(pkey:export().pub)
        keys.commands = {'/msg NickServ SET PUBKEY ' .. keys.public}
    elseif type == 'X25519' then
        keys.public = mybase64.to_base64(pkey:export().pub)
        keys.commands = {'/msg NickServ SET X25519-PUBKEY ' .. keys.public}
    end
    return keys
end

-- Log what show found as a line that opens it, and show it
---@param keys hub.Keys
local function report(keys)
    local what = keys.certificate and 'certificate' or keys.type .. ' key'
    if keys.fingerprint then
        log.add_detail(nil, 'crypto', {kind = 'keys', data = keys}, '%s %s %s: %s',
            keys.file, what, keys.method, keys.fingerprint)
    elseif keys.commands[1] then
        log.add_detail(nil, 'crypto', {kind = 'keys', data = keys}, '%s %s: %s', keys.file, what, keys.commands[1])
    else
        log.add_detail(nil, 'crypto', {kind = 'keys', data = keys}, '%s %s', keys.file, what)
    end
    bus.emit('crypto.keys', {keys = keys})
end

M.commands = {
    {
        name = 'key_new', spec = '$g $g', usage = 'type file', group = 'keys',
        complete = function(_, before, seed)
            if not before:find '%S' then return starting(type_words, seed) end
            if before:match '^[^ ]+ +$' then return files.complete_path(seed) end
            return {}
        end,
        help = 'Make a private key file of the given type',
        fn = function(_, kind, filename)
            -- what follows the colon as typed: OpenSSL's curve names have case
            local name, arg = kind:match '^([^:]+):?(.*)$'
            local key_type = key_types[(name or ''):lower()]
            if not key_type then
                fail.raise('unknown key type ' .. kind .. '; one of ' .. type_list)
            end
            local generate = key_type(arg ~= '' and arg or nil)
            task.spawn('key_new', {owner = 'crypto'}, function(t)
                local cipher, password = new_password(t)
                local pkey <close> = generate()
                local pem = pkey:to_private_pem(cipher, password) .. '\n' .. pkey:to_public_pem()
                check_ok(files.write_private(config.user_path(filename), pem))
                report(show(t, filename))
            end)
        end,
    },
    {
        name = 'cert_new', spec = '$g $g', usage = 'keyfile certfile', group = 'keys',
        complete = function(_, before, seed)
            -- both arguments are paths
            if before:match '^ *[^ ]* *$' then return files.complete_path(seed) end
            return {}
        end,
        help = "Make a self-signed client certificate file for a key file's key",
        fn = function(_, keyfile, certfile)
            local pem = check_ok(file.read(config.user_path(keyfile)))
            task.spawn('cert_new', {owner = 'crypto'}, function(t)
                local pkey <close> = read_private(t, pem)
                local type = pkey:type_name()
                -- RSA and ECDSA sign a digest of the certificate; EdDSA and
                -- ML-DSA sign it whole
                local digest, options
                if type == 'X25519' or type == 'X448' then
                    fail.raise('an ' .. type .. ' key cannot sign a certificate')
                elseif type == 'RSA' or type == 'EC' then
                    digest = myopenssl.get_digest 'sha256'
                    -- the padding every server can verify
                    if type == 'RSA' then options = {['pad-mode'] = 'pkcs1'} end
                end
                local id <const> = key_id(pkey)
                local name <const> = {{'CN', 'snowcone'}}

                local x509 <close> = myopenssl.new_x509()
                x509:set_version(myopenssl.X509_VERSION_3)
                x509:set_serialNumber(0)
                x509:set_subjectName(name)
                x509:set_issuerName(name)
                x509:set_notBefore '19700101000000Z'
                x509:set_notAfter '20700101000000Z' -- services handle revocation
                x509:set_pubkey(pkey)
                x509:add_subjectKeyIdentifier(id)
                x509:add_authorityKeyIdentifier(id)
                x509:add_caConstraint(true)
                x509:sign(pkey, digest, options) -- must be last

                check_ok(files.write_private(config.user_path(certfile), x509:export()))
                log.add('crypto', '%s certificate for %s; /key_show %s METHOD shows its fingerprint',
                    certfile, keyfile, certfile)
            end)
        end,
    },
    {
        name = 'key_show', spec = '$g $g?', usage = 'file [method]', group = 'keys',
        complete = function(_, before, seed)
            if not before:find '%S' then return files.complete_path(seed) end
            if before:match '^[^ ]+ +$' then return starting(method_words, seed) end
            return {}
        end,
        help = "Show a key file's public key, or with a method (sha512, spki_sha256...) a certificate's fingerprint",
        fn = function(_, filename, method)
            if method and not methods[method] then
                fail.raise('unknown method ' .. method .. '; one of ' .. table.concat(method_words, ', '))
            end
            task.spawn('key_show', {owner = 'crypto'}, function(t)
                report(show(t, filename, method))
            end)
        end,
    },
}

return M
