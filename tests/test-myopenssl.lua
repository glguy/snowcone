-- myopenssl, the OpenSSL bindings.
-- Run with:  snowcone tests/test-myopenssl.lua

---@diagnostic disable: undefined-field

local keys = (arg[0]:match '^(.*)/[^/]*$' or '.') .. '/keys/'

assert(not pcall(myopenssl.get_digest, 'xyz'))

local sha256 = myopenssl.get_digest 'sha256'

assert(
    '\xba\x78\x16\xbf\x8f\x01\xcf\xea\x41\x41\x40\xde\x5d\xae\x22\x23\z
     \xb0\x03\x61\xa3\x96\x17\x7a\x9c\xb4\x10\xff\x61\xf2\x00\x15\xad'
    ==
    sha256:digest 'abc'
)

assert(
    '\xb0\x34\x4c\x61\xd8\xdb\x38\x53\x5c\xa8\xaf\xce\xaf\x0b\xf1\x2b\z
     \x88\x1d\xc2\x00\xc9\x83\x3d\xa7\x26\xe9\x37\x6c\x2e\x32\xcf\xf7'
    ==
    sha256:hmac('Hi There', '\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b\x0b')
)

assert(not pcall(myopenssl.read_raw, 'X25519', true, ''))

do
    local priv_key_raw =
        "\x40\x37\xf1\x1e\x67\xe1\x8d\x2a\x01\x31\x25\x7d\x7a\xc5\x43\xe3\z
        \x17\xed\x6a\x92\xe7\x90\xe0\xc1\x55\x8d\xe8\xdc\x24\xfa\xbd\x5a"
    local pub_key_raw =
        "\xc8\x5b\x24\x85\x07\x76\x25\x69\x36\x2f\x93\x2c\x2f\x29\xaf\x22\z
        \xa5\x03\x4c\xc4\xcb\xb3\x90\x4e\x27\xd3\xe5\x5b\xbd\x05\x9a\x7c"
    local priv_key = myopenssl.read_raw('X25519', true, priv_key_raw)
    local pub_key = myopenssl.read_raw('X25519', false, pub_key_raw)
    assert(priv_key:export().pub == pub_key_raw)
    assert(pub_key:export().pub == pub_key_raw)
end

do
    local priv_key_raw =
        "\x40\x37\xf1\x1e\x67\xe1\x8d\x2a\x01\x31\x25\x7d\x7a\xc5\x43\xe3\z
        \x17\xed\x6a\x92\xe7\x90\xe0\xc1\x55\x8d\xe8\xdc\x24\xfa\xbd\x5a"
    local priv_key = myopenssl.read_raw('ED25519', true, priv_key_raw)
    local pub_key = myopenssl.read_raw('ED25519', false, priv_key:export().pub)
    local tbs = 'Hello world'
    local sig = priv_key:digest_sign(nil, tbs)
    print(sig)
    assert(pub_key:digest_verify(nil, sig, tbs))
end



local pem = assert(io.open(keys .. 'rsa.pem')):read 'a'
local priv = myopenssl.read_pem(pem, true)
priv:sign('a message', {['pad-mode'] = 'pkcs1'}) -- just make sure it doesn't blow up

pem = assert(io.open(keys .. 'encrsa.pem')):read 'a'
myopenssl.read_pem(pem, true, 'password')

-- Arguments that OpenSSL would misread, crash on or cut short
local function fails(pattern, f, ...)
    local ok, err = pcall(f, ...)
    assert(not ok, 'expected failure: ' .. pattern)
    assert(string.find(err, pattern, 1, true), err)
end

local closed = myopenssl.bignum(5)
getmetatable(closed).__close(closed)
assert(pcall(getmetatable(closed).__gc, closed))

local seven = myopenssl.bignum(7)
assert(rawequal(seven, myopenssl.bignum(seven)))
fails('bad bignum string', myopenssl.bignum, '')
fails('out of range', function() return seven << ((1 << 32) + 1) end)
assert(tostring(seven << 1) == '14')
-- == compares a bignum with another kind of userdata as unequal, not an error
local key = myopenssl.gen_pkey('ED25519')
assert(not (seven == key) and not (key == seven))
assert(seven == myopenssl.bignum(7) and seven ~= myopenssl.bignum(8))
fails('BN* expected', function() return seven < key end)

