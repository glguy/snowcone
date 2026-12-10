local myopenssl = require 'myopenssl'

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

assert(not pcall(myopenssl.read_raw, myopenssl.types.EVP_PKEY_X25519, true, ''))

do
    local priv_key_raw =
        "\x40\x37\xf1\x1e\x67\xe1\x8d\x2a\x01\x31\x25\x7d\x7a\xc5\x43\xe3\z
        \x17\xed\x6a\x92\xe7\x90\xe0\xc1\x55\x8d\xe8\xdc\x24\xfa\xbd\x5a"
    local pub_key_raw =
        "\xc8\x5b\x24\x85\x07\x76\x25\x69\x36\x2f\x93\x2c\x2f\x29\xaf\x22\z
        \xa5\x03\x4c\xc4\xcb\xb3\x90\x4e\x27\xd3\xe5\x5b\xbd\x05\x9a\x7c"
    local priv_key = myopenssl.read_raw(myopenssl.types.EVP_PKEY_X25519, true, priv_key_raw)
    local pub_key = myopenssl.read_raw(myopenssl.types.EVP_PKEY_X25519, false, pub_key_raw)
    assert(priv_key:export().pub == pub_key_raw)
    assert(pub_key:export().pub == pub_key_raw)
end

do
    local priv_key_raw =
        "\x40\x37\xf1\x1e\x67\xe1\x8d\x2a\x01\x31\x25\x7d\x7a\xc5\x43\xe3\z
        \x17\xed\x6a\x92\xe7\x90\xe0\xc1\x55\x8d\xe8\xdc\x24\xfa\xbd\x5a"
    local priv_key = myopenssl.read_raw(myopenssl.types.EVP_PKEY_ED25519, true, priv_key_raw)
    local pub_key = myopenssl.read_raw(myopenssl.types.EVP_PKEY_ED25519, false, priv_key:export().pub)
    local tbs = 'Hello world'
    local sig = priv_key:digest_sign(nil, tbs)
    print(sig)
    assert(pub_key:digest_verify(nil, sig, tbs))
end



local pem = io.open('test/rsa.pem'):read('a')
local priv = myopenssl.read_pem(pem, true)
priv:sign('a message') -- just make sure it doesn't blow up

pem = io.open('test/encrsa.pem'):read('a')
myopenssl.read_pem(pem, true, 'password')

-- Regressions from the S3 review (F-101 to F-109)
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

fails('unknown padding', priv.decrypt, priv, 'x', 'OAEP')
assert(priv:decrypt(priv:encrypt('hi', 'oaep'), 'oaep') == 'hi')

fails("no private key found in 'test/encrsa.pem'", myopenssl.pkey_from_store, 'test/encrsa.pem', true, 'wrong')
assert(myopenssl.pkey_from_store('test/encrsa.pem', true, 'password'))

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

print 'ok'
