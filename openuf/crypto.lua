--[[
	AES-128-CBC and AES-128-GCM wrappers.

	Backend selection (in priority order):
	  1. lua-openssl (require "openssl") — preferred. apk package "lua-openssl"
	     on OpenWrt 25.12+. In-process, supports both CBC and GCM.
	  2. luacrypto  (require "crypto")   — legacy. Only on older OpenWrt where the
	     "luacrypto" package still exists (dropped from the 25.12 feeds).
	  3. aeslua.lua — AES-128-CBC in plain Lua, when there is neither: a
	     development machine or a broken install. CBC only (GCM needs
	     lua-openssl), slow, not constant-time, and announced on stderr. It
	     is NOT the openssl(1) command, which this module never runs.

	All keys and IVs are passed as 32-char hex strings (16 raw bytes).
	Plaintext and ciphertext are Lua binary strings.
]]--

local M = {}

M.DEFAULT_KEY = "ba86f2bbe107c7c57eb5f2690775c712"

-- Injectable for tests: override to return deterministic IVs
M._random_bytes = nil

-- Convert 32-char hex string → 16-byte binary string
function M.hex_to_bin(hex)
	return (hex:gsub("..", function(h) return string.char(tonumber(h, 16)) end))
end

-- Convert binary string → hex string
function M.bin_to_hex(bin)
	return (bin:gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
end

-- Generate a random binary string of `len` bytes (default 16)
function M.random_iv(len)
	len = len or 16
	if M._random_bytes then
		return M._random_bytes(len)
	end
	-- Try /dev/urandom (available on Linux and macOS)
	local f = io.open("/dev/urandom", "rb")
	if f then
		local bytes = f:read(len)
		f:close()
		if bytes and #bytes == len then return bytes end
	end
	-- No fallback to math.random seeded from os.time(): an IV anyone can
	-- guess from the clock is worse than an inform that is not sent.
	error("crypto: /dev/urandom unreadable -- no IV")
end

-- PKCS#7 pad to block boundary
local function pkcs7_pad(data, blocksize)
	blocksize = blocksize or 16
	local pad = blocksize - (#data % blocksize)
	return data .. string.rep(string.char(pad), pad)
end

-- Strip PKCS#7 padding; raises error on invalid padding
local function pkcs7_unpad(data)
	if #data == 0 then error("pkcs7_unpad: empty input") end
	local pad = string.byte(data, #data)
	if pad < 1 or pad > 16 then
		error("pkcs7_unpad: invalid padding byte " .. tostring(pad))
	end
	for i = #data - pad + 1, #data do
		if string.byte(data, i) ~= pad then
			error("pkcs7_unpad: padding mismatch at byte " .. i)
		end
	end
	return data:sub(1, #data - pad)
end

-- Backend detection. lua-openssl is preferred; luacrypto is a legacy fallback.
--
-- luacrypto is only looked for without lua-openssl, and only as the C module
-- it is: Lua's default package.path includes "./?.lua", and the daemons run
-- from /opt/openuf, so require("crypto") resolved right back to this file and
-- loaded a second copy of it into package.loaded for the life of the process.
-- package.path is emptied for that one require. The shape check stays as a
-- belt: this module's own table has no `encrypt`.
local _ossl_ok,   _ossl    = pcall(require, "openssl")
local _crypto_ok, _lcrypto = false, nil
if not _ossl_ok then
	local path = package.path
	package.path = ""
	_crypto_ok, _lcrypto = pcall(require, "crypto")
	package.path = path
	_crypto_ok = _crypto_ok and type(_lcrypto) == "table" and type(_lcrypto.encrypt) == "function"
end

-- No AES binding at all. There used to be an openssl(1) CLI fallback here; it
-- put the authkey on a command line (readable in /proc by any local user) and
-- the plaintext inform in /tmp, and it was removed for that (PR #6,
-- 2026-11-17). What stands in now is aeslua.lua: the same cipher in plain
-- Lua, so the key never leaves the process and the code runs wherever Lua
-- does -- which matters on a development machine, where no lua-openssl rock
-- exists for a current Lua and the whole suite otherwise cannot encrypt.
--
-- lua-openssl is a hard dependency on a device (Makefile DEPENDS,
-- install.sh), so a device that gets here has a broken install: said once,
-- on stderr, because the plain-Lua cipher is slow and not constant-time and
-- has no GCM, without which no controller finishes an adoption.
local _aeslua, _aeslua_said = nil, false
local function _fallback()
	if not _aeslua then
		for _, p in ipairs({"aeslua.lua", "openuf/aeslua.lua"}) do
			local f = io.open(p, "r")
			if f then f:close(); _aeslua = dofile(p); break end
		end
		if not _aeslua then
			error("crypto: no AES binding (install lua-openssl), and aeslua.lua is not beside this file")
		end
	end
	if not _aeslua_said and not OPENUF_TEST_MODE then
		_aeslua_said = true
		io.stderr:write("crypto: no AES binding -- using the built-in plain-Lua AES-128-CBC "
			.. "(slow, not constant-time, no GCM). Install lua-openssl.\n")
	end
	return _aeslua
end

-- AES-128-CBC encrypt
-- key_hex: 32-char hex string
-- iv: 16-byte binary string (from M.random_iv())
-- plaintext: binary string
-- returns: ciphertext binary string (PKCS#7 padded)
function M.aes_cbc_encrypt(key_hex, iv, plaintext)
	local padded = pkcs7_pad(plaintext, 16)
	local key = M.hex_to_bin(key_hex)
	if _ossl_ok then
		-- lua-openssl: pad ourselves (padding(false)) so the wire format matches
		-- the controller, which PKCS#7-pads then encrypts with no extra padding.
		local ctx = _ossl.cipher.get("aes-128-cbc"):new(true, key, iv)
		ctx:padding(false)
		return ctx:update(padded) .. ctx:final()
	elseif _crypto_ok then
		-- luacrypto: encrypt(algo, data, key, iv[, raw])
		-- Pass raw=true (or omit for raw binary output depending on version)
		local ok, result = pcall(_lcrypto.encrypt, "aes-128-cbc", padded, key, iv, true)
		if not ok then
			-- Some versions don't take the raw flag; try without
			result = _lcrypto.encrypt("aes-128-cbc", padded, key, iv)
			-- Raw or base64, decided by length, not by guessing from the
			-- bytes: with no padding added, raw ciphertext is exactly as long
			-- as the padded input, and its bytes can by chance all be
			-- base64 letters. Anything else must decode to that length.
			if type(result) == "string" and #result ~= #padded then
				local ok2, dec = pcall(function() return require("mime").unb64(result) end)
				if not (ok2 and type(dec) == "string" and #dec == #padded) then
					error("crypto: luacrypto returned neither raw nor base64 ciphertext")
				end
				result = dec
			end
		end
		return result
	else
		return _fallback().cbc_encrypt(key, iv, padded)
	end
end

-- AES-128-CBC decrypt
-- key_hex: 32-char hex string
-- iv: 16-byte binary string
-- ciphertext: binary string
-- returns: plaintext binary string (PKCS#7 stripped)
function M.aes_cbc_decrypt(key_hex, iv, ciphertext)
	local key = M.hex_to_bin(key_hex)
	if _ossl_ok then
		local ctx = _ossl.cipher.get("aes-128-cbc"):new(false, key, iv)
		ctx:padding(false)
		return pkcs7_unpad(ctx:update(ciphertext) .. ctx:final())
	elseif _crypto_ok then
		local ok, result = pcall(_lcrypto.decrypt, "aes-128-cbc", ciphertext, key, iv, true)
		if not ok then
			result = _lcrypto.decrypt("aes-128-cbc", ciphertext, key, iv)
		end
		return pkcs7_unpad(result)
	else
		return pkcs7_unpad(_fallback().cbc_decrypt(key, iv, ciphertext))
	end
end

-- ---------------------------------------------------------------------------
-- GCM through lua-openssl, with or without its AAD flag.
--
-- lua-openssl added the second argument of ctx:update(data, isAAD) after
-- 0.8.5. Older builds -- 0.8.5 is what OpenWrt 24.10 ships -- ignore it and
-- encrypt the "AAD" as if it were plaintext: the output is thrown away, the
-- keystream moves on by #aad bytes, and every ciphertext and tag that follows
-- is wrong. The controller then answers each GCM inform with HTTP 400
-- ("inform decryption failed ... GeneralSecurityException" in server.log) and
-- the device sits at "Adopting" for ever.
--
-- GCM's ciphertext does not depend on the AAD, only the tag does. So where
-- the flag is not honoured, the ciphertext still comes from lua-openssl (run
-- with no AAD) and the tag is computed here, per NIST SP 800-38D: GHASH in
-- plain Lua, the two block encryptions it needs (H and E(K, J0)) through
-- lua-openssl's AES-ECB. Where the flag works, nothing changes.
local _bit
local function _b()
	if not _bit then
		local util = package.loaded["openuf.util"]
			or assert(loadfile("util.lua") or loadfile("openuf/util.lua"))()
		_bit = util.bit()
	end
	return _bit
end

-- 16 bytes <-> four big-endian 32-bit words
local function _words(s, i)
	i = i or 1
	local b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15, b16 =
		string.byte(s, i, i + 15)
	return
		((b1 * 256 + b2) * 256 + b3) * 256 + b4,
		((b5 * 256 + b6) * 256 + b7) * 256 + b8,
		((b9 * 256 + b10) * 256 + b11) * 256 + b12,
		((b13 * 256 + b14) * 256 + b15) * 256 + b16
end
local function _bytes(a, b, c, d)
	local bit = _b()
	local band, rshift = bit.band, bit.rshift
	local function w(x)
		return string.char(band(rshift(x, 24), 255), band(rshift(x, 16), 255),
			band(rshift(x, 8), 255), band(x, 255))
	end
	return w(a) .. w(b) .. w(c) .. w(d)
end

-- Multiplying by a fixed H is linear over the bits of X, so X * H is the XOR,
-- over the 16 bytes of X, of a per-position table entry: T[pos][byte]. The
-- tables (16 x 256 entries of four words) are built once per H -- the
-- authkey, and so H, only changes on adoption -- and turn each block into 16
-- lookups instead of 128 shift-and-reduce steps: about 12x faster on a
-- 24Kc AP, which matters for a full inform every 10 s.
local _tab_h, _t1, _t2, _t3, _t4
local function _tables(h1, h2, h3, h4)
	local key = h1 .. ":" .. h2 .. ":" .. h3 .. ":" .. h4
	if _tab_h == key then return _t1, _t2, _t3, _t4 end
	local bit = _b()
	local band, bxor, rshift, lshift = bit.band, bit.bxor, bit.rshift, bit.lshift
	-- V[j] = H * x^j for j = 0..127 (the V of Algorithm 1 after j steps)
	local v1, v2, v3, v4 = {}, {}, {}, {}
	local a, b, c, d = h1, h2, h3, h4
	for j = 0, 127 do
		v1[j], v2[j], v3[j], v4[j] = a, b, c, d
		local lsb = band(d, 1)
		d = bxor(rshift(d, 1), lshift(band(c, 1), 31))
		c = bxor(rshift(c, 1), lshift(band(b, 1), 31))
		b = bxor(rshift(b, 1), lshift(band(a, 1), 31))
		a = rshift(a, 1)
		if lsb ~= 0 then a = bxor(a, 0xe1000000) end
	end
	local t1, t2, t3, t4 = {}, {}, {}, {}
	for pos = 0, 15 do
		local base = pos * 256
		t1[base], t2[base], t3[base], t4[base] = 0, 0, 0, 0
		local top = 1
		for byte = 1, 255 do
			if byte >= top * 2 then top = top * 2 end
			-- top is the byte's highest set bit; its weight 2^(7-k) is bit
			-- k (MSB first) of this byte, which is bit 8*pos+k of X
			local k = 7 - math.floor(math.log(top) / math.log(2) + 0.5)
			local j, r = 8 * pos + k, base + byte - top
			t1[base + byte] = bxor(t1[r], v1[j])
			t2[base + byte] = bxor(t2[r], v2[j])
			t3[base + byte] = bxor(t3[r], v3[j])
			t4[base + byte] = bxor(t4[r], v4[j])
		end
	end
	_tab_h, _t1, _t2, _t3, _t4 = key, t1, t2, t3, t4
	return t1, t2, t3, t4
end

-- GHASH_H over data, which is zero-padded to a whole number of blocks;
-- y1..y4 is the running state (all zero to start).
local function _ghash(h1, h2, h3, h4, data, y1, y2, y3, y4)
	local bit = _b()
	local band, bxor, rshift = bit.band, bit.bxor, bit.rshift
	local t1, t2, t3, t4 = _tables(h1, h2, h3, h4)
	y1, y2, y3, y4 = y1 or 0, y2 or 0, y3 or 0, y4 or 0
	local rem = #data % 16
	if rem ~= 0 then data = data .. string.rep(string.char(0), 16 - rem) end
	local byte = string.byte
	for i = 1, #data, 16 do
		local x = { y1, y2, y3, y4 }
		local a, b, c, d = _words(data, i)
		x[1], x[2], x[3], x[4] = bxor(x[1], a), bxor(x[2], b), bxor(x[3], c), bxor(x[4], d)
		local z1, z2, z3, z4 = 0, 0, 0, 0
		local pos = 0
		for w = 1, 4 do
			local xw = x[w]
			for sh = 24, 0, -8 do
				local idx = pos * 256 + band(rshift(xw, sh), 255)
				z1, z2, z3, z4 = bxor(z1, t1[idx]), bxor(z2, t2[idx]), bxor(z3, t3[idx]), bxor(z4, t4[idx])
				pos = pos + 1
			end
		end
		y1, y2, y3, y4 = z1, z2, z3, z4
	end
	return y1, y2, y3, y4
end

-- 64-bit big-endian bit length of a byte count (inform payloads stay far
-- below 2^29 bytes, so the high word is always zero)
local function _bitlen(n)
	return string.rep(string.char(0), 4) .. string.char(
		math.floor(n / 2^21) % 256, math.floor(n / 2^13) % 256,
		math.floor(n / 2^5) % 256, (n * 8) % 256)
end

local function _ecb_block(bits, key, block)
	local ctx = _ossl.cipher.get("aes-" .. bits .. "-ecb"):encrypt_new()
	ctx:init(key)
	ctx:padding(false)
	return ctx:update(block) .. ctx:final()
end

-- The tag of (aad, ct) under key/iv, computed without lua-openssl's GCM.
function M._gcm_tag_soft(bits, key, iv, aad, ct)
	local bxor = _b().bxor
	local zero = string.rep(string.char(0), 16)
	local h1, h2, h3, h4 = _words(_ecb_block(bits, key, zero))
	local j0
	if #iv == 12 then
		j0 = iv .. string.char(0, 0, 0, 1)
	else
		local a, b, c, d = _ghash(h1, h2, h3, h4, iv)
		a, b, c, d = _ghash(h1, h2, h3, h4, string.rep(string.char(0), 8) .. _bitlen(#iv), a, b, c, d)
		j0 = _bytes(a, b, c, d)
	end
	local y1, y2, y3, y4 = _ghash(h1, h2, h3, h4, aad or "")
	y1, y2, y3, y4 = _ghash(h1, h2, h3, h4, ct, y1, y2, y3, y4)
	y1, y2, y3, y4 = _ghash(h1, h2, h3, h4, _bitlen(#(aad or "")) .. _bitlen(#ct), y1, y2, y3, y4)
	local e1, e2, e3, e4 = _words(_ecb_block(bits, key, j0))
	return _bytes(bxor(y1, e1), bxor(y2, e2), bxor(y3, e3), bxor(y4, e4))
end

-- Does this lua-openssl take ctx:update(data, true) as AAD? Asked once: an
-- AAD-aware build returns "" for it, an older one returns ciphertext.
local _aad_flag
function M._ossl_aad_flag()
	if _aad_flag == nil then
		local ok, out = pcall(function()
			local ctx = _ossl.cipher.get("aes-128-gcm"):encrypt_new()
			ctx:ctrl(_ossl.cipher.EVP_CTRL_GCM_SET_IVLEN, 12)
			ctx:init(string.rep(string.char(0), 16), string.rep(string.char(0), 12))
			return ctx:update("probe", true)
		end)
		_aad_flag = ok and out == ""
	end
	return _aad_flag
end
M._force_soft_tag = false  -- the tests set it to run the fallback on any build

local function _ossl_gcm_encrypt(bits, key, iv, plaintext, aad)
	local C   = _ossl.cipher
	local soft = aad and #aad > 0 and (M._force_soft_tag or not M._ossl_aad_flag())
	local ctx = C.get("aes-" .. bits .. "-gcm"):encrypt_new()
	-- The TNBU IV field is 16 bytes; OpenSSL GCM defaults to a 12-byte
	-- nonce, so SET_IVLEN must precede init to accept the full IV.
	ctx:ctrl(C.EVP_CTRL_GCM_SET_IVLEN, #iv)
	ctx:init(key, iv)
	ctx:padding(false)
	if aad and #aad > 0 and not soft then ctx:update(aad, true) end  -- true = AAD
	local ct = ctx:update(plaintext) .. ctx:final()
	if soft then return ct, M._gcm_tag_soft(bits, key, iv, aad, ct) end
	return ct, ctx:ctrl(C.EVP_CTRL_GCM_GET_TAG, 16)
end

local function _ossl_gcm_decrypt(bits, key, iv, ciphertext, tag, aad)
	local C   = _ossl.cipher
	local soft = aad and #aad > 0 and (M._force_soft_tag or not M._ossl_aad_flag())
	local ctx = C.get("aes-" .. bits .. "-gcm"):decrypt_new()
	ctx:ctrl(C.EVP_CTRL_GCM_SET_IVLEN, #iv)
	ctx:init(key, iv)
	ctx:padding(false)
	if soft then
		local want = M._gcm_tag_soft(bits, key, iv, aad, ciphertext)
		local diff = 0
		local bxor, bor = _b().bxor, _b().bor
		if #tag ~= 16 then diff = 1 end
		for i = 1, 16 do
			diff = bor(diff, bxor(string.byte(want, i), string.byte(tag, i) or 0))
		end
		if diff ~= 0 then
			error("aes_gcm_decrypt: authentication tag verification failed")
		end
		return ctx:update(ciphertext)
	end
	if aad and #aad > 0 then ctx:update(aad, true) end
	local pt = ctx:update(ciphertext)
	ctx:ctrl(C.EVP_CTRL_GCM_SET_TAG, tag)
	local final = ctx:final()  -- verifies the tag; falsy on mismatch
	if not final then error("aes_gcm_decrypt: authentication tag verification failed") end
	return pt .. final
end

-- AES-128-GCM encrypt (requires luacrypto with AEAD/GCM support)
-- aad: optional binary string for authenticated additional data (the 40-byte
--      TNBU header per amd989/unifi-gateway; nil = no AAD)
-- Returns: ciphertext (binary string), auth_tag (16-byte binary string)
function M.aes_gcm_encrypt(key_hex, iv, plaintext, aad)
	local key = M.hex_to_bin(key_hex)
	if _ossl_ok then
		return _ossl_gcm_encrypt(128, key, iv, plaintext, aad)
	elseif _crypto_ok and _lcrypto.aead then
		local ctx = _lcrypto.aead("aes-128-gcm", key, iv, true)
		-- Feed AAD if the luacrypto binding exposes updateAAD (version-dependent)
		if aad and #aad > 0 and type(ctx.updateAAD) == "function" then
			ctx:updateAAD(aad)
		end
		local ct = ctx:update(plaintext)
		ct = ct .. ctx:final()
		local tag = ctx:getTag(16)
		return ct, tag
	end
	error("aes_gcm_encrypt: no GCM backend (install lua-openssl); use CBC instead")
end

-- AES-128-GCM decrypt
-- aad: optional binary string for AAD verification (must match what was used to encrypt)
-- Raises an error if authentication tag verification fails
function M.aes_gcm_decrypt(key_hex, iv, ciphertext, tag, aad)
	local key = M.hex_to_bin(key_hex)
	if _ossl_ok then
		return _ossl_gcm_decrypt(128, key, iv, ciphertext, tag, aad)
	elseif _crypto_ok and _lcrypto.aead then
		local ctx = _lcrypto.aead("aes-128-gcm", key, iv, false)
		if aad and #aad > 0 and type(ctx.updateAAD) == "function" then
			ctx:updateAAD(aad)
		end
		ctx:setTag(tag)
		local pt = ctx:update(ciphertext)
		pt = pt .. ctx:final()  -- final() verifies the tag; throws on mismatch
		return pt
	end
	error("aes_gcm_decrypt: no GCM backend (install lua-openssl)")
end

-- AES-256-GCM, for UniFi's encrypted remote syslog (remotelog.lua): a 32-byte
-- key (64 hex digits, the controller's syslog.remote.key), a 12-byte nonce and
-- the datagram header as additional data. lua-openssl only: luacrypto's AEAD
-- has no dependable AAD call, and a datagram sealed without its header as AAD
-- is one the controller's listener throws away.
-- Returns: ciphertext, 16-byte tag.
function M.aes256_gcm_encrypt(key_hex, iv, plaintext, aad)
	if not _ossl_ok then error("aes256_gcm_encrypt: needs lua-openssl") end
	local key = M.hex_to_bin(key_hex)
	if #key ~= 32 then error("aes256_gcm_encrypt: key must be 64 hex digits") end
	return _ossl_gcm_encrypt(256, key, iv, plaintext, aad)
end

-- The other direction, for the tests and for anything that wants to read a
-- datagram back. Raises when the tag does not verify.
function M.aes256_gcm_decrypt(key_hex, iv, ciphertext, tag, aad)
	if not _ossl_ok then error("aes256_gcm_decrypt: needs lua-openssl") end
	local key = M.hex_to_bin(key_hex)
	if #key ~= 32 then error("aes256_gcm_decrypt: key must be 64 hex digits") end
	return _ossl_gcm_decrypt(256, key, iv, ciphertext, tag, aad)
end

-- True when aes256_gcm_encrypt can run here: lua-openssl, and a libcrypto
-- that carries the cipher (every OpenWrt build of it does; asked, not assumed).
function M.gcm256_available()
	if not _ossl_ok then return false end
	local ok, c = pcall(_ossl.cipher.get, "aes-256-gcm")
	return ok and c ~= nil
end

-- MD5 and HMAC-MD5 of data as 16 raw bytes, for RADIUS authenticators
-- (das.lua). nil without a binding: no CLI fallback, since a secret on a
-- command line is visible to every local user.
function M.md5(data)
	if _ossl_ok then return _ossl.digest.digest("md5", data, true) end
	if _crypto_ok and _lcrypto.digest then return _lcrypto.digest("md5", data, true) end
	return nil
end

function M.hmac_md5(key, data)
	if _ossl_ok then return _ossl.hmac.hmac("md5", data, key, true) end
	if _crypto_ok and _lcrypto.hmac then return _lcrypto.hmac.digest("md5", data, key, true) end
	return nil
end

-- Returns true if GCM is supported by the available backend
function M.gcm_available()
	return (_ossl_ok and _ossl.cipher ~= nil)
		or (_crypto_ok and _lcrypto.aead ~= nil)
end

return M