fails("unknown digest 'nope'", myopenssl.get_digest, 'nope')
fails('out of range', sha256.pbkdf2, sha256, 'p', 's', (1 << 32) + 1, 32)
fails('out of range', myopenssl.rand, -1)

-- a name handed to OpenSSL as a C string must not end early at a NUL
fails('contains a NUL byte', myopenssl.get_digest, 'sha256\0x')
fails('contains a NUL byte', myopenssl.gen_pkey, 'EC', 'P-256\0x')
fails('contains a NUL byte', myopenssl.gen_pkey, 'ED25519\0x')

local ed = myopenssl.gen_pkey 'ED25519'
assert(not ed:digest_verify(nil, string.rep('\0', 64), 'msg'))
-- the failed verification must not leak into the next error
local ok, err = pcall(myopenssl.get_digest, 'nope')
assert(not ok and not err:find('\n'), err)

local x509 = myopenssl.new_x509()
fails('invalid field name', x509.set_subjectName, x509, {{'CNN', 'typo'}})
fails('list of {field, value} pairs', x509.set_subjectName, x509, {CN = 'a'})
fails('name entry 2', x509.set_subjectName, x509, {{'CN', 'a'}, {'O'}})
assert(next(x509:get_subjectName()) == nil)
-- order and repeats are kept; fields round-trip by short name or OID
x509:set_subjectName{{'O', 'b'}, {'OU', 'x'}, {'OU', 'y'}, {'commonName', 'a'}, {'1.2.3.4', 'z'}}
local got = {}
for i, entry in ipairs(x509:get_subjectName()) do got[i] = entry[1] .. '=' .. entry[2] end
assert(table.concat(got, ',') == 'O=b,OU=x,OU=y,CN=a,1.2.3.4=z', table.concat(got, ','))

do
    local equal = myopenssl.constant_time_equal
    assert(equal('', '') and equal('a\0b', 'a\0b'))
    assert(not equal('a\0b', 'a\0c') and not equal('abc', 'xbc'))
    assert(not equal('abc', 'ab') and not equal('', 'a'))
    fails('string expected', equal, 'a', nil)
end

-- Options of the pkey operations
do
    local function pad(mode, more)
        local options = {['pad-mode'] = mode}
        for k, v in pairs(more or {}) do options[k] = v end
        return options
    end
    local required = "option 'pad-mode' is required for an RSA key"
    fails(required, priv.encrypt, priv, 'x')
    fails(required, priv.decrypt, priv, 'x', {})
    fails(required, priv.sign, priv, 'x')
    fails(required, priv.verify, priv, 'x', 'x')
    fails(required, priv.verify_recover, priv, 'x')
    fails(required, priv.digest_sign, priv, sha256, 'x')
    fails(required, priv.digest_verify, priv, sha256, 'x', 'x', {})
    fails('table expected', priv.decrypt, priv, 'x', 'oaep')
    -- OpenSSL itself would sign with its default for a mode it doesn't know
    local refused = "option 'pad-mode' has a value"
    for _, mode in ipairs {'OAEP', 'pss', 'bogus', 6} do
        fails(refused, priv.encrypt, priv, 'x', pad(mode))
    end
    for _, mode in ipairs {'PSS', 'oaep', 'bogus', 6} do
        fails(refused, priv.sign, priv, 'x', pad(mode))
        fails(refused, priv.digest_sign, priv, sha256, 'x', pad(mode))
        fails(refused, priv.digest_verify, priv, sha256, 'x', 'x', pad(mode))
    end
    for _, saltlen in ipairs {'Digest', '20x', -9} do
        assert(not pcall(priv.digest_sign, priv, sha256, 'x', pad('pss', {saltlen = saltlen})), saltlen)
    end
    fails("option 'nope' is not one", priv.encrypt, priv, 'x', pad('oaep', {nope = 1}))
    fails("option 'saltlen' is not one", priv.encrypt, priv, 'x', pad('oaep', {saltlen = 1}))
    fails('option names must be strings', priv.encrypt, priv, 'x', pad('oaep', {'x'}))
    fails("option 'digest' must be", priv.encrypt, priv, 'x', pad('oaep', {digest = true}))
    fails("option 'digest' must be", priv.encrypt, priv, 'x', pad('oaep', {digest = 'sha256\0'}))
    fails("option 'oaep-label' must be a string", priv.encrypt, priv, 'x', pad('oaep', {['oaep-label'] = 1}))
    fails("option 'pad-mode' is not one", ed.digest_sign, ed, nil, 'x', pad 'pss')

    local pub = myopenssl.read_pem(priv:to_public_pem(), false)

    -- An option a metatable supplies counts as much as one in the table
    local inherited = setmetatable({}, {__index = pad 'pss'})
    assert(pub:digest_verify(sha256, priv:digest_sign(sha256, 'msg', inherited), 'msg', pad 'pss'))
    local size = #priv:sign('x', pad 'pkcs1')
    assert(priv:decrypt(pub:encrypt('hi', pad 'pkcs1'), pad 'pkcs1') == 'hi')
    assert(priv:decrypt(pub:encrypt('hi', pad 'oaep'), pad 'oaep') == 'hi')
    local block = '\0' .. string.rep('a', size - 1)
    assert(priv:decrypt(pub:encrypt(block, pad 'none'), pad 'none') == block)

    -- OAEP's defaults, spelled out, and that each option has its effect
    local sha1 = myopenssl.get_digest 'sha1'
    local plain = pub:encrypt('hi', pad 'oaep')
    assert(priv:decrypt(plain, pad('oaep', {digest = sha1, ['mgf1-digest'] = 'SHA1', ['oaep-label'] = ''})) == 'hi')
    local special = pad('oaep', {digest = sha1, ['mgf1-digest'] = sha256, ['oaep-label'] = 'a\0b'})
    local sealed = pub:encrypt('hi', special)
    assert(priv:decrypt(sealed, special) == 'hi')
    for option, other in pairs {digest = 'SHA224', ['mgf1-digest'] = 'SHA1', ['oaep-label'] = 'a'} do
        local wrong = pad('oaep', special)
        wrong[option] = other
        assert(not pcall(priv.decrypt, priv, sealed, wrong), option)
    end

    -- PSS, whose signature has the salt length it was given
    for _, mode in ipairs {'pkcs1', 'pss', 'x931'} do
        local sig = priv:digest_sign(sha256, 'msg', pad(mode))
        assert(pub:digest_verify(sha256, sig, 'msg', pad(mode)), mode)
        assert(pub:digest_verify(sha256, sig, 'other', pad(mode)) == false, mode)
        assert(pub:digest_verify(sha256, sig, 'msg', pad(mode == 'pss' and 'pkcs1' or 'pss')) == false, mode)
    end
    local salted = priv:digest_sign(sha256, 'msg', pad('pss', {saltlen = 20}))
    for saltlen, want in pairs {[20] = true, ['20'] = true, auto = true, digest = false, [21] = false} do
        assert(pub:digest_verify(sha256, salted, 'msg', pad('pss', {saltlen = saltlen})) == want, saltlen)
    end

    -- Signing a digest is the same as digesting and signing
    local hash = sha256:digest 'msg'
    local named = pad('pkcs1', {digest = sha256})
    local sig = priv:sign(hash, named)
    assert(sig == priv:digest_sign(sha256, 'msg', pad 'pkcs1'))
    assert(pub:verify(sig, hash, named))
    assert(pub:verify(sig, hash, pad 'pkcs1') == false)
    assert(pub:verify_recover(sig, named) == hash)
    assert(pub:verify_recover(string.rep('\0', size), named) == nil)
    local pss = pad('pss', {digest = sha256, saltlen = 'digest'})
    assert(pub:digest_verify(sha256, priv:sign(hash, pss), 'msg', pad('pss', {saltlen = 'digest'})))

    -- Integer and octet string options, where this OpenSSL has them
    local ec = myopenssl.gen_pkey('EC', 'P-256')
    local ok, det = pcall(ec.digest_sign, ec, sha256, 'msg', {['nonce-type'] = 1})
    if ok then
        assert(det == ec:digest_sign(sha256, 'msg', {['nonce-type'] = 1}))
        assert(ec:digest_verify(sha256, det, 'msg'))
        fails('must be an integer', ec.digest_sign, ec, sha256, 'msg', {['nonce-type'] = '1'})
    else
        assert(det:find("option 'nonce-type' is not one", 1, true), det)
    end
    local made, ml = pcall(myopenssl.gen_pkey, 'ML-DSA-44')
    if made then
        local context = {['context-string'] = 'ctx'}
        local signed = ml:digest_sign(nil, 'msg', context)
        assert(ml:digest_verify(nil, signed, 'msg', context))
        assert(ml:digest_verify(nil, signed, 'msg') == false)
    end
end

fails("no private key found in '" .. keys .. "encrsa.pem'", myopenssl.pkey_from_store, keys .. 'encrsa.pem', true, 'wrong')
assert(myopenssl.pkey_from_store(keys .. 'encrsa.pem', true, 'password'))

-- An EC key has signed integer parameters, which OSSL_PARAM_get_BN takes
-- only from OpenSSL 3.2
do
    local ec = myopenssl.gen_pkey('EC', 'P-256')
    local params = ec:export()
    assert(#params.pub == 65, #params.pub)
    assert(params.priv and tostring(params.priv):find '^%d+$')
    for _, v in pairs(params) do
        assert(type(v) == 'string' or tostring(v):find '^%-?%d+$', tostring(v))
    end
end

-- Negation and tostring of results made inside the library
assert(tostring(-seven) == '-7')
assert(tostring(-(-seven)) == '7')
local q, r = myopenssl.bignum(-7):div_mod(myopenssl.bignum(2))
assert(tostring(q) == '-3' and tostring(r) == '-1')

-- The argument number counts from after self in a method call
fails('bad argument #1', function() x509:set_subjectName{{'CN', 'a'}, {'O'}} end)

-- A key or certificate read back is usable
do
    local cert = myopenssl.new_x509()
    cert:set_pubkey(ed)
    cert:set_serialNumber(1)
    cert:set_notBefore '20260101000000Z'
    cert:set_notAfter '20270101000000Z'
    cert:set_subjectName{{'CN', 'test'}}
    cert:set_issuerName{{'CN', 'test'}}
    cert:sign(ed)
    local copy = myopenssl.read_x509(cert:export())
    assert(copy:get_pubkey():export().pub == ed:export().pub)
    assert(copy:get_subjectName()[1][2] == 'test')
end

-- A malformed signature is false for every key type, not an error
do
    local ec = myopenssl.gen_pkey('EC', 'P-256')
    local sig = ec:digest_sign(sha256, 'msg')
    assert(ec:digest_verify(sha256, sig, 'msg'))
    assert(ec:digest_verify(sha256, sig, 'other') == false)
    for _, bad in ipairs {'', 'not DER', string.rep('\0', 72)} do
        assert(ec:digest_verify(sha256, bad, 'msg') == false, bad)
        assert(ec:verify(bad, sha256:digest 'msg') == false, bad)
    end
    assert(ec:verify(ec:sign(sha256:digest 'msg'), sha256:digest 'msg'))
    assert(ed:digest_verify(nil, 'short', 'msg') == false)
    -- the failures leave nothing queued for the next error
    local _, err = pcall(myopenssl.get_digest, 'nope')
    assert(not err:find '\n', err)
end

-- OpenSSL's errors follow the message, one per line, and are drained
do
    local read, why = pcall(myopenssl.read_pem, 'not a key', false)
    assert(not read and why:find '^OpenSSL error in PEM_read_bio_PUBKEY\n', why)
    local _, again = pcall(myopenssl.get_digest, 'nope')
    assert(not again:find '\n', again)
end

-- Signing a certificate, and checking its signature
do
    local function make(key)
        local cert = myopenssl.new_x509()
        cert:set_version(myopenssl.X509_VERSION_3)
        cert:set_serialNumber(1)
        cert:set_subjectName {{'CN', 'test'}}
        cert:set_issuerName {{'CN', 'test'}}
        cert:set_notBefore '20260101000000Z'
        cert:set_notAfter '20270101000000Z'
        cert:set_pubkey(key)
        return cert
    end
    -- the certificate as another program would see it
    local function reread(cert) return myopenssl.read_x509_der(cert:to_der()) end

    local cert = make(priv)
    fails("option 'pad-mode' is required", cert.sign, cert, priv, sha256)
    fails("option 'pad-mode' has a value", cert.sign, cert, priv, sha256, {['pad-mode'] = 'PSS'})
    local algorithms = {
        {'sha256WithRSAEncryption', {['pad-mode'] = 'pkcs1'}},
        {'rsassaPss', {['pad-mode'] = 'pss'}},
        {'rsassaPss', {['pad-mode'] = 'pss', saltlen = 'digest'}},
        {'rsassaPss', {['pad-mode'] = 'pss', saltlen = 20, ['mgf1-digest'] = 'SHA1'}},
    }
    for _, case in ipairs(algorithms) do
        cert:sign(priv, sha256, case[2])
        local copy = reread(cert)
        assert(copy:to_text():find('Signature Algorithm: ' .. case[1], 1, true), copy:to_text())
        assert(copy:verify(myopenssl.read_pem(priv:to_public_pem(), false)))
        assert(copy:verify(myopenssl.gen_pkey('RSA', 2048)) == false)
        assert(copy:verify(ed) == false)
    end

    local ec = myopenssl.gen_pkey('EC', 'P-256')
    for _, case in ipairs {{ed}, {ec, sha256}} do
        local other = make(case[1])
        other:sign(case[1], case[2])
        assert(reread(other):verify(other:get_pubkey()))
        -- changed after it was signed
        other:set_serialNumber(2)
        assert(reread(other):verify(case[1]) == false)
    end

    -- Any change to a certificate that was read shows in what it encodes to
    -- and breaks its signature, until it is signed again
    local signed = make(ed)
    signed:sign(ed)
    local sha1 = myopenssl.get_digest 'sha1'
    local changes = {
        set_version = 0,
        set_serialNumber = 99,
        set_subjectName = {{'CN', 'other'}},
        set_issuerName = {{'CN', 'other'}},
        set_notBefore = '20260102000000Z',
        set_notAfter = '20270102000000Z',
        set_pubkey = ec,
        add_caConstraint = true,
        add_subjectKeyIdentifier = 'id',
    }
    for setter, value in pairs(changes) do
        local copy = reread(signed)
        assert(copy:verify(ed), setter)
        copy:to_text()
        copy:fingerprint(sha1)
        copy[setter](copy, value)
        assert(copy:verify(ed) == false, setter)
        assert(copy:to_der() ~= signed:to_der(), setter)
        for _, digest in ipairs {sha1, sha256} do
            assert(copy:fingerprint(digest) == digest:digest(copy:to_der()), setter)
        end
        copy:sign(ed)
        assert(reread(copy):verify(ed), setter)
    end

    -- the failures leave nothing queued for the next error
    local _, err = pcall(myopenssl.get_digest, 'nope')
    assert(not err:find '\n', err)
end

-- DER round trips, text, and the SubjectPublicKeyInfo of a certificate's key
do
    local key = myopenssl.gen_pkey 'ED25519'
    local x = myopenssl.new_x509()
    x:set_version(myopenssl.X509_VERSION_3)
    x:set_serialNumber(7)
    x:set_subjectName {{'CN', 'der test'}}
    x:set_issuerName {{'CN', 'der test'}}
    x:set_notBefore '20000101000000Z'
    x:set_notAfter '20300101000000Z'
    x:set_pubkey(key)
    x:sign(key)

    local der = x:to_der()
    local copy = myopenssl.read_x509_der(der)
    assert(copy:to_der() == der)
    assert(copy:export() == x:export())
    assert(copy:get_subjectName()[1][2] == 'der test')
    fails('trailing bytes', myopenssl.read_x509_der, der .. '\0')
    fails('d2i_X509', myopenssl.read_x509_der, 'not DER')

    local text = copy:to_text()
    assert(text:find('CN = der test', 1, true), text)
    assert(text:find('ED25519', 1, true), text)

    -- 12 bytes of ED25519 SPKI header, then the raw key
    local spki = copy:get_pubkey():to_public_der()
    assert(#spki == 44 and spki:sub(13) == key:export().pub)
    assert(spki == key:to_public_der())
end

-- Every name OpenSSL's providers know for a digest finds it
for _, name in ipairs {'SHA256', 'SHA2-256', 'SHA-256', 'sha2-256'} do
    assert(myopenssl.get_digest(name):digest 'abc' == sha256:digest 'abc', name)
end

-- An XOF digests to any length; other digests refuse one
do
    local shake = myopenssl.get_digest 'shake256'
    assert(shake:xof() and not sha256:xof())
    -- SHAKE256("") from FIPS 202's test vectors
    assert(shake:digest('', 8) == '\x46\xb9\xdd\x2b\x0b\xa8\x8d\x13')
    assert(#shake:digest('abc', 100) == 100)
    assert(shake:digest('abc', 100):sub(1, 32) == shake:digest('abc', 32))
    fails('not an XOF', sha256.digest, sha256, 'abc', 32)
    fails('out of range', shake.digest, shake, 'abc', 0)
end

-- A closed digest is refused
do
    local kept
    do
        local digest <close> = myopenssl.get_digest 'sha256'
        kept = digest
    end
    fails('digest already closed', kept.digest, kept, 'abc')
    fails('digest already closed', kept.xof, kept)
end

-- An encrypted key is written only with a password that can read it back
do
    local key = myopenssl.gen_pkey 'ED25519'
    local longest = string.rep('p', 1024)
    local read = myopenssl.read_pem(key:to_private_pem('aes256', longest), true, longest)
    assert(read:to_public_pem() == key:to_public_pem())
    fails('too long', key.to_private_pem, key, 'aes256', longest .. 'p')
    fails('contains a NUL byte', key.to_private_pem, key, 'aes256\0x', 'p')
    fails('EVP_CIPHER_fetch', key.to_private_pem, key, 'no-such-cipher', 'p')
end

-- Raw keys are read by type name
do
    for _, type in ipairs {'no-such-type', 'x25519', '1.3.101.110', 'HMAC', 'SM2'} do
        fails("unknown key type '" .. type .. "'", myopenssl.read_raw, type, true, ('k'):rep(32))
    end
    fails('EVP_PKEY_new_raw_private_key_ex', myopenssl.read_raw, 'X25519', true, 'short')
    fails('contains a NUL byte', myopenssl.read_raw, 'X25519\0x', true, 'x')

    for _, type in ipairs {'X25519', 'X448', 'ED25519', 'ED448', 'ML-DSA-44', 'ML-DSA-65', 'ML-DSA-87'} do
        local made, key = pcall(myopenssl.gen_pkey, type)
        assert(made or type:find '^ML%-DSA', key) -- from OpenSSL 3.5
        if made then
            local parts = key:export()
            local private = myopenssl.read_raw(type, true, parts.priv)
            local public = myopenssl.read_raw(type, false, parts.pub)
            assert(private:type_name() == type)
            assert(private:to_public_pem() == key:to_public_pem())
            assert(public:to_public_pem() == key:to_public_pem())
        end
    end
end

-- A certificate's public key outlives the certificate
do
    local key = myopenssl.gen_pkey 'ED25519'
    local cert = myopenssl.new_x509()
    fails('X509_get0_pubkey', cert.get_pubkey, cert)
    cert:set_pubkey(key)
    local public = cert:get_pubkey()
    do local _ <close> = cert end
    assert(public:to_public_pem() == key:to_public_pem())
end

print 'ok'
