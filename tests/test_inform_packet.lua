-- Tests for openuf/inform.lua (TNBU binary packet framing).
-- Run from project root: lua tests/run_tests.lua

OPENUF_TEST_MODE = true
dofile("openuf/lib/lib.lua")	-- needed by announce (loaded by inform)

local crypto = dofile("openuf/crypto.lua")
local state  = dofile("openuf/state.lua")
local inform = dofile("openuf/inform.lua")
local cjson  = require("cjson")

-- Redirect state file to /tmp so handle_response tests don't need /etc/openuf
inform._state._state_file = "/tmp/openuf_test_inform.json"

-- Stub firewall by default so tests don't shell out to real nft/hostapd_cli;
-- individual block-sta/unblock-sta tests below override this to capture calls.
inform._firewall = {
	reconcile = function() end,
	deauth = function() end,
	hostapd_sockets = function() return "" end, deny_sync = function() return false end,
}
-- Same for the controller's L2 hardening (nft) and system settings (UCI
-- system, root's crontab); the tests that exercise them stub their own.
inform._l2guard = {reconcile = function() return 0 end,
	parse = function() return nil end, spec_from = function() return {} end}
inform._sysconf = {parse = function() return nil end, apply = function() return {} end,
	apply_cron = function() return false end}
-- And the mesh VLAN guard and ports (nft, ip link); the tests that exercise
-- them install their own.
inform._meshvlan = {record = function() return nil end, reconcile = function() return true end,
	resync = function() return true end}
-- And the guest portal (nft, a listening socket); guest tests stub their own.
inform._guestportal._exec = function() return 0 end
inform._guestportal.listen = function() return {close = function() end} end
-- The guest code asks for LuaSocket (M._socket) before it reaches the stubs
-- above. CI has it (apt's luarocks brings lua-socket); a dev machine may not,
-- and the suite must not need it: a stand-in, only where the real one is absent.
if not pcall(require, "socket") then
	inform._socket = function()
		return {gettime = os.time, select = function() return {} end, dns = {}}
	end
end

-- Deterministic IV for the TEST FILE's own crypto instance -- affects only
-- tests that call crypto.* directly (e.g. the zlib round-trip). inform's
-- packet paths use inform._crypto, a SEPARATE instance: tests that need a
-- pinned IV inside build_packet must stub inform._crypto._random_bytes
-- (see "different authkeys produce different ciphertext").
local FIXED_IV = string.rep("\0", 16)
crypto._random_bytes = function(n) return string.rep("\0", n) end

-- A device with two SSIDs on radio0 (the second one VLAN-tagged, so netifd
-- also lists its VLAN netdev) and one on radio1, as ucihelper.ap_ifnames
-- reports it.
local function bss_mock()
	return {
		ap_ifnames = function()
			return {"phy0-ap0", "phy0-ap1", "phy0-ap1.10", "phy1-ap0"}
		end,
		bss_ifname = function(n) if n == "phy0-ap1.10" then return "phy0-ap1" end return n end,
	}
end

-- Minimal state for packet building
local function sample_state(overrides)
	local st = {
		authkey    = state.DEFAULT_KEY,
		adopted    = false,
		cfgversion = "",
		inform_url = "http://10.0.0.1:8080/inform",
		mac        = "aa:bb:cc:dd:ee:ff",
		ip         = "192.168.1.100",
		hostname   = "testap",
	}
	if overrides then
		for k, v in pairs(overrides) do st[k] = v end
	end
	return st
end

-- Fresh ucihelper instance wired to an in-memory mock UCI cursor, for
-- parse -> apply_config integration tests (same mock shape as
-- test_ucihelper.lua's, including option-level delete and cursor:get).
-- Returns the ucihelper module and the backing db table.
local function new_apply_env()
	local ucihelper = dofile("openuf/ucihelper.lua")
	local db = {}
	local section_order = {}
	local cursor = {}
	function cursor:set(config, section, a, b)
		-- libuci accepts only [A-Za-z0-9_] in a section name and discards
		-- anything else without an error; a permissive mock hides that (see
		-- test_ucihelper.lua's mock for the hyphen incident).
		if not tostring(section):match("^[%w_]+$") then
			error("mock uci: invalid section name '" .. tostring(section)
				.. "' -- libuci would silently discard this", 2)
		end
		db[config] = db[config] or {}
		if not db[config][section] then
			db[config][section] = {[".name"] = section}
			section_order[config] = section_order[config] or {}
			section_order[config][#section_order[config] + 1] = section
		end
		if b == nil then db[config][section][".type"] = a
		elseif type(b) == "table" then
			-- Real libuci stringifies list elements; mirror it (see
			-- test_ucihelper.lua's mock for the rationale).
			local list = {}
			for i, v in ipairs(b) do list[i] = tostring(v) end
			db[config][section][a] = list
		else db[config][section][a] = b end
	end
	function cursor:foreach(config, stype, fn)
		for _, name in ipairs(section_order[config] or {}) do
			local s = db[config][name]
			if s and s[".type"] == stype then fn(s) end
		end
	end
	function cursor:delete(config, section, option)
		if option ~= nil then
			if db[config] and db[config][section] then
				db[config][section][option] = nil
			end
			return
		end
		if db[config] then db[config][section] = nil end
		if section_order[config] then
			for i, name in ipairs(section_order[config]) do
				if name == section then table.remove(section_order[config], i); break end
			end
		end
	end
	function cursor:get(config, section, option)
		local s = db[config] and db[config][section]
		return s and s[option]
	end
	function cursor:commit() end

	ucihelper._uci       = {cursor = function() return cursor end}
	ucihelper._popen     = function() return "" end
	ucihelper._read_file = function() return nil end
	ucihelper._run_cmd   = function() return true end
	-- The wifi-device sections a real /etc/config/wireless always has. Radio
	-- config is refused for a radio with no section (writing one would create
	-- a phantom radio no driver backs), and the controller's radio names are
	-- echoes of phynames openUF read out of UCI in the first place -- so an
	-- apply-path environment without radios is a state hardware never reaches.
	cursor:set("wireless", "radio0", "wifi-device")
	cursor:set("wireless", "radio1", "wifi-device")
	return ucihelper, db
end

-- Capture what fn() writes to stderr, restoring the real handle afterwards.
local function with_stderr(fn)
	local buf = {}
	local real = io.stderr
	io.stderr = {write = function(_, s) buf[#buf + 1] = s end}
	local ok, err = pcall(fn)
	io.stderr = real
	if not ok then error(err, 0) end
	return table.concat(buf)
end

-- Run fn with the inform loop's collaborators stubbed: build_json returns a
-- fixed payload (no sysinfo, no UCI), the state file never changes, and
-- _http_post is whatever the test installs. Every seam is restored after,
-- even when fn raises.
local STATUS_TMP = "/tmp/openuf_test_status"
local function with_tick_env(fn)
	local o_build, o_handle, o_post, o_mtime, o_uci, o_run, o_time =
		inform.build_json, inform.handle_response, inform._http_post,
		inform._state_mtime, inform._ucihelper, inform._run_cmd, inform._time
	local o_warned, o_rrm, o_status = inform._warned_400, inform._rrmscan, inform.STATUS_FILE
	local o_ann = inform._announce
	inform.build_json = function() return '{"_type":"state"}' end
	-- _tick re-reads the address through announce.get_ip; no `ip addr` here.
	inform._announce = {get_ip = function() return nil end}
	inform._state_mtime = function() return 1 end
	inform._warned_400 = false
	-- The 802.11k enrichment is on unless conf.lua says otherwise, and its
	-- tick shells out (pgrep, ubus). Not in a unit test.
	inform._rrmscan = nil
	-- The heartbeat file goes to a scratch path, never /tmp/openuf-status.
	inform.STATUS_FILE = STATUS_TMP
	os.remove(STATUS_TMP)
	local ok, err = pcall(fn)
	inform.build_json, inform.handle_response, inform._http_post,
		inform._state_mtime, inform._ucihelper, inform._run_cmd, inform._time =
		o_build, o_handle, o_post, o_mtime, o_uci, o_run, o_time
	inform._warned_400, inform._rrmscan, inform.STATUS_FILE = o_warned, o_rrm, o_status
	inform._announce = o_ann
	os.remove(STATUS_TMP)
	if not ok then error(err, 0) end
end

-- A controller response as parse_packet will accept it. The TNBU framing is
-- symmetric, so build_packet under the device's own key produces exactly the
-- bytes a controller would have sent under that key.
local function response(json, st) return inform.build_packet(json, st) end

-- ctx as run() hands it to the first _tick: last_mtime already equal to what
-- the stubbed _state_mtime returns, so no spurious reload fires.
local function fresh_ctx() return {interval = 10, backoff = 10, last_mtime = 1} end
-- tools/cfg-coverage.lua: the key-coverage sweep over a captured push. Loaded
-- as a module (its script half is gated on arg[0]), so the tests below drive
-- M.analyse/M.format directly with their own parser sets where a synthetic one
-- pins the probe design, and with openUF's real ones where the point is what
-- openUF does.
local cfgcov = dofile("tools/cfg-coverage.lua")

local function real_parsers()
	return cfgcov.parsers(inform, {
		sysconf     = inform._sysconf,
		l2guard     = inform._l2guard,
		guestportal = inform._guestportal,
		airtime     = inform._airtime,
		remotelog   = inform._remotelog,
		devlogin    = inform._devlogin,
	})
end

local MAGIC = "TNBU"

-- Parse header fields from a raw TNBU packet for assertions
local function parse_header(raw)
	local function u32(s, off)
		local b1,b2,b3,b4 = string.byte(s, off, off+3)
		return ((b1 or 0)*16777216) + ((b2 or 0)*65536) + ((b3 or 0)*256) + (b4 or 0)
	end
	local function u16(s, off)
		local hi, lo = string.byte(s, off, off+1)
		return (hi or 0)*256 + (lo or 0)
	end
	return {
		magic        = raw:sub(1, 4),
		pkt_version  = u32(raw, 5),
		mac          = raw:sub(9, 14),
		flags        = u16(raw, 15),
		iv           = raw:sub(17, 32),
		data_version = u32(raw, 33),
		payload_len  = u32(raw, 37),
		payload      = raw:sub(41),
	}
end

-- And the WAN/LAN address (ip addr flush/add, ip route, resolv.conf): a
-- setparam carrying netconf.1.ip runs netconfig.apply_static on
-- cfg.net.lan_cpueth. Unstubbed, a suite run as root in WSL flushed the
-- host's own eth0 and gave it the test's address and route (that was the
-- "WSL loses its default route" quirk). Tests that check the commands
-- install their own recorder and put this one back.
inform._netconfig._exec = function() return true end

return {
	{
		name = "inform packet: magic is TNBU",
		fn = function()
			local st = sample_state()
			local pkt = inform.build_packet('{"_type":"state"}', st)
			local h = parse_header(pkt)
			assert_eq(h.magic, MAGIC, "magic bytes")
		end
	},
	{
		name = "inform packet: packet version is 1",
		fn = function()
			local pkt = inform.build_packet('{"_type":"state"}', sample_state())
			local h = parse_header(pkt)
			assert_eq(h.pkt_version, 1, "packet version")
		end
	},
	{
		name = "inform packet: data version is 1",
		fn = function()
			local pkt = inform.build_packet('{"_type":"state"}', sample_state())
			local h = parse_header(pkt)
			assert_eq(h.data_version, 1, "data version")
		end
	},
	{
		name = "inform packet: MAC bytes match state.mac",
		fn = function()
			local st = sample_state({mac = "aa:bb:cc:dd:ee:ff"})
			local pkt = inform.build_packet('{"_type":"state"}', st)
			local h = parse_header(pkt)
			assert_eq(string.byte(h.mac, 1), 0xaa, "MAC byte 1")
			assert_eq(string.byte(h.mac, 2), 0xbb, "MAC byte 2")
			assert_eq(string.byte(h.mac, 3), 0xcc, "MAC byte 3")
			assert_eq(string.byte(h.mac, 4), 0xdd, "MAC byte 4")
			assert_eq(string.byte(h.mac, 5), 0xee, "MAC byte 5")
			assert_eq(string.byte(h.mac, 6), 0xff, "MAC byte 6")
		end
	},
	{
		name = "inform packet: CBC flag 0x01 is set",
		fn = function()
			local pkt = inform.build_packet('{"_type":"state"}', sample_state())
			local h = parse_header(pkt)
			assert_true(h.flags % 2 ~= 0, "encrypted flag set")
		end
	},
	{
		name = "inform packet: IV field is 16 bytes in packet",
		fn = function()
			local pkt = inform.build_packet('{"_type":"state"}', sample_state())
			local h = parse_header(pkt)
			assert_eq(#h.iv, 16, "IV length in packet")
		end
	},
	{
		name = "inform packet: payload length field matches actual payload bytes",
		fn = function()
			local pkt = inform.build_packet('{"_type":"state"}', sample_state())
			local h = parse_header(pkt)
			assert_eq(h.payload_len, #h.payload, "payload_len matches actual payload")
		end
	},
	{
		name = "inform packet: total packet length is header (40) + payload",
		fn = function()
			local json = '{"_type":"state"}'
			local pkt = inform.build_packet(json, sample_state())
			local h = parse_header(pkt)
			assert_eq(#pkt, 40 + h.payload_len, "total length = 40 + payload_len")
		end
	},
	{
		name = "inform packet: round-trip build + parse returns original JSON",
		fn = function()
			local json = '{"_type":"state","x":42}'
			local st = sample_state()
			local pkt = inform.build_packet(json, st)
			local recovered, _ = inform.parse_packet(pkt, st)
			-- parse_packet unpads PKCS7 exactly, so the round-trip is
			-- byte-identical -- pin it. (A substring check here would pass
			-- for any implementation returning garbage around the payload.)
			assert_eq(recovered, json, "round-trip is byte-identical")
		end
	},
	{
		name = "inform packet: parse raises error on wrong magic",
		fn = function()
			local st = sample_state()
			local pkt = inform.build_packet('{"_type":"state"}', st)
			-- Corrupt the magic
			local corrupted = "XXXX" .. pkt:sub(5)
			assert_error(function()
				inform.parse_packet(corrupted, st)
			end, "bad magic raises error")
		end
	},
	{
		name = "inform packet: parse refuses a response without the encrypted flag",
		fn = function()
			-- A plain-JSON reply would otherwise be taken as the controller's:
			-- anyone on the HTTP path could push a setparam without the key.
			local st = sample_state()
			local json = '{"_type":"setparam","inform_url":"http://192.0.2.66:8080/inform"}'
			local pkt = inform.build_packet(json, st)
			local flags = pkt:byte(15) * 256 + pkt:byte(16)
			assert_eq(flags % 2, 1, "the sender sets the encrypted bit")
			flags = flags - 1
			-- Header with the 0x01 bit cleared and the payload swapped for JSON.
			local plain = pkt:sub(1, 14) .. string.char(math.floor(flags / 256), flags % 256)
				.. pkt:sub(17, 36) .. string.char(0, 0, 0, #json) .. json
			local ok, err = pcall(inform.parse_packet, plain, st)
			assert_false(ok, "an unencrypted packet raises")
			assert_true(tostring(err):find("unencrypted", 1, true) ~= nil, "and says why")
		end
	},
	{
		name = "inform packet: parse raises error on short packet",
		fn = function()
			assert_error(function()
				inform.parse_packet("TNBU\0\0\0", sample_state())
			end, "short packet raises error")
		end
	},
	{
		name = "inform packet: parse refuses another version and a payload of the wrong size",
		fn = function()
			-- The firmware's data_decrypt checks (U7LR 6.8.2): the version,
			-- and a payload exactly as long as the header says. A longer body
			-- used to be cut to the header's length and taken.
			local st = sample_state()
			local pkt = inform.build_packet('{"_type":"noop"}', st)
			assert_eq(inform.parse_packet(pkt, st), '{"_type":"noop"}', "the packet as built parses")
			local v2 = pkt:sub(1, 4) .. string.char(0, 0, 0, 2) .. pkt:sub(9)
			local ok, err = pcall(inform.parse_packet, v2, st)
			assert_false(ok, "version 2 raises")
			assert_true(tostring(err):find("version 2", 1, true) ~= nil, "and says why: " .. tostring(err))
			ok, err = pcall(inform.parse_packet, pkt .. "x", st)
			assert_false(ok, "one byte past the header's length raises")
			assert_true(tostring(err):find("the header says", 1, true) ~= nil, "and says why: " .. tostring(err))
			ok = pcall(inform.parse_packet, pkt:sub(1, -2), st)
			assert_false(ok, "one byte short raises")
		end
	},
	{
		name = "inform packet: the answer must come in the mode the inform went out in",
		fn = function()
			-- A stand-in GCM backend (the dev box and CI have none): the tag is
			-- 16 bytes of "T", the ciphertext the plaintext.
			local real = inform._crypto
			local fake = setmetatable({
				gcm_available = function() return true end,
				aes_gcm_encrypt = function(_, _, pt) return pt, string.rep("T", 16) end,
				aes_gcm_decrypt = function(_, _, ct, tag)
					assert(tag == string.rep("T", 16), "bad tag")
					return ct
				end,
			}, {__index = real})
			inform._crypto = fake
			local ok, err = pcall(function()
				local json = '{"_type":"noop"}'
				local gst = sample_state({use_gcm = true})
				local cst = sample_state({use_gcm = false})
				local gpkt = inform.build_packet(json, gst)
				local cpkt = inform.build_packet(json, cst)
				assert_eq(inform.parse_packet(gpkt, gst), json, "GCM answer to a GCM inform")
				assert_eq(inform.parse_packet(cpkt, cst), json, "CBC answer to a CBC inform")
				local ok1, e1 = pcall(inform.parse_packet, cpkt, gst)
				assert_false(ok1, "a CBC answer while GCM is on is refused")
				assert_true(tostring(e1):find("CBC response to a GCM inform", 1, true) ~= nil, tostring(e1))
				local ok2, e2 = pcall(inform.parse_packet, gpkt, cst)
				assert_false(ok2, "a GCM answer while GCM is off is refused")
				assert_true(tostring(e2):find("GCM response to a CBC inform", 1, true) ~= nil, tostring(e2))
				-- use_aes_gcm on but no backend: the inform went out CBC, so
				-- CBC is the right answer.
				fake.gcm_available = function() return false end
				assert_eq(inform.parse_packet(cpkt, gst), json, "no backend: CBC both ways")
				fake.gcm_available = function() return true end
				-- A GCM payload shorter than its tag.
				local short = gpkt:sub(1, 36) .. string.char(0, 0, 0, 15) .. gpkt:sub(41, 55)
				local ok3, e3 = pcall(inform.parse_packet, short, gst)
				assert_false(ok3, "a GCM payload under 16 bytes raises")
				assert_true(tostring(e3):find("no room for its tag", 1, true) ~= nil, tostring(e3))
			end)
			inform._crypto = real
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a name that is not a netdev name, or not a MAC, never reaches a shell",
		fn = function()
			local orig_popen = io.popen
			local ran = {}
			io.popen = function(cmd) ran[#ran + 1] = cmd; return nil end
			local ok, err = pcall(function()
				local ufuci = {_popen = function(cmd) ran[#ran + 1] = cmd; return "" end}
				assert_false(inform._station_on("wlan0;reboot", "00:00:5e:00:53:01"), "station: bad ifname")
				assert_false(inform._station_on("wlan0", "00:00:5e:00:53:01 x"), "station: bad mac")
				assert_false(inform._force_scan(ufuci, "-h", "test"), "scan: option-like ifname")
				local r, why = inform._dfs_reset_radio({channel = "100"}, "x`id`")
				assert_nil(r, "dfs-reset: bad ifname")
				assert_eq(why, "not an interface name", "and says why")
			end)
			io.popen = orig_popen
			if not ok then error(err, 0) end
			assert_eq(#ran, 0, "no command ran: " .. table.concat(ran, " | "))
		end
	},
	{
		name = "inform packet: different authkeys produce different ciphertext",
		fn = function()
			-- The IV must be pinned via inform's OWN crypto instance
			-- (inform._crypto): the file-top _random_bytes stub lives on the
			-- test file's separate crypto dofile and never reaches
			-- build_packet. Before this seam existed, the two packets always
			-- differed merely because each got a fresh random IV -- a
			-- hardcoded key inside build_packet passed this test.
			local orig_rand = inform._crypto._random_bytes
			inform._crypto._random_bytes = function(n) return string.rep("\0", n) end
			local json = '{"_type":"state"}'
			local st1 = sample_state({authkey = state.DEFAULT_KEY})
			local st2 = sample_state({authkey = "ffffffffffffffffffffffffffffffff"})
			local ok, err = pcall(function()
				local pkt1 = inform.build_packet(json, st1)
				local pkt2 = inform.build_packet(json, st2)
				assert_eq(pkt1:sub(1, 40), pkt2:sub(1, 40),
					"identical headers (incl. the pinned IV) -- only the key can differ")
				assert_neq(pkt1:sub(41), pkt2:sub(41),
					"ciphertexts differ with different keys under an identical IV")
			end)
			inform._crypto._random_bytes = orig_rand
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: handle_response noop returns false",
		fn = function()
			local st = sample_state()
			local result = inform.handle_response('{"_type":"noop"}', st)
			assert_false(result, "noop returns false")
		end
	},
	{
		name = "inform packet: handle_response setparam updates inform_url from key=value string",
		fn = function()
			local st = sample_state()
			-- Real controller sends mgmt_cfg as newline-delimited key=value string.
			-- Use \\n so the Lua literal contains \n (JSON newline escape).
			local resp = '{"_type":"setparam","mgmt_cfg":"inform_url=http://1.2.3.4:8080/inform\\nuse_aes_gcm=false\\ncfgversion=2\\n"}'
			inform.handle_response(resp, st)
			assert_contains(st.inform_url, "1.2.3.4", "inform_url updated from inform_url")
		end
	},
	{
		name = "inform packet: setparam ignores an inform_url that is not an http(s) URL",
		fn = function()
			local st = sample_state({inform_url = "http://192.0.2.10:8080/inform"})
			local out = with_stderr(function()
				inform.handle_response('{"_type":"setparam","mgmt_cfg":"inform_url=unifi:8080\\n"}', st)
				inform.handle_response('{"_type":"setparam","mgmt_cfg":"inform_url=http://x/a b\\n"}', st)
			end)
			assert_eq(st.inform_url, "http://192.0.2.10:8080/inform", "the working URL is kept")
			assert_contains(out, "not an http(s) URL", "and the refusal is logged")
		end
	},
	{
		name = "inform packet: handle_response setparam does NOT update inform_url from mgmt_url",
		fn = function()
			-- Confirmed live against a real controller (2026-07-14): mgmt_url is
			-- the web UI deep link (https://host:8443/manage/site/default), not
			-- an inform endpoint -- conflating the two broke the device's own
			-- inform loop on the very next routine setparam cycle after adoption.
			local st = sample_state()
			local orig_url = st.inform_url
			local resp = '{"_type":"setparam","mgmt_cfg":"mgmt_url=https://1.2.3.4:8443/manage/site/default\\nuse_aes_gcm=false\\n"}'
			inform.handle_response(resp, st)
			assert_eq(st.inform_url, orig_url, "inform_url unchanged by mgmt_url")
		end
	},
	{
		name = "inform packet: handle_response setparam applies authkey and adopts when not yet adopted",
		fn = function()
			-- Real L3 adoption has no SSH step at all -- the controller delivers
			-- the new key via mgmt_cfg.authkey instead (confirmed against
			-- amd989/unifi-gateway and live testing; see PROTOCOL-VALIDATION.md).
			local st = sample_state({adopted = false})
			local resp = '{"_type":"setparam","mgmt_cfg":"mgmt_url=http://x:8080/inform\\nauthkey=deadbeefdeadbeefdeadbeefdeadbeef\\n"}'
			local result = inform.handle_response(resp, st)
			assert_eq(st.authkey, "deadbeefdeadbeefdeadbeefdeadbeef", "authkey updated from mgmt_cfg")
			assert_true(st.adopted, "adopted set to true")
			assert_true(result, "re-inform triggered immediately with the new key")
		end
	},
	{
		name = "inform packet: handle_response setparam ignores authkey once already adopted",
		fn = function()
			-- Once adopted, only SSH set-adopt may rotate the key -- matches
			-- real L2 hardware behavior and preserves the original security
			-- invariant for already-adopted devices.
			local st = sample_state({adopted = true})
			local orig_key = st.authkey
			local resp = '{"_type":"setparam","mgmt_cfg":"mgmt_url=http://x:8080/inform\\nauthkey=deadbeefdeadbeefdeadbeefdeadbeef\\n"}'
			inform.handle_response(resp, st)
			assert_eq(st.authkey, orig_key, "authkey NOT updated via setparam once adopted")
		end
	},
	{
		name = "inform packet: handle_response setparam ignores malformed authkey",
		fn = function()
			local st = sample_state({adopted = false})
			local orig_key = st.authkey
			local resp = '{"_type":"setparam","mgmt_cfg":"mgmt_url=http://x:8080/inform\\nauthkey=not-32-hex-chars\\n"}'
			inform.handle_response(resp, st)
			assert_eq(st.authkey, orig_key, "malformed authkey rejected, key unchanged")
			assert_false(st.adopted, "not marked adopted on malformed authkey")
		end
	},
	{
		name = "inform packet: handle_response setparam sets use_gcm from mgmt_cfg",
		fn = function()
			local st = sample_state()
			assert_false(st.use_gcm or false, "use_gcm starts false")
			local resp = '{"_type":"setparam","mgmt_cfg":"mgmt_url=http://x:8080/inform\\nuse_aes_gcm=true\\n"}'
			inform.handle_response(resp, st)
			assert_true(st.use_gcm, "use_gcm set to true from mgmt_cfg")
		end
	},
	{
		name = "inform packet: handle_response setparam sets st.led_enabled from mgmt_cfg",
		fn = function()
			local st = sample_state()
			local resp = '{"_type":"setparam","mgmt_cfg":"mgmt_url=http://x:8080/inform\\nled_enabled=false\\n"}'
			inform.handle_response(resp, st)
			assert_false(st.led_enabled, "led_enabled set to false from mgmt_cfg")
		end
	},
	{
		name = "inform packet: handle_response setparam led_enabled drives led.set_enabled",
		fn = function()
			local st = sample_state()
			local writes = {}
			local orig = inform._led._write_file
			inform._led._write_file = function(path, contents)
				writes[#writes + 1] = {path = path, contents = contents}
				return true
			end
			local cfg = {led = "/sys/class/leds/test"}
			local resp = '{"_type":"setparam","mgmt_cfg":"mgmt_url=http://x:8080/inform\\nled_enabled=false\\n"}'
			inform.handle_response(resp, st, cfg)
			inform._led._write_file = orig
			assert_eq(#writes, 2, "two sysfs writes")
			assert_eq(writes[2].path, "/sys/class/leds/test/brightness", "brightness path")
			assert_eq(writes[2].contents, "0", "brightness off for led_enabled=false")
		end
	},
	{
		name = "inform packet: handle_response system_cfg atf.mode drives airtime and st.atf_enabled",
		fn = function()
			-- Captured on 10.4.57 2026-09-27 with wifi_caps 0x2C claimed and
			-- the device's atf_enabled switched off over REST.
			local calls = {}
			local orig = inform._airtime.set_enabled
			inform._airtime.set_enabled = function(on) calls[#calls + 1] = on; return 2, 2 end
			local function push(st, sys_cfg)
				local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg:gsub("\n", "\\n"))
				inform.handle_response(resp, st, {net = {lan_cpueth = "eth0"}})
			end
			local ok, err = pcall(function()
				local st = sample_state()
				push(st, "mgmt.x=1\n# airtime fairness\natf.status=enabled\natf.mode=disabled\n")
				assert_eq(#calls, 1, "one airtime write")
				assert_false(calls[1], "switched off")
				assert_false(st.atf_enabled, "persisted as false, not nil")
				push(st, "atf.status=enabled\natf.mode=enabled\n")
				assert_true(calls[2], "switched back on")
				assert_true(st.atf_enabled, "persisted as true")
				-- A push without the block leaves the setting alone.
				push(st, "mgmt.x=1\n")
				assert_eq(#calls, 2, "no write without an atf block")
				assert_true(st.atf_enabled, "setting kept")
			end)
			inform._airtime.set_enabled = orig
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: startup reapplies a pushed ATF setting, never an unpushed one",
		fn = function()
			-- debugfs resets to on at reboot, and a matching cfgversion
			-- means the controller does not push again.
			local calls = {}
			local orig = inform._airtime.set_enabled
			inform._airtime.set_enabled = function(on) calls[#calls + 1] = on end
			local r_off = inform._reapply_airtime(sample_state({atf_enabled = false}))
			local r_nil = inform._reapply_airtime(sample_state())
			inform._airtime.set_enabled = orig
			assert_true(r_off, "reapplied")
			assert_eq(#calls, 1, "exactly one write")
			assert_false(calls[1], "the stored off")
			assert_false(r_nil, "never pushed: the board's default stays")
		end
	},
	{
		name = "inform packet: forgetting the controller turns airtime fairness back on",
		fn = function()
			local calls = {}
			local orig = inform._airtime.set_enabled
			inform._airtime.set_enabled = function(on) calls[#calls + 1] = on end
			inform._forget_controller()
			inform._airtime.set_enabled = orig
			assert_eq(#calls, 1, "one write")
			assert_true(calls[1], "back to mac80211's default")
		end
	},
	{
		name = "inform packet: handle_response derives band_steering_active from vap_table.no2ghz_oui and drives usteer",
		fn = function()
			local st = sample_state()
			local captured_enabled, captured_cfg
			local orig = inform._usteer.set_enabled
			inform._usteer.set_enabled = function(enabled, cfg)
				captured_enabled, captured_cfg = enabled, cfg
			end
			local applied_opts
			inform._ucihelper = {
				apply_config = function(_, _, opts) applied_opts = opts end,
			}
			local cfg = {net = {lan_cpueth = "eth0"}}
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\nwireless.1.no2ghz_oui=enabled\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg:gsub("\n", "\\n"))
			inform.handle_response(resp, st, cfg)
			inform._usteer.set_enabled = orig
			inform._ucihelper = nil
			assert_true(captured_enabled, "usteer.set_enabled(true, ...) called -- a vap has no2ghz_oui enabled")
			assert_eq(captured_cfg, cfg, "cfg passed through to usteer.set_enabled")
			assert_true(applied_opts.band_steering_active, "band_steering_active threaded through to apply_config")
		end
	},
	{
		name = "inform packet: handle_response derives band_steering_active=false when no vap has no2ghz_oui",
		fn = function()
			local st = sample_state()
			local captured_enabled
			local orig = inform._usteer.set_enabled
			inform._usteer.set_enabled = function(enabled) captured_enabled = enabled end
			local applied_opts
			inform._ucihelper = {
				apply_config = function(_, _, opts) applied_opts = opts end,
			}
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg:gsub("\n", "\\n"))
			inform.handle_response(resp, st, {net = {lan_cpueth = "eth0"}})
			inform._usteer.set_enabled = orig
			inform._ucihelper = nil
			assert_false(captured_enabled, "usteer.set_enabled(false, ...) called -- no vap has no2ghz_oui")
			assert_false(applied_opts.band_steering_active, "band_steering_active false")
		end
	},
	{
		name = "inform packet: handle_response setparam applies static IP from system_cfg",
		fn = function()
			local st = sample_state()
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			local cfg = {net = {lan_cpueth = "eth0"}}
			-- Real captured shape (PROTOCOL-VALIDATION.md): system_cfg is a
			-- flat OpenWrt-UCI-style blob, separate from mgmt_cfg. Static is
			-- signalled by the ABSENCE of dhcpc.1.* keys, not an explicit flag.
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.50\\n'
				.. 'netconf.1.netmask=255.255.255.0\\nroute.1.gateway=172.19.0.1\\n"}'
			inform.handle_response(resp, st, cfg)
			inform._netconfig._exec = orig
			assert_eq(st.ip_mode, "static", "ip_mode recorded as static")
			assert_eq(st.static_ip, "172.19.0.50", "static_ip recorded")
			assert_eq(st.static_gateway, "172.19.0.1", "static_gateway recorded")
			assert_eq(st.ip, "172.19.0.50", "st.ip synced to the new static address")
			assert_eq(#cmds, 3, "three shell commands (flush, add, route)")
			assert_contains(cmds[2], "172.19.0.50/24 dev eth0", "correct interface and address")
		end
	},
	{
		name = "inform packet: handle_response setparam applies dhcp from system_cfg",
		fn = function()
			local st = sample_state({ip_mode = "static", static_ip = "172.19.0.50"})
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			local cfg = {net = {lan_cpueth = "eth0"}}
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.2\\n'
				.. 'dhcpc.1.status=enabled\\ndhcpc.1.devname=br0\\n"}'
			inform.handle_response(resp, st, cfg)
			inform._netconfig._exec = orig
			assert_eq(st.ip_mode, "dhcp", "ip_mode recorded as dhcp")
			assert_eq(st.static_ip, nil, "static_ip cleared on dhcp")
			assert_contains(cmds[2], "udhcpc -i eth0", "udhcpc invoked on the right interface")
		end
	},
	{
		name = "inform packet: handle_response reads dhcpc.1.status=disabled as static, not DHCP",
		fn = function()
			-- The key's mere presence used to set dhcp=true regardless of its
			-- value: a dhcpc.1.status=disabled alongside netconf.1.ip would
			-- have misread a static push as DHCP and flushed the working
			-- static address. Defensive -- every capture so far carries
			-- =enabled, and a static push may simply omit the key (the test
			-- above) -- but the fix is correct under either wire shape.
			local st = sample_state()
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			local cfg = {net = {lan_cpueth = "eth0"}}
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.50\\n'
				.. 'netconf.1.netmask=255.255.255.0\\nroute.1.gateway=172.19.0.1\\n'
				.. 'dhcpc.1.status=disabled\\ndhcpc.1.devname=br0\\n"}'
			inform.handle_response(resp, st, cfg)
			inform._netconfig._exec = orig
			assert_eq(st.ip_mode, "static", "explicitly disabled dhcpc -> static path")
			assert_eq(st.static_ip, "172.19.0.50", "static address applied")
		end
	},
	{
		name = "inform packet: handle_response setparam does NOT flush dhcp on first contact",
		fn = function()
			-- A fresh device's very first system_cfg (and every steady-state
			-- reaffirmation) also carries dhcpc.1.status=enabled, but there's
			-- no prior static config to revert -- calling apply_dhcp here
			-- would needlessly (and, without a real DHCP server to grant a
			-- new lease, destructively) flush a working address. Confirmed
			-- live: this exact scenario stranded the validation container.
			local st = sample_state()  -- ip_mode starts nil, never "static"
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			local cfg = {net = {lan_cpueth = "eth0"}}
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.2\\n'
				.. 'dhcpc.1.status=enabled\\ndhcpc.1.devname=br0\\n"}'
			inform.handle_response(resp, st, cfg)
			inform._netconfig._exec = orig
			assert_eq(st.ip_mode, "dhcp", "ip_mode still recorded as dhcp")
			assert_eq(#cmds, 0, "apply_dhcp NOT called -- nothing to revert")
		end
	},
	{
		name = "inform packet: per-BSS okc, tdls_prohibit, country_beacon and the pairwise cipher",
		fn = function()
			-- Verbatim shapes from a 10.6.106 capture (lab, 2026-10-26),
			-- diffed across the wlanconf's auth_cache / tdls_prohibit /
			-- country_beacon / wpa_enc fields -- every one of them changed,
			-- so none is a decoy. auth_cache rides only the WPA-Enterprise
			-- branch of the generator, which is why the PSK vap below has
			-- none: see the vap table's comments.
			local psk = "aaa.1.ssid=net\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.1.wpa.psk=secret\naaa.1.tdls_prohibit=enabled\n"
				.. "aaa.1.country_beacon=enabled\naaa.1.wpa.1.pairwise=GCMP\n"
				.. "wireless.1.ssid=net\nwireless.1.parent=radio0\n"
			local rt, vt = inform._parse_wifi_system_cfg(psk)
			assert_nil(vt[1].okc, "no auth_cache on a PSK WLAN -> nil, not false")
			assert_not_nil(rt, "radio_table comes back too")
			assert_true(vt[1].tdls_prohibit, "tdls_prohibit=enabled")
			assert_true(vt[1].country_beacon, "country_beacon=enabled")
			assert_eq(vt[1].pairwise, "gcmp", "GCMP -> the encryption suffix token")

			local off = psk:gsub("=enabled", "=disabled")
				:gsub("pairwise=GCMP", "pairwise=CCMP")
			rt, vt = inform._parse_wifi_system_cfg(off)
			assert_false(vt[1].tdls_prohibit, "tdls_prohibit=disabled")
			assert_false(vt[1].country_beacon, "country_beacon=disabled")
			assert_nil(vt[1].pairwise,
				"CCMP is OpenWrt's own default -- no suffix is written for it")

			-- The other three values the generator's enum can reach. GCMP-256
			-- is refused by the controller's validator today and mapped only
			-- because the enum carries it; "TKIP CCMP" (a WPA1 WLAN) is
			-- declined outright.
			for wire, token in pairs({["CCMP-256"] = "ccmp256",
					["GCMP-256"] = "gcmp256"}) do
				rt, vt = inform._parse_wifi_system_cfg(
					(psk:gsub("pairwise=GCMP", "pairwise=" .. wire)))
				assert_eq(vt[1].pairwise, token, wire .. " -> " .. token)
			end
			for _, wire in ipairs({"TKIP CCMP", "TKIP", "", "AES"}) do
				rt, vt = inform._parse_wifi_system_cfg(
					(psk:gsub("pairwise=GCMP", "pairwise=" .. wire)))
				assert_nil(vt[1].pairwise, "declined on the wire: " .. wire)
			end
		end
	},
	{
		name = "inform packet: a '=' in a passphrase or SSID stays in the value",
		fn = function()
			-- A line splits at its FIRST '='. A greedy key pattern split at
			-- the last one: the passphrase lost its head (key "wpa.psk=pass"),
			-- and an SSID with '=' left wireless.<n>.ssid unset so no WLAN
			-- was built at all.
			local cfg = "aaa.1.ssid=a=b\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.1.wpa.psk=pass=word==\n"
				.. "wireless.1.ssid=a=b\nwireless.1.parent=radio0\n"
			local _, vt = inform._parse_wifi_system_cfg(cfg)
			assert_not_nil(vt[1], "the WLAN with '=' in its SSID is built")
			assert_eq(vt[1].ssid, "a=b", "SSID keeps its '='")
			assert_eq(vt[1].x_passphrase, "pass=word==", "passphrase keeps every '='")
		end
	},
	{
		name = "inform packet: auth_cache rides the WPA-Enterprise branch and becomes okc",
		fn = function()
			-- The one WLAN kind the controller sends auth_cache on, captured
			-- 2026-10-26: default enabled, and it flips with the field.
			local eap = "aaa.1.ssid=corp\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-EAP\n"
				.. "aaa.1.auth_cache=enabled\naaa.1.tdls_prohibit=disabled\n"
				.. "aaa.1.radius.auth.1.ip=192.0.2.10\n"
				.. "aaa.1.radius.auth.1.port=1812\n"
				.. "aaa.1.radius.auth.1.secret=shh\n"
				.. "wireless.1.ssid=corp\nwireless.1.parent=radio0\n"
			local rt, vt = inform._parse_wifi_system_cfg(eap)
			assert_eq(vt[1].security, "wpa2-enterprise", "the EAP branch")
			assert_true(vt[1].okc, "auth_cache=enabled -> okc on")
			rt, vt = inform._parse_wifi_system_cfg(
				(eap:gsub("auth_cache=enabled", "auth_cache=disabled")))
			assert_false(vt[1].okc, "auth_cache=disabled -> okc off, not nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg reads Roaming Assistant (btm_disassoc) per vap",
		fn = function()
			-- Wire format from the decompiled 10.6.101 generator: status is the
			-- builder's enabled/disabled boolean, threshold a plain dBm string,
			-- only on 5/6 GHz vaps; absent means off.
			local sys_cfg = "aaa.1.ssid=net\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "wireless.1.ssid=net\nwireless.1.parent=radio0\n"
				.. "aaa.2.ssid=net\naaa.2.wpa=2\naaa.2.wpa.key.1.mgmt=WPA-PSK\n"
				.. "wireless.2.ssid=net\nwireless.2.parent=radio1\n"
				.. "wireless.2.btm_disassoc.status=enabled\nwireless.2.btm_disassoc.threshold=-72\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_false(vap_table[1].roam_assist_enabled, "absent -> off")
			assert_nil(vap_table[1].roam_assist_rssi, "no threshold where off")
			assert_true(vap_table[2].roam_assist_enabled, "enabled")
			assert_eq(vap_table[2].roam_assist_rssi, -72, "threshold in dBm")
		end
	},
	{
		name = "inform packet: handle_response runs usteer and forces 802.11k/v for Roaming Assistant",
		fn = function()
			local st = sample_state()
			local args
			local orig = inform._usteer.set_enabled
			inform._usteer.set_enabled = function(...) args = {...} end
			local applied_opts
			inform._ucihelper = {
				apply_config = function(_, _, opts) applied_opts = opts end,
			}
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio1\n"
				.. "wireless.1.btm_disassoc.status=enabled\nwireless.1.btm_disassoc.threshold=-75\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg:gsub("\n", "\\n"))
			inform.handle_response(resp, st, {net = {lan_cpueth = "eth0"}})
			inform._usteer.set_enabled = orig
			inform._ucihelper = nil
			assert_false(args[1], "band steering itself stays off")
			assert_true(args[3], "usteer told Roaming Assistant is on")
			assert_true(applied_opts.roam_assist_active, "roam_assist_active threaded to apply_config")
			assert_false(applied_opts.band_steering_active, "band_steering_active untouched")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg reads per-radio and per-VAP disable",
		fn = function()
			-- CONFIRMED live 2026-07-19: Radios -> Transmit Power -> Disabled
			-- moves radio.<n>.status enabled->disabled together with
			-- txpower_mode and every wireless.<n>.status on that radio.
			local sys_cfg = "radio.1.phyname=radio0\nradio.1.status=disabled\n"
				.. "radio.1.txpower_mode=disabled\n"
				.. "radio.2.phyname=radio1\nradio.2.status=enabled\n"
				.. "aaa.1.ssid=net\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "wireless.1.ssid=net\nwireless.1.parent=radio0\nwireless.1.status=disabled\n"
				.. "aaa.2.ssid=net\naaa.2.wpa=2\naaa.2.wpa.key.1.mgmt=WPA-PSK\n"
				.. "wireless.2.ssid=net\nwireless.2.parent=radio1\nwireless.2.status=enabled\n"
			local radio_table, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_true(radio_table[1].disabled, "2.4 GHz radio disabled")
			assert_false(radio_table[2].disabled, "5 GHz radio explicitly enabled")
			assert_true(vap_table[1].disabled, "the disabled radio's VAP goes down with it")
			assert_false(vap_table[2].disabled, "the other radio's VAP stays up")
		end
	},
	{
		name = "inform packet: the site's regdomain reaches the radio as an alpha-2 country",
		fn = function()
			-- Exact shape from a real controller (UniFi Network 10.4.57, site
			-- set to Czechia): the code is ISO 3166-1 NUMERIC and is sent both
			-- unindexed and per radio, while UCI's `country` wants alpha-2.
			local radio_table = inform._parse_wifi_system_cfg(
				"radio.status=enabled\nradio.countrycode=203\n"
				.. "radio.1.phyname=radio0\nradio.1.countrycode=203\n"
				.. "radio.2.phyname=radio1\nradio.2.countrycode=203\n")
			assert_eq(radio_table[1].country, "CZ", "203 -> CZ on radio0")
			assert_eq(radio_table[2].country, "CZ", "203 -> CZ on radio1")
		end
	},
	{
		name = "inform packet: the site's auto-channel DFS switch and channel blacklist reach the radio",
		fn = function()
			-- Verbatim shape from 10.6.106 once wifi_caps2 0x10 is claimed:
			-- acsdfs only on the 5 GHz radio, blklst only while that radio is
			-- on Auto, and the 2.4 GHz blacklist is the default site's
			-- "conservative" preset (everything but 1/6/11).
			local radio_table = inform._parse_wifi_system_cfg(
				"radio.status=enabled\n"
				.. "radio.1.phyname=radio0\nradio.1.channel=auto\n"
				.. "radio.1.blklst=12,2,13,3,14,4,5,7,8,9,10\n"
				.. "radio.2.phyname=radio1\nradio.2.channel=auto\n"
				.. "radio.2.acsdfs=disabled\n")
			assert_nil(radio_table[1].acs_exclude_dfs,
				"2.4 GHz never carries acsdfs -- nil, not false")
			-- Verbatim wire order: the controller builds the list from a Java
			-- Set, so it arrives unsorted. The channels are kept as sent;
			-- rf_config walks the band's own ascending channel list, so the
			-- chanlist it writes is ordered whatever order this arrives in.
			assert_eq(table.concat(radio_table[1].acs_blacklist, ","),
				"12,2,13,3,14,4,5,7,8,9,10", "every blacklisted channel, as sent")
			assert_eq(radio_table[2].acs_exclude_dfs, true, "DFS excluded from ACS")
			assert_nil(radio_table[2].acs_blacklist, "no blacklist on this band")
			-- enabled is an explicit false, so it can undo an earlier disable.
			local on = inform._parse_wifi_system_cfg(
				"radio.1.phyname=radio0\nradio.1.acsdfs=enabled\n")
			assert_eq(on[1].acs_exclude_dfs, false, "DFS allowed -> explicit false")
			-- Absent keys leave UCI alone; the teardown of a chanlist openUF
			-- wrote earlier happens in rf_config, off its own stamp.
			local none = inform._parse_wifi_system_cfg("radio.1.phyname=radio0\n")
			assert_nil(none[1].acs_exclude_dfs, "no acsdfs -> nil")
			assert_nil(none[1].acs_blacklist, "no blklst -> nil")
			-- A blklst with nothing parseable in it is not an empty blacklist.
			local junk = inform._parse_wifi_system_cfg(
				"radio.1.phyname=radio0\nradio.1.blklst=\n")
			assert_nil(junk[1].acs_blacklist, "empty blklst -> nil")
		end
	},
	{
		name = "inform packet: the unindexed countrycode is used when radios carry none",
		fn = function()
			local radio_table = inform._parse_wifi_system_cfg(
				"radio.countrycode=840\nradio.1.phyname=radio0\n")
			assert_eq(radio_table[1].country, "US", "global regdomain applied")
		end
	},
	{
		name = "inform packet: an unmapped country code leaves the regdomain alone",
		fn = function()
			-- Better an unchanged regdomain than a guessed one: writing the
			-- wrong domain changes which channels and power levels the radio
			-- will legally use.
			local radio_table = inform._parse_wifi_system_cfg(
				"radio.1.phyname=radio0\nradio.1.countrycode=999\n")
			assert_nil(radio_table[1].country, "unknown numeric -> no country written")
			local none = inform._parse_wifi_system_cfg("radio.1.phyname=radio0\n")
			assert_nil(none[1].country, "no countrycode at all -> nil")
		end
	},
	{
		name = "inform packet: radio/VAP disable is nil when the wire omits status",
		fn = function()
			-- Tri-state on purpose: a blob that never carries the key must not
			-- re-enable a radio or SSID the user disabled by hand in
			-- /etc/config/wireless. Only an explicit value writes.
			local radio_table, vap_table = inform._parse_wifi_system_cfg(
				"radio.1.phyname=radio0\n"
				.. "aaa.1.ssid=net\nwireless.1.ssid=net\nwireless.1.parent=radio0\n")
			assert_nil(radio_table[1].disabled, "absent radio status leaves UCI alone")
			assert_nil(vap_table[1].disabled, "absent vap status leaves UCI alone")
		end
	},
	{
		name = "inform packet: the radio-less blob's unindexed radio.status disables nothing",
		fn = function()
			-- The "# no wlan provisioned as no radio found" blob carries a bare
			-- radio.status=disabled with no phyname anywhere. Reading that as a
			-- per-radio signal would take every radio on the device down.
			--
			-- This is a regression pin, not a live guard: the tokenizer's
			-- ^(radio)%.(%d+)%.(.+)= shape cannot match a two-component key at
			-- all, so the protection is structural. Kept so that loosening the
			-- pattern later fails here rather than in the field.
			local radio_table = inform._parse_wifi_system_cfg(
				"# no wlan provisioned as no radio found\nradio.status=disabled\n"
				.. "radio.1.phyname=radio0\nradio.1.channel=6\n")
			assert_eq(#radio_table, 1, "the real radio is still parsed")
			assert_nil(radio_table[1].disabled, "unindexed radio.status is not a per-radio signal")
		end
	},
	{
		name = "inform packet: _parse_switch_system_cfg treats the gated-off baseline as disabled",
		fn = function()
			-- B0, verbatim from the live capture 2026-07-19. The port entries
			-- are ALWAYS present -- one per the controller's model-registry
			-- port count -- so the block's presence must never be read as
			-- "enabled". Same trap as bcfilt/macacl/qos.vap.
			local sw = inform._parse_switch_system_cfg(
				"switch.dot1x.status=disabled\nswitch.jumboframes=disabled\n"
				.. "switch.port.1.name=PoE Out + Data\nswitch.port.1.opmode=switch\n"
				.. "switch.port.2.name=Data\nswitch.port.2.opmode=switch\n"
				.. "switch.status=disabled\nswitch.vlan.status=disabled\n")
			assert_not_nil(sw, "block was present")
			assert_false(sw.enabled, "gated off -- presence is not the discriminator")
			assert_nil(next(sw.ports), "inventory-only ports carry no override")
		end
	},
	{
		name = "inform packet: _parse_switch_system_cfg returns nil when no switch block is sent",
		fn = function()
			assert_nil(inform._parse_switch_system_cfg("radio.1.phyname=radio0\n"),
				"absent block is distinct from a gated-off one")
		end
	},
	{
		name = "inform packet: _parse_switch_system_cfg extracts the per-port VLAN override",
		fn = function()
			-- C2/C3, verbatim from the live capture: port 2 native VLAN 20,
			-- VLAN 1 excluded from it. Slot numbers (vlan.1/vlan.2) are NOT
			-- VLAN ids -- vlan.2 is VLAN 20 -- so the resolution through .id
			-- is load-bearing.
			local sw = inform._parse_switch_system_cfg(
				"switch.status=enabled\nswitch.vlan.status=enabled\n"
				.. "switch.port.1.name=PoE Out + Data\nswitch.port.1.opmode=switch\n"
				.. "switch.port.2.name=Data\nswitch.port.2.opmode=switch\n"
				.. "switch.port.2.pvid=20\n"
				.. "switch.vlan.1.id=1\nswitch.vlan.1.mode=untagged\nswitch.vlan.1.status=enabled\n"
				.. "switch.vlan.1.port.2.mode=exclude\n"
				.. "switch.vlan.2.id=20\nswitch.vlan.2.mode=tagged\nswitch.vlan.2.status=enabled\n"
				.. "switch.vlan.2.port.2.mode=untagged\n")
			assert_true(sw.enabled, "both gates enabled")
			assert_eq(sw.ports[2].pvid, 20, "native VLAN read off the port")
			assert_eq(sw.ports[2].vlans[20], "untagged", "membership keyed by VLAN id, not slot")
			assert_eq(sw.ports[2].vlans[1], "exclude", "Block All maps to exclude")
			assert_nil(sw.ports[1], "untouched port carries no override")
			assert_true(sw.vlans[20].enabled, "VLAN 20 resolved from slot 2")
			assert_eq(sw.vlans[1].mode, "untagged", "VLAN 1 device-wide default")
		end
	},
	{
		name = "inform packet: _parse_switch_system_cfg reads teardown as the absence of port keys",
		fn = function()
			-- C4: reverting a port drops its three keys entirely and the blob
			-- returns byte-identical to the gate-on baseline. Teardown is
			-- therefore expressible -- absence means default.
			local sw = inform._parse_switch_system_cfg(
				"switch.status=enabled\nswitch.vlan.status=enabled\n"
				.. "switch.port.2.name=Data\nswitch.port.2.opmode=switch\n"
				.. "switch.vlan.1.id=1\nswitch.vlan.1.mode=untagged\nswitch.vlan.1.status=enabled\n"
				.. "switch.vlan.2.id=20\nswitch.vlan.2.mode=tagged\nswitch.vlan.2.status=enabled\n")
			assert_true(sw.enabled, "feature still on")
			assert_nil(next(sw.ports), "no port overrides remain")
		end
	},
	{
		name = "inform packet: minrssi survives the triple rename (wire -> UCI -> readback -> dBm)",
		fn = function()
			-- The value crosses three renames no per-side test covers as one
			-- chain: parse emits radio_table[].min_rssi (raw wire units),
			-- apply_config writes UCI minrssi_rssi, get_radio_table reads it
			-- back as min_rssi_raw, and build_json converts it to the
			-- outbound min_rssi dBm with the live noise floor. A rename on
			-- any hop keeps every per-side test green while the feature dies
			-- silently -- this drives one value through all four.
			local ucihelper, db = new_apply_env()
			-- The wifi-device section exists on any real device (board
			-- config); rf_config only sets options and the mock's foreach
			-- filters on .type, so pre-create it here.
			ucihelper._uci.cursor():set("wireless", "radio0", "wifi-device")
			local rt, vt = inform._parse_wifi_system_cfg(
				"radio.1.phyname=radio0\nradio.1.channel=6\n"
				.. "stamgr.1.status=true\nstamgr.1.radio=ng\n"
				.. "stamgr.1.minrssi.status=true\nstamgr.1.minrssi.rssi=15\n")
			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			assert_eq(db.wireless.radio0.minrssi_rssi, "15", "wire raw value landed in UCI")

			ucihelper._popen = function(cmd)
				if cmd:find("network.wireless", 1, true) then
					return '{"radio0":{"interfaces":[{"ifname":"wlan0"}]}}'
				end
				return ""
			end
			local orig_uci   = inform._ucihelper
			local orig_stats = inform._sysinfo.radio_stats
			local orig_run   = inform._sysinfo._run_cmd
			local orig_read  = inform._sysinfo._read_file
			inform._ucihelper = ucihelper
			inform._sysinfo._run_cmd = function() return "" end
			inform._sysinfo._read_file = function() return "" end
			local ok, err = pcall(function()
				-- Driven with three different noise floors, because the
				-- conversion must NOT depend on one. The wire encoding is a
				-- fixed raw = dbm + 95 (the controller never learns a radio's
				-- noise floor, so it has nothing else to encode with), and
				-- adding live noise instead made the same setting mean -75 on
				-- an mt76 radio and -92 on an ath9k one.
				for _, noise in ipairs({-90, -107, -95}) do
					inform._sysinfo.radio_stats = function()
						return {{freq = 2437, noise = noise, in_use = true,
							channel_time = 100, channel_time_busy = 10}}
					end
					local d = require("cjson").decode(inform.build_json(sample_state(), nil, nil))
					assert_true(d.radio_table[1].min_rssi_enabled, "enabled flag survived the chain")
					assert_eq(d.radio_table[1].min_rssi, -80,
						"15 raw -> -80 dBm whatever the noise floor reads (" .. noise .. ")")
				end
			end)
			inform._ucihelper = orig_uci
			inform._sysinfo.radio_stats = orig_stats
			inform._sysinfo._run_cmd = orig_run
			inform._sysinfo._read_file = orig_read
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: use_aes_gcm is tri-state -- absent leaves st.use_gcm alone, false clears",
		fn = function()
			-- Every wifi field got tri-state coverage; this mgmt_cfg one
			-- never did. Absent must not clobber a previously negotiated GCM
			-- mode; an explicit false must clear it.
			local st = sample_state({use_gcm = true, adopted = true})
			inform.handle_response(
				'{"_type":"setparam","mgmt_cfg":"cfgversion=9\\n"}', st)
			assert_true(st.use_gcm, "absent key leaves the negotiated mode alone")
			inform.handle_response(
				'{"_type":"setparam","mgmt_cfg":"use_aes_gcm=false\\n"}', st)
			assert_false(st.use_gcm, "explicit false clears it")
		end
	},
	{
		name = "inform packet: handle_response restores stock switch VLANs on an explicit Port VLAN disable",
		fn = function()
			-- Unticking the device-level "Port VLAN" box keeps the switch.*
			-- block on the wire with both gates at =disabled (the live-captured
			-- baseline shape). That must route to switchvlan.restore(st) --
			-- before the fix apply() just early-returned and the openuf_swvlan*
			-- sections plus the mutated stock port strings survived forever.
			local st = sample_state()
			local calls = {}
			local orig = inform._switchvlan
			inform._switchvlan = {
				apply   = function() calls[#calls + 1] = "apply" end,
				restore = function(got_st) calls[#calls + 1] = "restore"
					assert_eq(got_st, st, "restore gets the state ledger") end,
			}
			local sys_cfg = "switch.status=disabled\nswitch.vlan.status=disabled\n"
				.. "switch.port.1.name=Data\nswitch.port.1.opmode=switch\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg:gsub("\n", "\\n"))
			inform.handle_response(resp, st, nil)
			inform._switchvlan = orig
			assert_eq(table.concat(calls, ","), "restore", "restore called, apply not")
		end
	},
	{
		name = "inform packet: handle_response leaves the switch alone when no switch block is sent",
		fn = function()
			-- Absent block (older controller, partial push) is tri-state
			-- "no opinion": apply(nil, ...) -- itself a no-op -- and never
			-- restore, which would tear down state the push said nothing about.
			local st = sample_state()
			local calls = {}
			local orig = inform._switchvlan
			inform._switchvlan = {
				apply   = function(sw) calls[#calls + 1] = "apply"
					assert_nil(sw, "no switch keys -> parsed nil") end,
				restore = function() calls[#calls + 1] = "restore" end,
			}
			local resp = '{"_type":"setparam","system_cfg":"aaa.1.ssid=x\\nwireless.1.ssid=x\\nwireless.1.parent=radio0\\n"}'
			inform.handle_response(resp, st, nil)
			inform._switchvlan = orig
			assert_eq(table.concat(calls, ","), "apply", "apply called with nil, restore never")
		end
	},
	{
		name = "inform packet: a DSA push works out the switch block and uplink socket once",
		fn = function()
			-- Both the port-VLAN set handed to the WiFi pass and the switch
			-- pass after it need the parsed switch.* block and the socket the
			-- uplink cable is in. Each consumer used to work both out again,
			-- and the uplink is a `bridge fdb` dump.
			local st = sample_state()
			local si, sv = inform._sysinfo, inform._switchvlan
			local orig_parse = inform._parse_switch_system_cfg
			local orig_bo, orig_up = si.lan_bridge, si.uplink_bridge_port
			local parses, fdb_dumps, seen = 0, 0, {}
			inform._parse_switch_system_cfg = function(raw)
				parses = parses + 1
				return orig_parse(raw)
			end
			si.lan_bridge = function() return "br-lan" end
			si.uplink_bridge_port = function(br)
				fdb_dumps = fdb_dumps + 1
				assert_eq(br, "br-lan", "asked of the LAN bridge")
				return "wan"
			end
			inform._switchvlan = {
				dsa_members = function(sw, _, up) seen.members = {sw = sw, up = up}; return {} end,
				apply = function(sw, _, _, _, phys, ifname)
					seen.apply = {sw = sw, phys = phys, ifname = ifname}
				end,
				restore = function() seen.restore = true end,
			}
			local sys_cfg = "switch.status=enabled\nswitch.vlan.status=enabled\n"
				.. "switch.port.2.name=Data\nswitch.port.2.opmode=switch\n"
				.. "switch.port.2.pvid=20\n"
				.. "switch.vlan.1.id=1\nswitch.vlan.1.mode=untagged\nswitch.vlan.1.status=enabled\n"
				.. "switch.vlan.2.id=20\nswitch.vlan.2.mode=tagged\nswitch.vlan.2.status=enabled\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg:gsub("\n", "\\n"))
			local ok, err = pcall(inform.handle_response, resp, st, nil)
			inform._parse_switch_system_cfg = orig_parse
			si.lan_bridge, si.uplink_bridge_port = orig_bo, orig_up
			inform._switchvlan = sv
			if not ok then error(err, 0) end
			assert_eq(parses, 1, "switch.* parsed once")
			assert_eq(fdb_dumps, 1, "uplink socket looked up once")
			assert_not_nil(seen.members, "the port-VLAN set was asked for")
			assert_not_nil(seen.apply, "and the switch pass ran")
			assert_eq(seen.members.up, "wan", "port-VLAN set gets the uplink")
			assert_eq(seen.apply.ifname, "wan", "switch pass gets the same uplink")
			assert_nil(seen.apply.phys, "no swconfig ARL lookup on DSA")
			assert_true(seen.apply.sw ~= nil and seen.apply.sw == seen.members.sw,
				"both get the same parsed switch block")
			assert_true(seen.apply.sw.enabled, "and it is the enabled one that was pushed")
		end
	},
	{
		name = "inform packet: a tagged SSID's VLAN reaches switchvlan as a trunk request",
		fn = function()
			-- The switch drops frames for a VID it has no entry for, so a
			-- VLAN-tagged SSID needs a trunk even with the controller's
			-- per-port VLAN feature switched off entirely. Confirmed live:
			-- bridge correct, VAP up, 100% packet loss to the VLAN's gateway
			-- until the trunk existed.
			--
			-- This also pins the scope bug it was written for: vap_table used
			-- to be local to the wifi branch, so the switch pass read nil and
			-- silently trunked nothing while every test still passed.
			local st = sample_state()
			local got
			local orig = inform._switchvlan
			inform._switchvlan = {
				apply   = function(_, _, _, vlans) got = vlans end,
				restore = function() end,
			}
			local sys_cfg = "aaa.1.ssid=Home IoT\naaa.1.wpa=2\n"
				.. "aaa.1.wpa.key.1.mgmt=WPA-PSK\naaa.1.br.devname=br0.20\n"
				.. "wireless.1.ssid=Home IoT\nwireless.1.parent=radio1\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}')
				:format(sys_cfg:gsub("\n", "\\n"))
			inform.handle_response(resp, st, nil)
			inform._switchvlan = orig
			assert_true(got ~= nil, "switchvlan is handed a vlan list")
			assert_eq(#got, 1, "one tagged SSID -> one VLAN to trunk")
			assert_eq(got[1], 20, "the VLAN off aaa.<n>.br.devname=br0.20")
		end
	},
	{
		name = "inform packet: private pre-shared key VLANs reach switchvlan as trunk requests",
		fn = function()
			-- A key's client is tagged onto its VLAN at the AP, so that VLAN
			-- needs the same trunk a tagged SSID does.
			local st = sample_state()
			local got
			local orig, orig_uci = inform._switchvlan, inform._ucihelper
			inform._switchvlan = {
				apply   = function(_, _, _, vlans) got = vlans end,
				restore = function() end,
			}
			inform._ucihelper = {vap_vlan_ids = dofile("openuf/ucihelper.lua").vap_vlan_ids}
			local sys_cfg = "aaa.1.ssid=keys\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.1.br.devname=br0.20\naaa.1.wpa.psk_file.status=enabled\n"
				.. "aaa.1.wpa.psk_file.1.psk=keydefault1\n"
				.. "aaa.1.wpa.psk_file.2.psk=keyvlan30a\naaa.1.wpa.psk_file.2.vlanid=30\n"
				.. "aaa.1.wpa.psk_file.3.psk=keyvlan20a\naaa.1.wpa.psk_file.3.vlanid=20\n"
				.. "wireless.1.ssid=keys\nwireless.1.parent=radio1\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}')
				:format(sys_cfg:gsub("\n", "\\n"))
			local ok, err = pcall(inform.handle_response, resp, st, nil)
			inform._switchvlan, inform._ucihelper = orig, orig_uci
			if not ok then error(err, 0) end
			assert_eq(table.concat(got or {}, ","), "20,30",
				"the WLAN's own VLAN once, plus the other key's")
		end
	},
	{
		name = "inform packet: an untagged-only push asks for no trunk",
		fn = function()
			local st = sample_state()
			local got
			local orig = inform._switchvlan
			inform._switchvlan = {
				apply   = function(_, _, _, vlans) got = vlans end,
				restore = function() end,
			}
			local sys_cfg = "aaa.1.ssid=Home LAN\naaa.1.br.devname=br0\n"
				.. "wireless.1.ssid=Home LAN\nwireless.1.parent=radio1\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}')
				:format(sys_cfg:gsub("\n", "\\n"))
			inform.handle_response(resp, st, nil)
			inform._switchvlan = orig
			assert_eq(#(got or {}), 0, "br0 with no suffix -> nothing to trunk")
		end
	},
	{
		name = "inform packet: _report_dropped_keys summarizes unrecognized keys by prefix",
		fn = function()
			-- The feedback loop that macacl.*/qos.vap.* needed: no tokenizer
			-- here has an else branch, so a whole feature can sit in every
			-- capture unnoticed. Indices collapse to <n> so a multi-VAP blob
			-- reports one line per key SHAPE, not one per instance.
			local out = with_stderr(function()
				inform._debug_dropped_keys = true
				inform._report_dropped_keys("system_cfg",
					"aaa.1.ssid=known\nswitch.port.1.name=Port 1\nswitch.port.2.name=Port 2\n"
					.. "switch.status=enabled\n",
					{"^aaa%.%d+%."})
			end)
			assert_contains(out, "3 dropped key(s)", "counts every dropped key")
			assert_contains(out, "switch.port.<n>.name x2", "indices collapsed, instances counted")
			assert_contains(out, "switch.status x1", "non-indexed key reported as-is")
			assert_nil(out:find("aaa", 1, true), "recognized keys are not reported")
		end
	},
	{
		name = "inform packet: _report_dropped_keys never emits values",
		fn = function()
			-- These blobs carry aaa.<n>.wpa.psk and mgmt_cfg's authkey, and
			-- this goes to the log. Prefixes and counts only.
			local out = with_stderr(function()
				inform._debug_dropped_keys = true
				inform._report_dropped_keys("mgmt_cfg",
					"authkey=ccc32a3bbe40157773294de8ed683627\nsecret.thing=hunter2\n",
					{})
			end)
			assert_contains(out, "authkey x1", "key name reported")
			assert_nil(out:find("ccc32a3b", 1, true), "authkey value never logged")
			assert_nil(out:find("hunter2", 1, true), "no value of any key is logged")
		end
	},
	{
		name = "inform packet: _report_dropped_keys is silent when off, clean, or comment-only",
		fn = function()
			local out = with_stderr(function()
				inform._debug_dropped_keys = false
				inform._report_dropped_keys("system_cfg", "switch.status=enabled\n", {})
			end)
			assert_eq(out, "", "silent when the debug gate is off")

			out = with_stderr(function()
				inform._debug_dropped_keys = true
				inform._report_dropped_keys("system_cfg", "aaa.1.ssid=x\n", {"^aaa%.%d+%."})
			end)
			assert_eq(out, "", "silent when every key is recognized")

			out = with_stderr(function()
				inform._debug_dropped_keys = true
				-- A radio-less blob carries this literal comment.
				inform._report_dropped_keys("system_cfg",
					"# no wlan provisioned as no radio found\n\n", {})
			end)
			assert_eq(out, "", "comments and blank lines are not keys")

			inform._debug_dropped_keys = false  -- don't leak the gate into later tests
		end
	},
	{
		name = "inform packet: handle_response reports dropped keys only with the debug gate on",
		fn = function()
			-- End-to-end through the real RECOGNIZED_* lists. qos.if.* is a
			-- genuine never-consumed block (the interface inventory that
			-- accompanies qos.vap.*), so it is the honest probe.
			local sys_cfg = "netconf.1.ip=172.19.0.50\\nqos.if.1.devname=eth0\\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg)

			-- The blob's netconf key reaches the real static-IP apply path
			-- (cfg.net is present), whose default _exec is os.execute -- left
			-- unstubbed this test ran real `ip addr` commands on the host.
			local orig_exec = inform._netconfig._exec
			inform._netconfig._exec = function() return true end

			local out = with_stderr(function()
				inform.handle_response(resp, sample_state(), {net = {lan_cpueth = "eth0"}})
			end)
			assert_eq(out, "", "silent without cfg.config.debug_dump_file")

			out = with_stderr(function()
				inform.handle_response(resp, sample_state(), {
					net = {lan_cpueth = "eth0"},
					config = {debug_dump_file = "/dev/null"},
				})
			end)
			inform._netconfig._exec = orig_exec
			assert_contains(out, "system_cfg:", "reports against the real recognized list")
			assert_contains(out, "qos.if.<n>.devname", "surfaces a block openUF drops")
			assert_nil(out:find("netconf", 1, true), "a consumed key is not reported")

			inform._debug_dropped_keys = false
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg skips a WPA-Enterprise WLAN with no RADIUS server",
		fn = function()
			-- An Enterprise WLAN carries mgmt=WPA-EAP and NO wpa.psk. Without
			-- the aaa.<n>.radius.auth.* block there is nothing to authenticate
			-- against, and falling through would match neither the SAE nor the
			-- PSK branch and land on security="wpa2", producing a psk2 section
			-- with a nil key -- a VAP hostapd refuses to bring up, silently.
			-- The only honest outcome is to drop the WLAN and say so.
			local sys_cfg = "aaa.1.ssid=corp\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-EAP\n"
				.. "wireless.1.ssid=corp\nwireless.1.parent=radio0\n"
				.. "aaa.2.ssid=guest\naaa.2.wpa=2\naaa.2.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.2.wpa.psk=secret123\n"
				.. "wireless.2.ssid=guest\nwireless.2.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(#vap_table, 1, "only the PSK WLAN survives")
			assert_eq(vap_table[1].ssid, "guest", "the Enterprise WLAN was dropped, not mis-provisioned")
			assert_eq(vap_table[1].security, "wpa2", "the PSK WLAN is unaffected")
		end
	},
	{
		name = "inform packet: a WPA-Enterprise WLAN is provisioned with its RADIUS servers",
		fn = function()
			-- The wire DOES carry the RADIUS configuration: 10.6.106's AP config
			-- builder emits aaa.<n>.radius.auth.<k>.{ip,port,secret} and UAP
			-- 6.8.2's ubntbox turns them into auth_server_addr/port/shared_secret.
			-- No device capability gates a WPA2-Enterprise WLAN, so this arrives
			-- whether openUF asks for it or not.
			local sys_cfg = "aaa.1.ssid=corp\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-EAP\n"
				.. "aaa.1.radius.auth.1.ip=192.0.2.10\naaa.1.radius.auth.1.port=1812\n"
				.. "aaa.1.radius.auth.1.secret=s3cret\n"
				.. "wireless.1.ssid=corp\nwireless.1.parent=radio0\n"
			local vap_table
			with_stderr(function()
				local _
				_, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			end)
			assert_eq(#vap_table, 1, "the Enterprise WLAN is provisioned")
			local v = vap_table[1]
			assert_eq(v.security, "wpa2-enterprise", "security")
			assert_eq(#v.radius.auth, 1, "one auth server")
			assert_eq(v.radius.auth[1].ip, "192.0.2.10", "ip")
			assert_eq(v.radius.auth[1].port, "1812", "port")
			assert_eq(v.radius.auth[1].secret, "s3cret", "secret")
			assert_eq(#v.radius.acct, 0, "no accounting server was sent")
			assert_nil(v.radius.interim_interval, "no interim updates")
			assert_nil(v.radius.dynamic_vlan, "no dynamic VLAN")
			assert_nil(v.x_passphrase, "an EAP WLAN carries no passphrase")
			assert_nil(v.ppsk, "and no private keys")
		end
	},
	{
		name = "inform packet: the EAP akm and the wpa3 keys pick the enterprise security value",
		fn = function()
			-- The akm alone cannot tell WPA3-Enterprise from transition: the
			-- authoritative keys are wpa3.support/.transition, exactly as on the
			-- PSK side. 192-bit is tested first, since it implies wpa3.support.
			local function sec(extra, mgmt)
				local sys_cfg = "aaa.1.ssid=corp\naaa.1.wpa=2\n"
					.. "aaa.1.wpa.key.1.mgmt=" .. (mgmt or "WPA-EAP") .. "\n"
					.. "aaa.1.radius.auth.1.ip=192.0.2.10\n"
					.. "aaa.1.radius.auth.1.secret=s3cret\n"
					.. extra
					.. "wireless.1.ssid=corp\nwireless.1.parent=radio0\n"
				local vt
				with_stderr(function()
					local _
					_, vt = inform._parse_wifi_system_cfg(sys_cfg)
				end)
				assert_eq(#vt, 1, "provisioned")
				return vt[1]
			end
			assert_eq(sec("").security, "wpa2-enterprise", "plain WPA-EAP")
			assert_eq(sec("aaa.1.wpa3.support=enabled\n").security,
				"wpa3-enterprise", "wpa3.support alone")
			assert_eq(sec("aaa.1.wpa3.support=enabled\naaa.1.wpa3.transition=enabled\n")
				.security, "wpa2/wpa3-enterprise", "transition")
			assert_eq(sec("aaa.1.wpa3.support=enabled\naaa.1.wpa3.enhanced_192=enabled\n")
				.security, "wpa3-enterprise-192", "enhanced_192 wins over wpa3.support")
			assert_eq(sec("", "WPA-EAP-SUITE-B-192").security, "wpa3-enterprise-192",
				"the Suite-B akm alone is enough")
			-- FT-EAP contains "EAP", so it must still be an enterprise WLAN,
			-- and the existing 802.11r field is what carries fast roaming.
			local v = sec("aaa.1.ft.status=enabled\n", "FT-EAP")
			assert_eq(v.security, "wpa2-enterprise", "FT-EAP is still WPA2-Enterprise")
			assert_true(v.fast_roaming_enabled, "and fast roaming is on")
		end
	},
	{
		name = "inform packet: RADIUS servers are read in index order, with defaults and validation",
		fn = function()
			-- The tokenizer keeps the whole dotted path as one flat key, so the
			-- per-server indices have to be re-matched and sorted; the controller
			-- does not emit them in order. A server that cannot be used is
			-- dropped individually, never silently repaired.
			local sys_cfg = "aaa.1.ssid=corp\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-EAP\n"
				.. "aaa.1.radius.auth.3.ip=192.0.2.30\naaa.1.radius.auth.3.secret=c\n"
				.. "aaa.1.radius.auth.1.ip=192.0.2.10\naaa.1.radius.auth.1.secret=a\n"
				.. "aaa.1.radius.auth.4.ip=not-an-ip\naaa.1.radius.auth.4.secret=d\n"
				.. "aaa.1.radius.auth.2.ip=192.0.2.20\naaa.1.radius.auth.2.secret=\n"
				.. "aaa.1.radius.auth.5.ip=192.0.2.50\naaa.1.radius.auth.5.secret=e\n"
				.. "aaa.1.radius.auth.5.ca_cert=ca.pem\n"
				.. "aaa.1.radius.auth.6.ip=192.0.2.60\naaa.1.radius.auth.6.secret=f\n"
				.. "aaa.1.radius.auth.6.tls=enabled\n"
				.. "wireless.1.ssid=corp\nwireless.1.parent=radio0\n"
			local vap_table
			local logged = with_stderr(function()
				local _
				_, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			end)
			assert_contains(logged, "dropping RADIUS auth server 4",
				"the malformed address is named")
			assert_true(logged:find("s3cret", 1, true) == nil
				and logged:find("secret=", 1, true) == nil,
				"no secret value is ever logged")
			local auth = vap_table[1].radius.auth
			assert_eq(#auth, 2, "the malformed, secretless and RadSec servers are dropped")
			assert_contains(logged, "dropping RADIUS auth server 6 -- RadSec",
				"tls=enabled alone marks RadSec")
			assert_eq(auth[1].ip, "192.0.2.10", "index 1 first")
			assert_eq(auth[2].ip, "192.0.2.30", "then index 3")
			assert_eq(auth[1].port, "1812", "an absent port defaults to 1812")
		end
	},
	{
		name = "inform packet: RADIUS accounting, interim updates, dynamic VLAN and NAS id",
		fn = function()
			local base = "aaa.1.ssid=corp\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-EAP\n"
				.. "aaa.1.radius.auth.1.ip=192.0.2.10\naaa.1.radius.auth.1.secret=a\n"
			local tail = "wireless.1.ssid=corp\nwireless.1.parent=radio0\n"
			local function r(extra)
				local vt
				with_stderr(function()
					local _
					_, vt = inform._parse_wifi_system_cfg(base .. extra .. tail)
				end)
				assert_eq(#vt, 1, "provisioned")
				return vt[1].radius
			end
			local rad = r("aaa.1.radius.acct.1.ip=192.0.2.11\n"
				.. "aaa.1.radius.acct.1.secret=b\n"
				.. "aaa.1.interim_update.status=enabled\n"
				.. "aaa.1.interim_update.interval=600\n"
				.. "aaa.1.dynamic_vlan=2\naaa.1.nas_identifier=ap-office\n")
			assert_eq(#rad.acct, 1, "one accounting server")
			assert_eq(rad.acct[1].port, "1813", "accounting defaults to 1813")
			assert_eq(rad.interim_interval, "600", "the pushed interval")
			assert_eq(rad.dynamic_vlan, "2", "required")
			assert_eq(rad.nas_id, "ap-office", "NAS id")
			-- status with no interval is the firmware's 3600 default; status
			-- off means "do not send interim updates", not "use 3600".
			assert_eq(r("aaa.1.interim_update.status=enabled\n").interim_interval, "3600",
				"default interval")
			assert_nil(r("aaa.1.interim_update.status=disabled\n"
				.. "aaa.1.interim_update.interval=600\n").interim_interval,
				"disabled means none")
			assert_nil(r("aaa.1.dynamic_vlan=0\n").dynamic_vlan, "0 is no dynamic VLAN")
			assert_nil(r("").dynamic_vlan, "absent is no dynamic VLAN")
		end
	},
	{
		name = "inform packet: a WPA-Enterprise WLAN whose every RADIUS server is RadSec is skipped",
		fn = function()
			-- RadSec cannot be completed: the controller sends only the cert
			-- FILENAMES, for files it transfers by another channel. Contacting
			-- such a server as plain RADIUS would put the secret on the wire in
			-- the clear, so the server is dropped -- and with no server left the
			-- WLAN is skipped, like any other unprovisionable Enterprise WLAN.
			local sys_cfg = "aaa.1.ssid=corp\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-EAP\n"
				.. "aaa.1.radius.auth.1.ip=192.0.2.10\naaa.1.radius.auth.1.secret=a\n"
				.. "aaa.1.radius.auth.1.ca_cert=ca.pem\n"
				.. "aaa.1.radius.auth.1.private_key=key.pem\n"
				.. "wireless.1.ssid=corp\nwireless.1.parent=radio0\n"
			local vap_table
			local logged = with_stderr(function()
				local _
				_, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			end)
			assert_eq(#vap_table, 0, "no usable server left, so no WLAN")
			assert_contains(logged, "RadSec (TLS) is not supported", "the reason is named")
			assert_contains(logged, "no usable RADIUS authentication server",
				"and the skip says why")
		end
	},
	{
		name = "inform packet: RADIUS MAC authentication comes with its own server block",
		fn = function()
			-- aaa.<n>.radius.macacl.status is on the wire for every WLAN, and the
			-- writer puts no capability gate on it: the VALUE is the whole
			-- discriminator. It is not tied to the security type either -- this
			-- is an OPEN WLAN, and the controller still sends the full
			-- radius.auth.<k>.* block beside it, verbatim as captured from
			-- 10.6.106 on 2026-10-27 (an open guest WLAN with "MAC
			-- Authentication" on and the lab RADIUS profile attached).
			local sys_cfg = "aaa.3.ssid=guest\naaa.3.devname=ath2\n"
				.. "aaa.3.radius.auth.1.ip=192.0.2.10\naaa.3.radius.auth.1.port=1812\n"
				.. "aaa.3.radius.auth.1.secret=a\n"
				.. "aaa.3.radius.auth.2.ip=192.0.2.11\naaa.3.radius.auth.2.port=1812\n"
				.. "aaa.3.radius.auth.2.secret=a\n"
				.. "aaa.3.radius.macacl.status=enabled\n"
				.. "aaa.3.radius.macacl.emptypassword=enabled\n"
				.. "aaa.3.radius.macacl.format=%.2X-%.2X-%.2X-%.2X-%.2X-%.2X\n"
				.. "wireless.3.ssid=guest\nwireless.3.parent=radio0\n"
			local orig = inform._sysinfo.eap_supported
			inform._sysinfo.eap_supported = function() return true end
			local vap_table
			local logged = with_stderr(function()
				local _
				_, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			end)
			inform._sysinfo.eap_supported = orig
			assert_eq(#vap_table, 1, "the WLAN is provisioned")
			local v = vap_table[1]
			assert_eq(v.security, "open", "still an open WLAN")
			assert_true(v.mac_auth, "MAC authentication is on")
			assert_eq(#v.radius.auth, 2, "both authentication servers were read")
			assert_eq(v.radius.auth[1].ip, "192.0.2.10", "in index order")
			assert_eq(logged, "", "and nothing is complained about")
			-- The two formatting keys are declines: both are options of UniFi's
			-- patched hostapd (macaddr_format, mac_acl_empty_passwd), neither
			-- string exists in OpenWrt's binary, so nothing may key on them.
			assert_nil(v.radius.macacl, "no macacl field")
			assert_nil(v.mac_auth_format, "the printf format derives nothing")
			assert_nil(v.mac_filter_policy,
				"radius.macacl is not the MAC Address Filter")
			-- A WLAN the controller leaves alone keeps nothing.
			local _, plain = inform._parse_wifi_system_cfg(
				"aaa.1.ssid=open\naaa.1.radius.macacl.status=disabled\n"
				.. "wireless.1.ssid=open\nwireless.1.parent=radio0\n")
			assert_nil(plain[1].mac_auth, "macacl.status=disabled claims nothing")
			assert_nil(plain[1].radius, "and brings no RADIUS block")
		end
	},
	{
		name = "inform packet: MAC-based VLANs are read per client, with the status key ignored",
		fn = function()
			-- VERBATIM from the home controller (UniFi Network on a UCG Ultra),
			-- 2026-10-27, with a Virtual Network Override set on a placeholder
			-- client onto the IoT network (VLAN 10). The same map arrives on
			-- EVERY WLAN -- the emitter takes the site's whole override list and
			-- writes it per WLAN index, so three WLANs got three identical
			-- blocks. (The validation lab cannot produce this: its site has no
			-- gateway, so the controller's second gate refuses to emit the keys
			-- at all. See PROTOCOL-VALIDATION.md.)
			local sys_cfg = "aaa.1.ssid=Home LAN\naaa.1.devname=ath0\n"
				.. "aaa.1.accept_mac.status=enabled\n"
				.. "aaa.1.accept_mac.1.mac=00:00:5e:00:53:01\n"
				.. "aaa.1.accept_mac.1.vlanid=10\n"
				.. "aaa.1.wpa.psk=basepass123\n"
				.. "aaa.2.ssid=Home IoT\naaa.2.devname=ath1\n"
				.. "aaa.2.accept_mac.status=enabled\n"
				.. "aaa.2.accept_mac.1.mac=00:00:5e:00:53:01\n"
				.. "aaa.2.accept_mac.1.vlanid=10\n"
				.. "aaa.2.wpa.psk=basepass123\n"
				.. "wireless.1.ssid=Home LAN\nwireless.1.parent=radio0\n"
				.. "wireless.2.ssid=Home IoT\nwireless.2.parent=radio1\n"
			local vap_table
			local logged = with_stderr(function()
				local _
				_, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			end)
			assert_eq(#vap_table, 2, "both WLANs are provisioned")
			for i, v in ipairs(vap_table) do
				assert_eq(#v.mac_vlans, 1, "WLAN " .. i .. " carries the override")
				assert_eq(v.mac_vlans[1].mac, "00:00:5e:00:53:01", "the MAC")
				assert_eq(v.mac_vlans[1].vid, 10, "and its VLAN, as a number")
			end
			assert_eq(logged, "", "nothing to complain about")
			-- status is NOT the discriminator: the writer emits it from inside
			-- the loop that writes the first entry, so it is present exactly when
			-- entries are. The entries are the whole signal -- a block's presence
			-- is this protocol's classic decoy.
			local _, bare = inform._parse_wifi_system_cfg(
				"aaa.1.ssid=home\naaa.1.accept_mac.status=enabled\n"
				.. "wireless.1.ssid=home\nwireless.1.parent=radio0\n")
			assert_nil(bare[1].mac_vlans, "status alone claims nothing")
			-- A second entry, which the capture had no occasion to carry: the
			-- controller's map is the site's, so a second overridden client adds
			-- an index rather than a second block.
			local _, two = inform._parse_wifi_system_cfg(
				"aaa.1.ssid=home\naaa.1.accept_mac.status=enabled\n"
				.. "aaa.1.accept_mac.1.mac=00:00:5e:00:53:01\n"
				.. "aaa.1.accept_mac.1.vlanid=10\n"
				.. "aaa.1.accept_mac.2.mac=00:00:5e:00:53:02\n"
				.. "aaa.1.accept_mac.2.vlanid=30\n"
				.. "wireless.1.ssid=home\nwireless.1.parent=radio0\n")
			assert_eq(#two[1].mac_vlans, 2, "both clients")
			assert_eq(two[1].mac_vlans[2].vid, 30, "each on its own VLAN")
		end
	},
	{
		name = "inform packet: a malformed or duplicated MAC-based VLAN entry is named and dropped",
		fn = function()
			-- Every entry is spliced into a hostapd accept-list line, where one
			-- malformed line fails the whole FILE and takes the BSS with it.
			local sys_cfg = "aaa.1.ssid=home\naaa.1.devname=ath0\n"
				.. "aaa.1.accept_mac.1.mac=00:00:5e:00:53:01\n"
				.. "aaa.1.accept_mac.1.vlanid=20\n"
				.. "aaa.1.accept_mac.2.mac=not-a-mac\n"
				.. "aaa.1.accept_mac.2.vlanid=30\n"
				.. "aaa.1.accept_mac.3.mac=00:00:5e:00:53:03\n"
				.. "aaa.1.accept_mac.3.vlanid=4095\n"
				.. "aaa.1.accept_mac.4.mac=00:00:5E:00:53:01\n"
				.. "aaa.1.accept_mac.4.vlanid=40\n"
				.. "aaa.1.wpa.psk=basepass123\n"
				.. "wireless.1.ssid=home\nwireless.1.parent=radio0\n"
			local vap_table
			local logged = with_stderr(function()
				local _
				_, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			end)
			local v = vap_table[1]
			assert_eq(#v.mac_vlans, 1, "only the sound entry survives")
			assert_eq(v.mac_vlans[1].vid, 20, "the first one")
			assert_contains(logged, "entry 2 -- not a MAC address", "entry 2 by number")
			assert_contains(logged, "entry 3 -- VLAN id out of range", "4095 is not a VLAN")
			assert_contains(logged, "entry 4 -- a duplicate of an earlier entry",
				"two accept lines for one station would leave hostapd's bsearch to pick")
		end
	},
	{
		name = "inform packet: a WLAN needing MAC authentication is dropped, not left open",
		fn = function()
			-- MAC authentication is an access control, so it fails CLOSED: a WLAN
			-- provisioned without it would admit every client the admin meant to
			-- screen, and on an open WLAN that is the only barrier there is.
			local function run(cfg, eap_ok)
				local orig = inform._sysinfo.eap_supported
				inform._sysinfo.eap_supported = function() return eap_ok end
				local vt
				local logged = with_stderr(function()
					local _
					_, vt = inform._parse_wifi_system_cfg(cfg)
				end)
				inform._sysinfo.eap_supported = orig
				return vt, logged
			end
			local tail = "wireless.1.ssid=guest\nwireless.1.parent=radio0\n"
			-- No usable server: the push names none at all.
			local vt, logged = run("aaa.1.ssid=guest\n"
				.. "aaa.1.radius.macacl.status=enabled\n" .. tail, true)
			assert_eq(#vt, 0, "no server, no WLAN")
			assert_contains(logged, "requires RADIUS MAC authentication",
				"the reason is named")
			assert_contains(logged, "no usable RADIUS authentication server",
				"and so is what was missing")
			-- A server, but a hostapd with no RADIUS client: auth_server_addr is
			-- an unknown option to a basic wpad, which refuses the whole config,
			-- so the BSS would not come up anyway.
			vt, logged = run("aaa.1.ssid=guest\n"
				.. "aaa.1.radius.auth.1.ip=192.0.2.10\naaa.1.radius.auth.1.secret=a\n"
				.. "aaa.1.radius.macacl.status=enabled\n" .. tail, false)
			assert_eq(#vt, 0, "no RADIUS client, no WLAN")
			assert_contains(logged, "no RADIUS client", "and that is said plainly")
			-- The same WLAN without MAC authentication is untouched by any of it.
			vt = run("aaa.1.ssid=guest\naaa.1.radius.macacl.status=disabled\n" .. tail, false)
			assert_eq(#vt, 1, "a plain open WLAN is provisioned either way")
		end
	},
	{
		name = "inform packet: Dynamic Authorization goes direct, or through the dispatcher when on",
		fn = function()
			-- The controller sends CoA/Disconnect twice over: das.* names the first
			-- accounting server as hostapd's client, dad.* (with the global
			-- aaa.radius.dad.*) puts the AP's dispatcher in front of every one.
			-- The firmware (U7LR 6.8.2 ubntbox) takes the second whenever both the
			-- global and the WLAN's dad.status are on.
			local base = "aaa.1.ssid=corp\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-EAP\n"
				.. "aaa.1.radius.auth.1.ip=192.0.2.10\naaa.1.radius.auth.1.secret=a\n"
			local tail = "wireless.1.ssid=corp\nwireless.1.parent=radio0\n"
			local function r(extra)
				local vt, logged
				logged = with_stderr(function()
					local _
					_, vt = inform._parse_wifi_system_cfg(base .. extra .. tail)
				end)
				assert_eq(#vt, 1, "provisioned")
				return vt[1].radius, logged
			end
			local das_both = "aaa.1.radius.das.status=enabled\naaa.1.radius.das.port=3801\n"
				.. "aaa.1.radius.das.client=192.0.2.11\naaa.1.radius.das.secret=b\n"
				.. "aaa.1.radius.dad.status=enabled\n"
				.. "aaa.1.radius.dad.client.2.cidr=198.51.100.0/24\n"
				.. "aaa.1.radius.dad.client.2.secret=d d\n"
				.. "aaa.1.radius.dad.client.1.cidr=192.0.2.11/32\n"
				.. "aaa.1.radius.dad.client.1.secret=c\n"
				.. "aaa.1.radius.dad.client.3.cidr=192.0.2.0/33\n"
				.. "aaa.1.radius.dad.client.3.secret=e\n"
				.. "aaa.1.radius.dad.client.4.cidr=192.0.2.12\n"
				.. "aaa.1.radius.dad.client.4.secret=f\n"
			-- The global off (or absent): the direct shape.
			local rad = r(das_both)
			assert_eq(rad.das.client, "192.0.2.11", "the client the server will call from")
			assert_eq(rad.das.secret, "b", "its shared secret")
			assert_eq(rad.das.port, "3801", "the controller's own port (3800 + index)")
			assert_nil(rad.das.dispatch, "no dispatcher")
			assert_nil(r("aaa.radius.dad.status=disabled\naaa.radius.dad.port=3799\n"
				.. das_both).das.dispatch, "nor with the global off")
			-- The global on: hostapd hears only 127.0.0.1, with the first
			-- usable client's secret; the dispatcher gets every usable client.
			local logged
			rad, logged = r("aaa.radius.dad.status=enabled\naaa.radius.dad.port=3799\n" .. das_both)
			assert_eq(rad.das.client, "127.0.0.1", "hostapd's only client is the dispatcher")
			assert_eq(rad.das.secret, "c", "with client 1's secret, the lowest index")
			-- This tree keeps the direct shape's port answering its one
			-- client, so hostapd moves up and the dispatcher takes 3801 too.
			assert_eq(rad.das.port, "13801", "hostapd moves DAS_HOSTAPD_OFFSET above its pushed port")
			assert_eq(rad.das.dispatch.legacy.port, "3801", "the pushed port stays open")
			assert_eq(rad.das.dispatch.legacy.ip, "192.0.2.11", "for the direct shape's client")
			assert_eq(rad.das.dispatch.legacy.secret, "b", "with the direct shape's secret")
			assert_eq(rad.das.dispatch.port, "3799", "the dispatcher listens on the global port")
			local hi = r("aaa.radius.dad.status=enabled\naaa.radius.dad.port=3799\n"
				.. (das_both:gsub("das%.port=3801", "das.port=60000")))
			assert_eq(hi.das.port, "60000", "no room above the port: hostapd keeps it")
			assert_nil(hi.das.dispatch.legacy, "and the direct shape is not kept")
			local from = rad.das.dispatch.from
			assert_eq(#from, 3, "clients 1, 2 and 4; the /33 is dropped")
			assert_eq(from[1].cidr, "192.0.2.11/32", "in index order")
			assert_eq(from[2].cidr, "198.51.100.0/24", "a network")
			assert_eq(from[2].secret, "d d", "a space in a secret is kept")
			assert_eq(from[3].cidr, "192.0.2.12/32", "a bare address is a /32")
			assert_contains(logged, "dropping RADIUS DAS client 3", "the dropped one is named")
			assert_true(logged:find("=e", 1, true) == nil, "not its secret")
			assert_eq(r("aaa.radius.dad.status=enabled\n" .. das_both).das.dispatch.port, "3799",
				"no global port: 3799")
			-- The WLAN's own dad.status off: direct, as the firmware does.
			rad = r("aaa.radius.dad.status=enabled\naaa.radius.dad.port=3799\n"
				.. (das_both:gsub("aaa%.1%.radius%.dad%.status=enabled\n", "")))
			assert_eq(rad.das.client, "192.0.2.11", "direct without the WLAN's dad.status")
			-- No usable client: das.secret for hostapd, and nobody to dispatch for.
			rad = r("aaa.radius.dad.status=enabled\naaa.radius.dad.port=3799\n"
				.. "aaa.1.radius.das.status=enabled\naaa.1.radius.das.port=3801\n"
				.. "aaa.1.radius.das.client=192.0.2.11\naaa.1.radius.das.secret=b\n"
				.. "aaa.1.radius.dad.status=enabled\n")
			assert_eq(rad.das.secret, "b", "das.secret without a dad client")
			assert_eq(#rad.das.dispatch.from, 0, "and an empty client list")
			-- RFC 5176's default, and the firmware's fallback.
			assert_eq(r("aaa.1.radius.das.status=enabled\n"
				.. "aaa.1.radius.das.client=192.0.2.11\n"
				.. "aaa.1.radius.das.secret=b\n").das.port, "3799", "default port")
			-- Absence, and an explicit off, are both "no listener".
			assert_nil(r("").das, "absent is off")
			assert_nil(r("aaa.1.radius.das.status=disabled\n"
				.. "aaa.1.radius.das.client=192.0.2.11\n"
				.. "aaa.1.radius.das.secret=b\n").das, "disabled is off")
			-- Each refusal is named, and never with the secret in it.
			local function refused(extra, why)
				local rad2, logged = r("aaa.1.radius.das.status=enabled\n" .. extra)
				assert_nil(rad2.das, "nothing is written for: " .. why)
				assert_contains(logged, why, "the reason is logged")
				assert_true(logged:find("sekrit", 1, true) == nil,
					"and the secret is not")
			end
			refused("aaa.1.radius.das.client=not-an-ip\naaa.1.radius.das.secret=sekrit\n",
				"no usable IPv4 client address")
			refused("aaa.1.radius.das.client=192.0.2.11\naaa.1.radius.das.secret=\n",
				"missing or oversized shared secret")
			-- A newline cannot reach here (the tokenizer splits on it), but a
			-- tab can, and radius_das_client is a single hostapd line.
			refused('aaa.1.radius.das.client=192.0.2.11\n'
				.. "aaa.1.radius.das.secret=sek\trit\n",
				"a control character in the shared secret")
		end
	},
	{
		name = "inform packet: handle_response setparam applies DNS servers in wire order",
		fn = function()
			-- resolv.nameserver.<k>.ip is part of the same "IP Settings" push as
			-- netconf/route (PROTOCOL-VALIDATION.md). <k> is the controller's
			-- primary/secondary ordering and is load-bearing -- resolv.conf's
			-- line order is the resolver's preference order -- so the blob
			-- below deliberately lists index 2 before index 1.
			--
			-- Note this does NOT prove the parser's table.sort: for contiguous
			-- keys 1..n Lua's pairs() walks the array part in order anyway, so
			-- this passes with the sort removed (mutation-tested). The sort is
			-- there for SPARSE indices (1 and 5, say), where the hash part's
			-- iteration order is unspecified and genuinely needs it -- a case
			-- no deterministic test can pin down.
			local st = sample_state()
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			local cfg = {net = {lan_cpueth = "eth0"}}
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.50\\n'
				.. 'netconf.1.netmask=255.255.255.0\\nroute.1.gateway=172.19.0.1\\n'
				.. 'resolv.nameserver.2.ip=8.8.8.8\\nresolv.nameserver.1.ip=192.168.1.1\\n"}'
			inform.handle_response(resp, st, cfg)
			inform._netconfig._exec = orig
			assert_eq(#cmds, 4, "flush, add, route, resolv.conf")
			assert_contains(cmds[4], "'nameserver 192.168.1.1' 'nameserver 8.8.8.8'",
				"emitted in wire-index order")
			assert_eq(st.static_dns[1], "192.168.1.1", "primary DNS persisted first")
			assert_eq(st.static_dns[2], "8.8.8.8", "secondary DNS persisted second")
		end
	},
	{
		name = "inform packet: handle_response leaves DNS alone on the dhcp path",
		fn = function()
			-- The lease supplies DNS. Rewriting resolv.conf on every
			-- steady-state "still DHCP" push would fight the DHCP client for
			-- ownership -- same hazard as the flush+re-lease guard above.
			local st = sample_state({ip_mode = "static", static_dns = {"1.1.1.1"}})
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.2\\n'
				.. 'dhcpc.1.status=enabled\\nresolv.nameserver.1.ip=192.168.1.1\\n"}'
			inform.handle_response(resp, st, {net = {lan_cpueth = "eth0"}})
			inform._netconfig._exec = orig
			assert_eq(st.static_dns, nil, "stale static DNS cleared from state")
			for _, cmd in ipairs(cmds) do
				assert_nil(cmd:find("resolv.conf", 1, true), "resolv.conf never written on dhcp")
			end
		end
	},
	{
		name = "inform packet: handle_response records but does not apply a static IP without cfg.net",
		fn = function()
			-- Same nil-safety convention as cfg.led -- absent per-model
			-- interface config means nothing touches the host. The blob is
			-- NOT fully ignored, though (the old test name overstated): the
			-- static intent is still recorded in state so a later push/reload
			-- knows the controller's assignment. Pin both halves: recorded
			-- yes, applied no.
			local st = sample_state()
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd) cmds[#cmds + 1] = cmd; return true end
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.50\\n"}'
			local ok = pcall(inform.handle_response, resp, st, nil)
			inform._netconfig._exec = orig
			assert_true(ok, "no error without cfg")
			assert_eq(st.ip_mode, "static", "static intent still recorded in state")
			assert_eq(st.static_ip, "172.19.0.50", "static address recorded")
			assert_eq(#cmds, 0, "no interface command issued without cfg.net")
			assert_eq(st.ip, "192.168.1.100", "live st.ip untouched")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg extracts vap_table and radio_table from a real captured blob",
		fn = function()
			-- Real captured shape (PROTOCOL-VALIDATION.md, feature matrix:
			-- SSID push): WiFi config arrives as flat
			-- aaa.<n>.*/wireless.<n>.*/radio.<n>.*
			-- keys, not resp.vap_table/radio_table JSON.
			local sys_cfg = "radio.1.phyname=radio0\nradio.1.channel=auto\nradio.1.txpower=auto\n"
				.. "radio.2.phyname=radio1\nradio.2.channel=36\nradio.2.txpower=17\n"
				.. "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.wpa.psk=TestPass123\n"
				.. "aaa.1.wpa.key.1.mgmt=WPA-PSK\naaa.1.ft.status=disabled\n"
				.. "aaa.1.id=6a540dd2ffb26b8537ec967d\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\nwireless.1.security=none\n"
			local radio_table, vap_table = inform._parse_wifi_system_cfg(sys_cfg)

			assert_eq(#radio_table, 2, "two radios parsed")
			assert_eq(radio_table[1].name, "radio0", "radio 1 name from phyname")
			assert_eq(radio_table[1].channel, "auto",
				"channel=auto passes through verbatim (UCI auto -> hostapd ACS; nil would strand a stale fixed channel)")
			assert_eq(radio_table[1].tx_power, "auto",
				"txpower=auto passes through as a sentinel (rf_config deletes the UCI option for it)")
			assert_eq(radio_table[2].name, "radio1", "radio 2 name from phyname")
			assert_eq(radio_table[2].channel, 36, "explicit channel parsed as a number")
			assert_eq(radio_table[2].tx_power, 17, "explicit tx_power parsed as a number")

			assert_eq(#vap_table, 1, "one vap parsed (only wireless.1.* present)")
			assert_eq(vap_table[1].ssid, "openuf-test", "ssid from wireless.1.ssid")
			assert_eq(vap_table[1].radio, "radio0", "radio from wireless.1.parent")
			assert_eq(vap_table[1].security, "wpa2", "security derived from aaa.1.wpa=2")
			assert_eq(vap_table[1].x_passphrase, "TestPass123", "passphrase from aaa.1.wpa.psk")
			assert_eq(vap_table[1].wlanconf_id, "6a540dd2ffb26b8537ec967d",
				"wlanconf id from aaa.1.id (echoed back as vap_table[].id; without it the controller drops the vap)")
			assert_eq(vap_table[1].fast_roaming_enabled, false, "ft.status=disabled -> fast roaming off")
			assert_eq(vap_table[1].vlan_enabled, false, "no br.devname suffix -> vlan not enabled")
			assert_eq(vap_table[1].vlan, nil, "no vlan id without a tagged br.devname")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg extracts VLAN id from a tagged br.devname",
		fn = function()
			-- Real captured shape (PROTOCOL-VALIDATION.md, feature matrix:
			-- VLAN-tagged network): assigning a WiFi network to a
			-- VLAN-tagged network changes aaa.<n>.br.devname
			-- from "br0" to "br0.<vlan>" -- the only field that carries the
			-- VLAN id in this wire format (no separate vap->network join).
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.wpa.psk=TestPass123\n"
				.. "aaa.1.br.devname=br0.20\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(#vap_table, 1, "one vap parsed")
			assert_eq(vap_table[1].vlan_enabled, true, "tagged br.devname enables vlan")
			assert_eq(vap_table[1].vlan, 20, "vlan id parsed from br0.20")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg extracts minrssi from stamgr.<n> onto radio_table",
		fn = function()
			-- Real captured shape (2026-07-14): "Minimum RSSI" lives under
			-- Devices -> [AP] -> Radios, per-radio (not per-SSID) -- a new
			-- stamgr.<n> section, indexed the same as radio.<n>, entirely
			-- separate from aaa.<n>/wireless.<n>. minrssi.rssi is NOT plain
			-- dBm (UI "-80 dBm" captured as wire value 15) -- parsing keeps
			-- the raw wire units; conversion happens later where a live
			-- noise-floor reading exists.
			local sys_cfg = "radio.1.phyname=radio0\nradio.1.channel=auto\nradio.1.txpower=auto\n"
				.. "stamgr.1.status=true\nstamgr.1.radio=ng\n"
				.. "stamgr.1.minrssi.status=true\nstamgr.1.minrssi.rssi=15\n"
				.. "stamgr.1.loadbalance.status=false\n"
				.. "radio.2.phyname=radio1\nradio.2.channel=36\nradio.2.txpower=17\n"
			local radio_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(#radio_table, 2, "two radios parsed")
			assert_eq(radio_table[1].min_rssi_enabled, true, "radio0 minrssi enabled")
			assert_eq(radio_table[1].min_rssi, 15, "radio0 minrssi raw wire value (not dBm)")
			-- Explicit false, not nil: an absent stamgr block is the wire's
			-- disable signal, and nil would let a stale minrssi_enabled=1
			-- survive in UCI (rf_config skips nil), keeping the deauth
			-- enforcement running after the user turned the feature off.
			assert_eq(radio_table[2].min_rssi_enabled, false, "radio1 has no stamgr block -> explicitly off")
			assert_eq(radio_table[2].min_rssi, nil, "radio1 has no minrssi value")
		end
	},
	{
		name = "inform packet: disabling Minimum RSSI clears the UCI flag (parse -> apply, two pushes)",
		fn = function()
			-- Mutation test for the stale-enforcement bug: push #1 enables
			-- Minimum RSSI, push #2's blob has no stamgr block (the wire's
			-- disable convention). Before the fix, push #2 parsed to nil,
			-- rf_config skipped the write, and UCI kept minrssi_enabled=1 --
			-- so openUF kept one-shot-deauthing weak clients forever.
			local ucihelper, db = new_apply_env()
			local on_blob = "radio.1.phyname=radio0\nradio.1.channel=6\n"
				.. "stamgr.1.status=true\nstamgr.1.radio=ng\n"
				.. "stamgr.1.minrssi.status=true\nstamgr.1.minrssi.rssi=15\n"
			local off_blob = "radio.1.phyname=radio0\nradio.1.channel=6\n"

			local rt, vt = inform._parse_wifi_system_cfg(on_blob)
			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			assert_eq(db.wireless.radio0.minrssi_enabled, "1", "push 1: enforcement enabled")
			assert_eq(db.wireless.radio0.minrssi_rssi, "15", "push 1: raw threshold stored")
			assert_eq(db.wireless.radio0.rssi_reject_assoc_rssi, "-77",
				"push 1: hostapd refuses association below -80 + 3 dBm")
			assert_eq(db.wireless.radio0.rssi_ignore_probe_request, "-77",
				"push 1: and ignores probes there")

			rt, vt = inform._parse_wifi_system_cfg(off_blob)
			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			assert_eq(db.wireless.radio0.minrssi_enabled, "0",
				"push 2 (stamgr absent): enforcement flag explicitly cleared")
			assert_nil(db.wireless.radio0.rssi_reject_assoc_rssi, "push 2: refusal removed")
			assert_nil(db.wireless.radio0.rssi_ignore_probe_request, "push 2: probe filter removed")
			assert_nil(db.wireless.radio0.openuf_minrssi, "push 2: stamp removed")
		end
	},
	{
		name = "inform packet: Load balance's cap is parsed from stamgr.<n> and stored, and removed when off",
		fn = function()
			-- Captured from the lab (10.4.57, 2026-10-10): Load balance on for
			-- radio0 with maxsta 3 and Minimum RSSI off. Turning it off made the
			-- whole stamgr.<n> block disappear.
			local ucihelper, db = new_apply_env()
			local on_blob = "radio.1.phyname=radio0\nradio.1.channel=6\n"
				.. "stamgr.1.status=true\nstamgr.1.radio=ng\n"
				.. "stamgr.1.minrssi.status=false\nstamgr.1.minrssi.rssi=15\n"
				.. "stamgr.1.loadbalance.status=true\nstamgr.1.loadbalance.maxsta=3\n"
				.. "radio.2.phyname=radio1\nradio.2.channel=36\n"
			local off_blob = "radio.1.phyname=radio0\nradio.1.channel=6\n"
				.. "radio.2.phyname=radio1\nradio.2.channel=36\n"

			local rt, vt = inform._parse_wifi_system_cfg(on_blob)
			assert_eq(rt[1].loadbalance_maxsta, 3, "radio0's cap")
			assert_eq(rt[1].min_rssi_enabled, false, "Minimum RSSI stays off beside it")
			assert_eq(rt[2].loadbalance_maxsta, false, "radio1 has no stamgr block: explicitly off")
			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			assert_eq(db.wireless.radio0.loadbalance_maxsta, "3", "push 1: cap stored")
			assert_nil(db.wireless.radio1.loadbalance_maxsta, "push 1: radio1 has none")

			rt, vt = inform._parse_wifi_system_cfg(off_blob)
			assert_eq(rt[1].loadbalance_maxsta, false, "push 2: off")
			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			assert_nil(db.wireless.radio0.loadbalance_maxsta, "push 2: cap removed")
		end
	},
	{
		name = "inform packet: Load balance is off unless status is true and maxsta is positive",
		fn = function()
			local function cap(lines)
				return inform._parse_wifi_system_cfg("radio.1.phyname=radio0\n"
					.. "stamgr.1.status=true\nstamgr.1.radio=ng\n" .. lines)[1].loadbalance_maxsta
			end
			assert_eq(cap("stamgr.1.loadbalance.status=false\nstamgr.1.loadbalance.maxsta=3\n"), false,
				"status false: off, whatever maxsta says")
			assert_eq(cap("stamgr.1.loadbalance.status=true\n"), false, "no maxsta: off")
			assert_eq(cap("stamgr.1.loadbalance.status=true\nstamgr.1.loadbalance.maxsta=0\n"), false, "0: off")
			assert_eq(cap("stamgr.1.loadbalance.status=true\nstamgr.1.loadbalance.maxsta=null\n"), false,
				"not a number: off")
			assert_eq(cap("stamgr.1.loadbalance.status=true\nstamgr.1.loadbalance.maxsta=1\n"), 1, "1: on")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg maps radio.<n>.ieee_mode onto htmode",
		fn = function()
			-- CONFIRMED live 2026-07-18: a stock dual-band AP sends
			-- 11nght20 on 2.4GHz and 11naht40 on 5GHz, and flipping the
			-- per-device "2.4 GHz Channel Width" to 40 changes exactly this
			-- key to 11nght40. It is the wire's only channel-width signal.
			local sys_cfg = "radio.1.phyname=radio0\nradio.1.channel=auto\n"
				.. "radio.1.ieee_mode=11nght20\n"
				.. "radio.2.phyname=radio1\nradio.2.channel=36\n"
				.. "radio.2.ieee_mode=11naht40\n"
			local radio_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(radio_table[1].htmode, "HT20", "11nght20 -> HT20")
			assert_eq(radio_table[2].htmode, "HT40", "11naht40 -> HT40")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg maps 11ac/11ax/11be ieee_mode tokens",
		fn = function()
			local cases = {
				["11acvht80"] = "VHT80",
				["11axhe80"]  = "HE80",
				["11axhe160"] = "HE160",
				["11beeht320"] = "EHT320",
			}
			for token, expected in pairs(cases) do
				local sys_cfg = "radio.1.phyname=radio0\nradio.1.ieee_mode=" .. token .. "\n"
				local radio_table = inform._parse_wifi_system_cfg(sys_cfg)
				assert_eq(radio_table[1].htmode, expected, token .. " -> " .. expected)
			end
		end
	},
	{
		name = "inform packet: an 'ht' token wider than 40MHz is promoted, not taken literally",
		fn = function()
			-- CONFIRMED live on a UCG Ultra: setting the 5GHz channel width to
			-- 80 MHz produces radio.2.ieee_mode=11naht80 -- the PHY marker
			-- stays "ht" and only the width moves. 802.11n has no 80MHz, so
			-- taken literally that became htmode "HT80", which does not exist,
			-- and clamp_htmode knocked it straight back to HT40. The operator's
			-- 80 MHz setting vanished silently, and the radio ran 802.11n at 40
			-- MHz on a 4x4 WiFi-6 phy. The width is the authoritative half of
			-- the token; promote to the narrowest PHY that can express it.
			local cases = {
				["11nght20"]  = "HT20",   -- 20/40 ARE expressible by HT: unchanged
				["11nght40"]  = "HT40",
				["11naht40"]  = "HT40",
				["11naht80"]  = "VHT80",  -- the live case
				["11naht160"] = "VHT160",
			}
			for token, expected in pairs(cases) do
				local t = inform._parse_wifi_system_cfg(
					"radio.1.phyname=radio0\nradio.1.ieee_mode=" .. token .. "\n")
				assert_eq(t[1].htmode, expected, token .. " -> " .. expected)
			end
			-- An explicit vht/he/eht token is never second-guessed.
			for token, expected in pairs({["11acvht80"] = "VHT80",
					["11axhe80"] = "HE80", ["11beeht160"] = "EHT160"}) do
				local t = inform._parse_wifi_system_cfg(
					"radio.1.phyname=radio0\nradio.1.ieee_mode=" .. token .. "\n")
				assert_eq(t[1].htmode, expected, token .. " stays " .. expected)
			end
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves htmode nil for absent/garbage ieee_mode",
		fn = function()
			-- nil means "leave the radio's current width alone", the same
			-- convention txpower=auto uses (channel=auto instead passes through
			-- verbatim to engage ACS). Garbage must never reach UCI as an
			-- htmode value.
			local absent = inform._parse_wifi_system_cfg("radio.1.phyname=radio0\n")
			assert_eq(absent[1].htmode, nil, "no ieee_mode key -> nil")
			for _, token in ipairs({ "auto", "11ng", "11nght", "nght20", "11nght33", "" }) do
				local t = inform._parse_wifi_system_cfg(
					"radio.1.phyname=radio0\nradio.1.ieee_mode=" .. token .. "\n")
				assert_eq(t[1].htmode, nil, "unrecognized ieee_mode '" .. token .. "' -> nil")
			end
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.iot/qbssload (Force WiFi 4)",
		fn = function()
			-- CONFIRMED live 2026-07-18: "Force WiFi 4 Mode" (IoT
			-- Optimization) emits both keys together on the WLAN's 2.4GHz
			-- wireless.<n> entry; they are absent entirely when it is off.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.iot=enabled\nwireless.1.qbssload=disabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].iot, true, "iot=enabled -> true")
			assert_eq(vap_table[1].qbssload, false, "qbssload=disabled -> false")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves iot/qbssload nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].iot, nil, "no iot key -> nil")
			assert_eq(vap_table[1].qbssload, nil, "no qbssload key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.uapsd both ways",
		fn = function()
			-- 10.x always emits it, from wlanconf uapsd_enabled (default false).
			local base = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, off = inform._parse_wifi_system_cfg(base .. "wireless.1.uapsd=disabled\n")
			assert_eq(off[1].uapsd, false, "uapsd=disabled -> false")
			local _, on = inform._parse_wifi_system_cfg(base .. "wireless.1.uapsd=enabled\n")
			assert_eq(on[1].uapsd, true, "uapsd=enabled -> true")
			local _, none = inform._parse_wifi_system_cfg(base)
			assert_eq(none[1].uapsd, nil, "no uapsd key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg reads the per-station SAE keys (sae.psk.<n>)",
		fn = function()
			local base = "aaa.1.ssid=sae-keys\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=SAE\n"
				.. "wireless.1.ssid=sae-keys\nwireless.1.parent=radio0\n"
			local _, v = inform._parse_wifi_system_cfg(base
				.. "aaa.1.sae.psk.1.psk=mainpass123\naaa.1.sae.psk.1.mac=ff:ff:ff:ff:ff:ff\n"
				.. "aaa.1.sae.psk.2.psk=stationkey1\naaa.1.sae.psk.2.mac=AA:BB:CC:DD:EE:01\n"
				.. "aaa.1.sae.psk.2.vlan=30\naaa.1.sae.psk.2.id=phone\n"
				.. "aaa.1.sae.psk.3.psk=anystation1\n"
				.. "aaa.1.sae.psk.4.psk=short\n"
				.. "aaa.1.sae.psk.5.psk=badvlankey1\naaa.1.sae.psk.5.vlan=9999\n"
				.. "aaa.1.sae.psk.6.psk=badmackey11\naaa.1.sae.psk.6.mac=zz\n")
			local p = v[1].ppsk
			assert_eq(#p, 2, "main key (ff:..), short key, bad VLAN and bad MAC are left out")
			assert_eq(p[1].key, "stationkey1", "key 2")
			assert_eq(p[1].vid, 30, "its VLAN")
			assert_eq(p[1].mac, "aa:bb:cc:dd:ee:01", "its station, lowercased")
			assert_eq(p[2].key, "anystation1", "key 3")
			assert_nil(p[2].mac, "no mac: any station")
			-- The same key arriving through psk_file too is one key.
			local _, d = inform._parse_wifi_system_cfg(base
				.. "aaa.1.wpa.psk_file.status=enabled\naaa.1.wpa.psk_file.1.psk=anystation1\n"
				.. "aaa.1.sae.psk.2.psk=anystation1\n")
			assert_eq(#d[1].ppsk, 1, "psk_file + sae.psk duplicates collapse")
			local _, none = inform._parse_wifi_system_cfg(base)
			assert_nil(none[1].ppsk, "no keys -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses the SAE tuning keys",
		fn = function()
			local base = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, v = inform._parse_wifi_system_cfg(base
				.. "aaa.1.sae.anti_clogging=5\naaa.1.sae.sync=7\n"
				.. "aaa.1.sae.has_groups=enabled\n"
				.. "aaa.1.sae.groups.2.group=20\naaa.1.sae.groups.1.group=19\n")
			assert_eq(v[1].sae_anti_clogging, "5", "anti_clogging")
			assert_eq(v[1].sae_sync, "7", "sync")
			assert_eq(v[1].sae_groups, "19 20", "groups sorted by index")
			local _, bad = inform._parse_wifi_system_cfg(base
				.. "aaa.1.sae.anti_clogging=0\naaa.1.sae.sync=x\n"
				.. "aaa.1.sae.has_groups=enabled\naaa.1.sae.groups.1.group=19;x\n")
			assert_eq(bad[1].sae_anti_clogging, nil, "0 is off")
			assert_eq(bad[1].sae_sync, nil, "non-numeric")
			assert_eq(bad[1].sae_groups, nil, "non-numeric group")
			local _, none = inform._parse_wifi_system_cfg(base)
			assert_eq(none[1].sae_groups, nil, "no keys -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses aaa.<n>.wpa.group_rekey",
		fn = function()
			local base = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			for _, c in ipairs({{"3600", "3600"}, {"0", "0"}, {"0600", "600"},
					{"-1", nil}, {"1h", nil}, {"9999999999", nil}}) do
				local _, v = inform._parse_wifi_system_cfg(base .. "aaa.1.wpa.group_rekey=" .. c[1] .. "\n")
				assert_eq(v[1].group_rekey, c[2], "group_rekey=" .. c[1])
			end
			local _, none = inform._parse_wifi_system_cfg(base)
			assert_eq(none[1].group_rekey, nil, "no group_rekey key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses aaa.<n>.11k.status",
		fn = function()
			local base = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			for _, c in ipairs({{"enabled", true}, {"disabled", false}}) do
				local _, v = inform._parse_wifi_system_cfg(base .. "aaa.1.11k.status=" .. c[1] .. "\n")
				assert_eq(v[1].rrm, c[2], "11k.status=" .. c[1])
			end
			local _, none = inform._parse_wifi_system_cfg(base)
			assert_eq(none[1].rrm, nil, "no 11k.status key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses aaa.<n>.bss_transition",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.bss_transition=1\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].bss_transition, true, "bss_transition=1 -> true")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses aaa.<n>.bss_transition=0 as false",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.bss_transition=0\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].bss_transition, false, "bss_transition=0 -> false")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves bss_transition nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].bss_transition, nil, "no bss_transition key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg reads wireless.<n>.dtim_period regardless of Auto/Custom",
		fn = function()
			-- CONFIRMED live 2026-07-15: wireless.<n>.dtim_period is always a
			-- plain int on the wire, whether the WLAN's DTIM toggle is left
			-- on Auto or set to Custom -- there is no separate dtim_mode/
			-- dtim_ng/dtim_na key at all (an earlier version of this parser
			-- guessed such a scheme and was wrong).
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\nwireless.1.dtim_period=1\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].dtim_period, 1, "dtim_period read directly from wireless.1.dtim_period")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg reads a custom wireless.<n>.dtim_period on radio1 (5GHz)",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio1\nwireless.1.dtim_period=9\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].dtim_period, 9, "custom dtim_period read regardless of band")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves dtim_period nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].dtim_period, nil, "no dtim_period key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses aaa.<n>.pmf.status/mode (802.11w)",
		fn = function()
			-- CONFIRMED live 2026-07-18 (Humans+IoT validation): a WPA2/WPA3
			-- mixed WLAN's PMF-optional intent rides these two fields.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "aaa.1.pmf.status=enabled\naaa.1.pmf.mode=1\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].pmf_status, "enabled", "pmf.status read verbatim")
			assert_eq(vap_table[1].pmf_mode, 1, "pmf.mode parsed as int")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses pmf.status=disabled/mode=0",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "aaa.1.pmf.status=disabled\naaa.1.pmf.mode=0\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].pmf_status, "disabled", "pmf.status=disabled")
			assert_eq(vap_table[1].pmf_mode, 0, "pmf.mode=0")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves pmf fields nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].pmf_status, nil, "no pmf.status -> nil")
			assert_eq(vap_table[1].pmf_mode, nil, "no pmf.mode -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.mcast.enhance=1",
		fn = function()
			-- Real key lives on the wireless.<n> block (like dtim_period);
			-- the "\nwireless." dump text once misread as an "nwireless"
			-- section is just the escaped newline before the wireless key.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.mcast.enhance=1\nwireless.1.mcastrate=auto\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].mcast_enhance, true, "mcast.enhance=1 -> true")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.mcast.enhance=0 as false",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.mcast.enhance=0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].mcast_enhance, false, "mcast.enhance=0 -> false")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves mcast_enhance nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].mcast_enhance, nil, "no mcast.enhance key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses aaa.<n>.proxy_arp",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.proxy_arp=enabled\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].proxy_arp, true, "proxy_arp=enabled -> true")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses aaa.<n>.proxy_arp=disabled as false",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.proxy_arp=disabled\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].proxy_arp, false, "proxy_arp=disabled -> false")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves proxy_arp nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].proxy_arp, nil, "no proxy_arp key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.l2_isolation",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.l2_isolation=enabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].l2_isolation, true, "l2_isolation=enabled -> true")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses l2_isolation=disabled as false",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.l2_isolation=disabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].l2_isolation, false, "l2_isolation=disabled -> false")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves l2_isolation nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].l2_isolation, nil, "no l2_isolation key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.hide_ssid",
		fn = function()
			-- Note the true/false vocabulary here, not enabled/disabled.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.hide_ssid=true\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].hide_ssid, true, "hide_ssid=true -> true")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses hide_ssid=false as false",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.hide_ssid=false\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].hide_ssid, false, "hide_ssid=false -> false")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves hide_ssid nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].hide_ssid, nil, "no hide_ssid key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses the macacl MAC filter",
		fn = function()
			local sys_cfg = table.concat({
				"aaa.1.ssid=openuf-test", "aaa.1.wpa=2",
				"wireless.1.ssid=openuf-test", "wireless.1.parent=radio0",
				"wireless.1.devname=ath0",
				"macacl.status=enabled",
				"macacl.1.devname=ath0", "macacl.1.status=enabled",
				"macacl.1.acl.status=enabled", "macacl.1.acl.policy=allow",
				"macacl.1.acl.1.mac=02:11:22:33:44:55",
				"macacl.1.acl.1.status=enabled", "macacl.1.acl.1.type=user",
			}, "\n") .. "\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].mac_filter_policy, "allow", "policy parsed")
			assert_eq(vap_table[1].mac_filter_list[1], "02:11:22:33:44:55", "MAC collected")
		end
	},
	{
		name = "inform packet: macacl lock2ap entries are denied whatever the WLAN's policy",
		fn = function()
			-- "Lock to AP": the controller (10.6.106 service/al/RPnnqSiu) sends a
			-- client locked to another AP as type=lock2ap, with policy deny when
			-- the WLAN has no filter. The firmware keeps them on a separate deny
			-- list (U7LR 6.8.2 addmac_lock2ap), so they are refused in allow
			-- mode too.
			local function run(policy, entries)
				local lines = {
					"aaa.1.ssid=openuf-test", "aaa.1.wpa=2",
					"wireless.1.ssid=openuf-test", "wireless.1.parent=radio0",
					"wireless.1.devname=ath0",
					"macacl.status=enabled",
					"macacl.1.devname=ath0", "macacl.1.status=enabled",
					"macacl.1.acl.status=enabled", "macacl.1.acl.policy=" .. policy,
				}
				for k, en in ipairs(entries) do
					lines[#lines + 1] = ("macacl.1.acl.%d.mac=%s"):format(k, en[1])
					lines[#lines + 1] = ("macacl.1.acl.%d.status=enabled"):format(k)
					lines[#lines + 1] = ("macacl.1.acl.%d.type=%s"):format(k, en[2])
				end
				local _, vt = inform._parse_wifi_system_cfg(table.concat(lines, "\n") .. "\n")
				return vt[1].mac_filter_policy, table.concat(vt[1].mac_filter_list, " ")
			end
			local A, B, C = "00:00:5e:00:53:01", "00:00:5e:00:53:02", "00:00:5e:00:53:03"
			-- No filter of its own: the controller's own form.
			local p, l = run("deny", {{A, "lock2ap"}})
			assert_eq(p, "deny", "lock-only block stays deny")
			assert_eq(l, A, "the locked client is denied")
			p, l = run("deny", {{B, "user"}, {A, "lock2ap"}})
			assert_eq(l, A .. " " .. B, "deny list = user + locked")
			-- The same MAC as user and lock2ap appears once.
			_, l = run("deny", {{A, "user"}, {A:upper(), "lock2ap"}})
			assert_eq(l, A, "no duplicate across types or case")
			-- Allow: a locked MAC leaves the accept list, a lock2ap entry never
			-- joins it.
			p, l = run("allow", {{A, "user"}, {B, "user"}, {B:upper(), "lock2ap"}, {C, "lock2ap"}})
			assert_eq(p, "allow", "policy kept")
			assert_eq(l, A, "allow list = user minus locked, never plus")
			-- An unknown type counts as user, as before.
			_, l = run("allow", {{A, "other"}})
			assert_eq(l, A, "unknown type is a user entry")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg joins macacl on devname, not index",
		fn = function()
			-- The real wire numbers macacl blocks independently of wireless.<n>
			-- -- here the filtered vap is wireless.2/ath1 but its macacl block
			-- is macacl.1. An index-based implementation would misfile this
			-- onto the first vap.
			local sys_cfg = table.concat({
				"aaa.1.ssid=open-a", "aaa.1.wpa=2",
				"wireless.1.ssid=open-a", "wireless.1.parent=radio0",
				"wireless.1.devname=ath0",
				"aaa.2.ssid=open-b", "aaa.2.wpa=2",
				"wireless.2.ssid=open-b", "wireless.2.parent=radio0",
				"wireless.2.devname=ath1",
				"macacl.status=enabled",
				"macacl.1.devname=ath1", "macacl.1.status=enabled",
				"macacl.1.acl.status=enabled", "macacl.1.acl.policy=deny",
				"macacl.1.acl.1.mac=aa:bb:cc:dd:ee:ff",
				"macacl.1.acl.1.status=enabled", "macacl.1.acl.1.type=user",
			}, "\n") .. "\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].mac_filter_policy, nil, "unfiltered vap untouched")
			assert_eq(vap_table[2].mac_filter_policy, "deny", "filter landed on the ath1 vap")
			assert_eq(vap_table[2].mac_filter_list[1], "aa:bb:cc:dd:ee:ff", "its MAC too")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg sorts the MAC filter list",
		fn = function()
			-- <k> ordering is meaningless on the wire (same as bcfilt), so the
			-- list is sorted to stay comparable across pushes.
			local sys_cfg = table.concat({
				"aaa.1.ssid=openuf-test", "aaa.1.wpa=2",
				"wireless.1.ssid=openuf-test", "wireless.1.parent=radio0",
				"wireless.1.devname=ath0",
				"macacl.status=enabled",
				"macacl.1.devname=ath0", "macacl.1.status=enabled",
				"macacl.1.acl.status=enabled", "macacl.1.acl.policy=allow",
				"macacl.1.acl.1.mac=ff:ff:00:00:00:01",
				"macacl.1.acl.1.status=enabled", "macacl.1.acl.1.type=user",
				"macacl.1.acl.2.mac=00:00:00:00:00:02",
				"macacl.1.acl.2.status=enabled", "macacl.1.acl.2.type=user",
			}, "\n") .. "\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].mac_filter_list[1], "00:00:00:00:00:02", "sorted first")
			assert_eq(vap_table[1].mac_filter_list[2], "ff:ff:00:00:00:01", "sorted second")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg ignores a disabled macacl block",
		fn = function()
			local sys_cfg = table.concat({
				"aaa.1.ssid=openuf-test", "aaa.1.wpa=2",
				"wireless.1.ssid=openuf-test", "wireless.1.parent=radio0",
				"wireless.1.devname=ath0",
				"macacl.status=disabled",
				"macacl.1.devname=ath0", "macacl.1.status=disabled",
				"macacl.1.acl.status=enabled", "macacl.1.acl.policy=allow",
				"macacl.1.acl.1.mac=02:11:22:33:44:55",
				"macacl.1.acl.1.status=enabled", "macacl.1.acl.1.type=user",
			}, "\n") .. "\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].mac_filter_policy, nil, "disabled block -> no filter")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg ignores wireless.<n>.mac_acl decoys",
		fn = function()
			-- These keys are present on the real wire with the control OFF and
			-- must never be mistaken for the feature.
			local sys_cfg = table.concat({
				"aaa.1.ssid=openuf-test", "aaa.1.wpa=2",
				"wireless.1.ssid=openuf-test", "wireless.1.parent=radio0",
				"wireless.1.devname=ath0",
				"wireless.1.mac_acl.status=enabled",
				"wireless.1.mac_acl.policy=deny",
				"aaa.1.radius.macacl.status=disabled",
				"macacl.status=disabled",
			}, "\n") .. "\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].mac_filter_policy, nil, "decoy keys do not enable the filter")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses the qos speed limit",
		fn = function()
			local sys_cfg = table.concat({
				"aaa.1.ssid=openuf-test", "aaa.1.wpa=2",
				"wireless.1.ssid=openuf-test", "wireless.1.parent=radio0",
				"wireless.1.devname=ath0",
				"qos.status=enabled", "qos.mode=1",
				"qos.vap.1.devname=ath0", "qos.vap.1.id=1",
				"qos.vap.1.dwnlink.maxspeed=33000",
				"qos.vap.1.dwnlink.minspeed=33000",
				"qos.vap.1.uplink.1.devname=eth0",
				"qos.vap.1.uplink.1.maxspeed=17000",
				"qos.vap.1.uplink.1.minspeed=17000",
			}, "\n") .. "\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].ratelimit_down_kbps, 33000, "downlink kbps parsed")
			assert_eq(vap_table[1].ratelimit_up_kbps, 17000, "uplink kbps parsed")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg treats a minspeed-only qos block as unlimited",
		fn = function()
			-- The real wire emits a qos.vap block for EVERY vap. An unlimited
			-- one carries only minspeed, set to that radio's raw devspeed.
			-- Reading the block's existence as "limited" would cap every WLAN
			-- at its own PHY rate.
			local sys_cfg = table.concat({
				"aaa.1.ssid=openuf-test", "aaa.1.wpa=2",
				"wireless.1.ssid=openuf-test", "wireless.1.parent=radio0",
				"wireless.1.devname=ath0",
				"qos.status=enabled",
				"qos.vap.1.devname=ath0", "qos.vap.1.id=1",
				"qos.vap.1.dwnlink.minspeed=570",
				"qos.vap.1.uplink.1.devname=eth0",
				"qos.vap.1.uplink.1.minspeed=570",
			}, "\n") .. "\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].ratelimit_down_kbps, nil, "no maxspeed -> unlimited")
			assert_eq(vap_table[1].ratelimit_up_kbps, nil, "no maxspeed -> unlimited")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg joins qos on devname, not index",
		fn = function()
			-- Same hazard as macacl: qos.vap indices are their own sequence.
			local sys_cfg = table.concat({
				"aaa.1.ssid=open-a", "aaa.1.wpa=2",
				"wireless.1.ssid=open-a", "wireless.1.parent=radio0",
				"wireless.1.devname=ath0",
				"aaa.2.ssid=open-b", "aaa.2.wpa=2",
				"wireless.2.ssid=open-b", "wireless.2.parent=radio0",
				"wireless.2.devname=ath1",
				"qos.status=enabled",
				"qos.vap.1.devname=ath1",
				"qos.vap.1.dwnlink.maxspeed=12000",
			}, "\n") .. "\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].ratelimit_down_kbps, nil, "uncapped vap untouched")
			assert_eq(vap_table[2].ratelimit_down_kbps, 12000, "cap landed on the ath1 vap")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg collects the bcfilt allow-list",
		fn = function()
			-- The wire index is 1-based and does not follow the REST list's
			-- order, so the parser sorts -- assert the sorted result.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.bcfilt.status=enabled\n"
				.. "wireless.1.bcfilt.1.mac=bb:bb:bb:bb:bb:bb\n"
				.. "wireless.1.bcfilt.1.status=enabled\n"
				.. "wireless.1.bcfilt.2.mac=aa:aa:aa:aa:aa:aa\n"
				.. "wireless.1.bcfilt.2.status=enabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			local v = vap_table[1]
			assert_eq(v.bcfilt_enabled, true, "bcfilt.status=enabled -> true")
			assert_eq(#v.bcfilt_macs, 2, "both MACs collected")
			assert_eq(v.bcfilt_macs[1], "aa:aa:aa:aa:aa:aa", "sorted, not wire order")
			assert_eq(v.bcfilt_macs[2], "bb:bb:bb:bb:bb:bb", "sorted, not wire order")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg skips bcfilt entries that are not enabled",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.bcfilt.status=enabled\n"
				.. "wireless.1.bcfilt.1.mac=aa:aa:aa:aa:aa:aa\n"
				.. "wireless.1.bcfilt.1.status=disabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].bcfilt_macs, nil, "disabled entry not collected")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg handles the blocker on with an empty list",
		fn = function()
			-- Confirmed live: enabling the control with no excepted devices
			-- emits bcfilt.status and no entry keys at all.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.bcfilt.status=enabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].bcfilt_enabled, true, "still enabled")
			assert_eq(vap_table[1].bcfilt_macs, nil, "no allow-list")
		end
	},
	{
		name = "inform packet: Aggressive multicast suppression carries the bypass types",
		fn = function()
			-- Verbatim from the lab, 2026-10-27: both band entries of one WLAN
			-- after setting multicast_suppressor_mode=aggressive with the
			-- device claiming wifi_caps2 0x400000. bypass_types is ONE key
			-- holding the whole pipe-separated list.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.multicast.suppressor=enabled\n"
				.. "wireless.1.bcfilt.status=enabled\n"
				.. "wireless.1.bcfilt.bypass_types=ARP|NSNA|DHCPV4|DHCPV6\n"
				.. "wireless.1.bcfilt.1.status=enabled\n"
				.. "wireless.1.bcfilt.1.mac=00:00:5e:00:53:01\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			local v = vap_table[1]
			assert_eq(v.mcast_suppressor, true, "the suppressor key is read")
			assert_eq(v.bcfilt_enabled, true, "and it is the Aggressive pair")
			for _, tok in ipairs({"ARP", "NSNA", "DHCPV4", "DHCPV6"}) do
				assert_eq(v.bcfilt_bypass[tok], true, "bypass type " .. tok)
			end
			assert_eq(v.bcfilt_macs[1], "00:00:5e:00:53:01", "allow-list still read")
		end
	},
	{
		name = "inform packet: Conservative multicast suppression arrives without a bcfilt block",
		fn = function()
			-- Verbatim from the lab, 2026-10-27, same WLAN set to
			-- multicast_suppressor_mode=conservative: the suppressor key alone,
			-- with no bcfilt.* of any kind. That absence IS the mode -- the
			-- wire never names it -- so it is asserted, not assumed.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.multicast.inspect=false\n"
				.. "wireless.1.multicast.suppressor=enabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			local v = vap_table[1]
			assert_eq(v.mcast_suppressor, true, "suppression is on")
			assert_eq(v.bcfilt_enabled, nil, "and nothing is blocked")
			assert_eq(v.bcfilt_bypass, nil, "no bypass types with Conservative")
			-- multicast.inspect sits in the same block and is a decoy: it is
			-- constant across the toggle and openUF reads nothing from it.
			assert_eq(v.mcast_inspect, nil, "multicast.inspect stays unread")
		end
	},
	{
		name = "inform packet: an unknown bypass type is named and dropped, not guessed at",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.bcfilt.status=enabled\n"
				.. "wireless.1.bcfilt.bypass_types=ARP| dhcpv4 ||IGMP\n"
			local logged, vap_table
			local orig, buf = io.stderr, {}
			io.stderr = {write = function(_, ...)
				for _, x in ipairs({...}) do buf[#buf + 1] = tostring(x) end
			end}
			local ok, err = pcall(function()
				_, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			end)
			io.stderr = orig
			logged = table.concat(buf)
			if not ok then error(err, 0) end
			local b = vap_table[1].bcfilt_bypass
			assert_eq(b.ARP, true, "the known token is kept")
			assert_eq(b.DHCPV4, true, "case and padding are normalised")
			assert_eq(b.IGMP, nil, "a token with no nft match is not honoured")
			assert_true(logged:find("unknown bypass type", 1, true) ~= nil,
				"and the refusal is logged by name")
			assert_true(logged:find("IGMP", 1, true) ~= nil, "naming the token")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves bcfilt fields nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].bcfilt_enabled, nil, "no bcfilt.status -> nil")
			assert_eq(vap_table[1].bcfilt_macs, nil, "no allow-list -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses the Minimum Data Rate keys",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "wireless.1.minrate_data=12000\nwireless.1.beacon_rate=12000\n"
				.. "wireless.1.minrate_cck_rates.status=false\n"
				.. "wireless.1.minrate_below_disable=true\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			local v = vap_table[1]
			assert_eq(v.minrate_data, 12000, "minrate_data in kb/s")
			assert_eq(v.beacon_rate, 12000, "beacon_rate mirrors the floor")
			assert_eq(v.minrate_cck, false, "12 Mbps floor excludes CCK")
			assert_eq(v.minrate_below_disable, true, "advertising-rates sub-toggle")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves Minimum Data Rate fields nil when absent",
		fn = function()
			-- The controller emits none of these when that band's Minimum Data
			-- Rate is off, which must leave the radio's rates untouched rather
			-- than reset to a default.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			local v = vap_table[1]
			assert_eq(v.minrate_data, nil, "no minrate_data -> nil")
			assert_eq(v.beacon_rate, nil, "no beacon_rate -> nil")
			assert_eq(v.minrate_cck, nil, "no cck status -> nil")
			assert_eq(v.minrate_below_disable, nil, "no below_disable -> nil")
		end
	},
	{
		-- End-to-end producer/consumer link test. Every other WiFi-field test
		-- checks ONE side: the parse tests assert on _parse_wifi_system_cfg's
		-- output, the ucihelper tests hand-build a vap_table and assert on UCI.
		-- Both keep passing if the two sides disagree on a field NAME (parse
		-- emits vap.proxy_arp, apply_config reads vap.proxyarp) -- which is the
		-- exact shape of bug this codebase has hit repeatedly (channel width,
		-- multicast enhancement, minimum RSSI: all parsed by nothing or applied
		-- from nothing, all invisible to per-side tests). This drives a real
		-- system_cfg blob all the way through to UCI so a rename on either side
		-- fails here.
		name = "inform packet: system_cfg -> parse -> apply_config reaches UCI (producer/consumer link)",
		fn = function()
			local ucihelper, db = new_apply_env()

			local sys_cfg = table.concat({
				"aaa.1.ssid=openuf-test", "aaa.1.wpa=2",
				"aaa.1.wpa.key.1.mgmt=WPA-PSK", "aaa.1.wpa.psk=hunter22",
				"aaa.1.proxy_arp=enabled",
				"wireless.1.ssid=openuf-test", "wireless.1.parent=radio0",
				"wireless.1.l2_isolation=enabled",
				"wireless.1.hide_ssid=true", "wireless.1.devname=ath0",
				"macacl.status=enabled",
				"macacl.1.devname=ath0", "macacl.1.status=enabled",
				"macacl.1.acl.status=enabled", "macacl.1.acl.policy=allow",
				"macacl.1.acl.1.mac=02:11:22:33:44:55",
				"macacl.1.acl.1.status=enabled", "macacl.1.acl.1.type=user",
				"qos.status=enabled",
				"qos.vap.1.devname=ath0",
				"qos.vap.1.dwnlink.maxspeed=33000",
				"qos.vap.1.uplink.1.maxspeed=17000",
				"wireless.1.minrate_data=12000", "wireless.1.beacon_rate=12000",
				"wireless.1.minrate_cck_rates.status=false",
				"wireless.1.minrate_below_disable=true",
				"radio.1.phyname=radio0", "radio.1.channel=6",
			}, "\n") .. "\n"

			local radio_table, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			ucihelper.apply_config({radio_table = radio_table, vap_table = vap_table}, nil)

			-- The hyphen is sanitized to "_" (a UCI section name may only
			-- contain [A-Za-z0-9_]; libuci discards anything else silently)
			-- and, because the name had to change, a hash of the real SSID
			-- is appended. Find the section by the SSID it carries.
			local s
			for _, sec in pairs(db.wireless or {}) do
				if sec[".type"] == "wifi-iface" and sec.ssid == "openuf-test" then s = sec end
			end
			assert_true(s ~= nil, "vap section created from a real system_cfg blob")
			assert_eq(s.proxy_arp, "1", "aaa.<n>.proxy_arp reached UCI proxy_arp")
			assert_eq(s.isolate, "1", "wireless.<n>.l2_isolation reached UCI isolate")
			assert_eq(s.hidden, "1", "wireless.<n>.hide_ssid reached UCI hidden")
			assert_eq(s.macfilter, "allow", "macacl.<m>.acl.policy reached UCI macfilter")
			assert_eq(s.maclist[1], "02:11:22:33:44:55", "macacl MAC reached UCI maclist")
			assert_eq(s.openuf_ratelimit_down, "33000", "qos.vap maxspeed reached UCI")
			assert_eq(s.openuf_ratelimit_up, "17000", "qos.vap uplink maxspeed reached UCI")

			-- Minimum Data Rate lands on the RADIO section, not the vap.
			local r = db.wireless.radio0
			assert_true(r ~= nil, "radio section created")
			assert_eq(r.basic_rate[1], "12000", "minrate_data reached UCI basic_rate")
			assert_eq(r.legacy_rates, "0", "cck status reached UCI legacy_rates")
			assert_eq(r.beacon_rate, "120", "beacon_rate converted to 100-kbps units")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg maps WPA-PSK akm to wpa2",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].security, "wpa2", "WPA-PSK only -> wpa2")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg maps WPA-PSK+SAE akm to wpa2/wpa3 (mixed)",
		fn = function()
			-- transition mode, space-joined on a single key
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK SAE\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].security, "wpa2/wpa3", "WPA-PSK+SAE -> mixed")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg maps split WPA-PSK/SAE keys to wpa2/wpa3",
		fn = function()
			-- transition mode, listed across separate wpa.key.<k>.mgmt entries
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "aaa.1.wpa.key.1.mgmt=WPA-PSK\naaa.1.wpa.key.2.mgmt=SAE\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].security, "wpa2/wpa3", "split PSK/SAE keys -> mixed")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg maps SAE-only akm to wpa3",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=SAE\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].security, "wpa3", "SAE only -> wpa3")
		end
	},
	{
		name = "inform packet: wpa3.transition makes a SAE-only akm mixed, not WPA3-only",
		fn = function()
			-- The exact bytes a real 10.4.57 gateway sends for a WPA2/WPA3
			-- transition WLAN: SAE is the ONLY akm -- no WPA-PSK beside it --
			-- and the transition is marked by its own key. Read the akm alone
			-- and this provisions as pure WPA3, dropping every WPA2-only
			-- client on the network.
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "aaa.1.wpa.key.1.mgmt=SAE\naaa.1.wpa.psk=hunter22\n"
				.. "aaa.1.wpa3.support=enabled\naaa.1.wpa3.transition=enabled\n"
				.. "aaa.1.sae.anti_clogging=5\naaa.1.sae.sync=5\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].security, "wpa2/wpa3",
				"transition -> mixed, so WPA2 clients keep working")
		end
	},
	{
		name = "inform packet: aaa.<n>.wpa3.ft.status is parsed as its own tri-state",
		fn = function()
			-- A separate toggle from ft.status: the SAE emitter
			-- (com.ubnt.service.config.ubntconf.OXMua) writes it on every
			-- SAE push from isWpa3SaeFastRoamingEnabled(). "disabled" must
			-- survive as false, not collapse to nil -- nil means "the
			-- controller said nothing", which is a different instruction.
			local base = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "aaa.1.wpa.key.1.mgmt=SAE\naaa.1.wpa3.support=enabled\n"
				.. "aaa.1.wpa3.transition=enabled\naaa.1.ft.status=enabled\n"
			local tail = "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"

			local _, vt = inform._parse_wifi_system_cfg(
				base .. "aaa.1.wpa3.ft.status=enabled\n" .. tail)
			assert_eq(vt[1].wpa3_fast_roaming_enabled, true, "enabled -> true")

			local _, vt2 = inform._parse_wifi_system_cfg(
				base .. "aaa.1.wpa3.ft.status=disabled\n" .. tail)
			assert_eq(vt2[1].wpa3_fast_roaming_enabled, false,
				"disabled -> false, NOT nil (an and/or idiom would lose this)")

			local _, vt3 = inform._parse_wifi_system_cfg(base .. tail)
			assert_eq(vt3[1].wpa3_fast_roaming_enabled, nil,
				"absent -> nil, so non-SAE pushes are untouched")
			assert_eq(vt3[1].fast_roaming_enabled, true,
				"the WLAN-level ft.status is read independently")
		end
	},
	{
		-- Replay of a real 10.4.57 push (lab, 2026-09-27) for a WPA3-only
		-- WLAN with Fast Roaming on, once radio_caps2 claims bit 0x2. Before
		-- the bit, the same WLAN arrived with ft.status=disabled and
		-- wpa3.ft.status=disabled, so no 802.11r reached hostapd at all.
		name = "inform packet: captured WPA3-only + FT push reaches UCI as sae + ieee80211r",
		fn = function()
			local function run(ft)
				local ucihelper, db = new_apply_env()
				local sys_cfg = table.concat({
					"aaa.1.bss_transition=enabled", "aaa.1.devname=ath0",
					"aaa.1.ft.status=" .. ft, "aaa.1.id=6ab8c7ecc18fc00c5f8f66ed",
					"aaa.1.pmf.cipher=AES-128-CMAC", "aaa.1.pmf.mode=2",
					"aaa.1.pmf.status=enabled",
					"aaa.1.sae.psk.1.mac=ff:ff:ff:ff:ff:ff",
					"aaa.1.sae.psk.1.psk=openufopenuf",
					"aaa.1.ssid=ouf-w3only", "aaa.1.status=enabled",
					"aaa.1.wpa.1.pairwise=CCMP", "aaa.1.wpa.key.1.mgmt=SAE",
					"aaa.1.wpa.psk=openufopenuf",
					"aaa.1.wpa3.ft.status=" .. ft, "aaa.1.wpa3.support=enabled",
					"aaa.1.wpa3.transition=disabled", "aaa.1.wpa=2",
					"wireless.1.devname=ath0", "wireless.1.parent=radio0",
					"wireless.1.ssid=ouf-w3only", "wireless.1.status=enabled",
					"wireless.1.usage=user",
					"radio.1.phyname=radio0",
				}, "\n") .. "\n"
				local rt, vt = inform._parse_wifi_system_cfg(sys_cfg)
				ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
				local section = "openuf_radio0_ouf_w3only_"
					.. ucihelper.derive_mobility_domain("ouf-w3only")
				return db.wireless and db.wireless[section], ucihelper
			end

			local s, ucihelper = run("enabled")
			assert_true(s ~= nil, "vap section created")
			assert_eq(s.encryption, "sae", "WPA3-only -> sae, not sae-mixed")
			assert_eq(s.ieee80211w, "2", "pmf.mode=2 -> ieee80211w required")
			assert_eq(s.ieee80211r, "1", "ft.status/wpa3.ft.status enabled -> 802.11r")
			assert_eq(s.mobility_domain, ucihelper.derive_mobility_domain("ouf-w3only"),
				"mobility domain derived from the SSID")

			local s2 = run("disabled")
			assert_true(s2 ~= nil, "vap section created")
			assert_true(s2.ieee80211r ~= "1",
				"the pre-0x2 push (both FT keys disabled) leaves 802.11r off")
		end
	},
	{
		-- Verbatim lab capture (controller 10.6.106, 2026-10-26): a wlanconf
		-- with security="wpaeap" pointing at a radiusprofile that has two auth
		-- servers, one acct server, interim updates and vlan_wlan_mode
		-- "required". Addresses and the iapp_key are scrubbed to placeholders;
		-- nothing else is edited. Two traps this capture pins down:
		--   * aaa.<n>.wpa.psk is STILL sent on an EAP WLAN ("letmeinnow", a
		--     dummy the controller fills in). Carrying it into UCI would give
		--     the BSS a passphrase it must not have.
		--   * wireless.<n>.security=none on the same push. The discriminator
		--     is aaa.<n>.wpa.key.<k>.mgmt, never that field.
		name = "inform packet: captured WPA-Enterprise push reaches UCI as wpa2+ccmp with RADIUS servers",
		fn = function()
			local ucihelper, db = new_apply_env()
			local sys_cfg = table.concat({
				"aaa.1.pmf.status=disabled", "aaa.1.pmf.mode=0",
				"aaa.1.ft.status=disabled", "aaa.1.country_beacon=disabled",
				"aaa.1.11k.status=disabled", "aaa.1.br.devname=br0",
				"aaa.1.devname=ath0", "aaa.1.driver=madwifi",
				"aaa.1.ssid=openuf-eap", "aaa.1.status=enabled",
				"aaa.1.verbose=2", "aaa.1.wpa=2", "aaa.1.eapol_version=2",
				"aaa.1.wpa.group_rekey=3600", "aaa.1.p2p=disabled",
				"aaa.1.p2p_cross_connect=disabled", "aaa.1.proxy_arp=disabled",
				"aaa.1.is_guest=false", "aaa.1.tdls_prohibit=disabled",
				"aaa.1.bss_transition=enabled", "aaa.1.id=2",
				"aaa.1.wpa.key.1.mgmt=WPA-EAP",
				"aaa.1.wpa.psk=letmeinnow",
				"aaa.1.auth_cache=enabled",
				"aaa.1.radius.auth.1.ip=192.0.2.10",
				"aaa.1.radius.auth.1.port=1812",
				"aaa.1.radius.auth.1.secret=openufradius",
				"aaa.1.radius.auth.2.ip=192.0.2.11",
				"aaa.1.radius.auth.2.port=1812",
				"aaa.1.radius.auth.2.secret=openufradius",
				"aaa.1.radius.acct.1.ip=192.0.2.10",
				"aaa.1.radius.acct.1.port=1813",
				"aaa.1.radius.acct.1.secret=openufradius",
				"aaa.1.interim_update.status=enabled",
				"aaa.1.interim_update.interval=900",
				"aaa.1.dynamic_vlan=2",
				"aaa.1.hs20.status=disabled",
				"aaa.1.wpa.1.pairwise=CCMP",
				"aaa.1.pmf.cipher=AES-128-CMAC",
				"aaa.1.radius.macacl.status=disabled",
				"aaa.1.hide_ssid=false",
				"aaa.1.iapp_key=00112233445566778899aabbccddeeff",
				"wireless.1.mode=master", "wireless.1.devname=ath0",
				"wireless.1.id=2", "wireless.1.status=enabled",
				"wireless.1.authmode=1", "wireless.1.l2_isolation=disabled",
				"wireless.1.is_guest=false", "wireless.1.security=none",
				"wireless.1.ssid=openuf-eap", "wireless.1.hide_ssid=false",
				"wireless.1.wmm=enabled", "wireless.1.uapsd=disabled",
				"wireless.1.parent=radio0", "wireless.1.usage=user",
				"radio.1.phyname=radio0", "radio.1.devname=ath0",
				"radio.1.channel=auto", "radio.1.status=enabled",
			}, "\n") .. "\n"

			local rt, vt = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vt[1].security, "wpa2-enterprise",
				"WPA-EAP without any wpa3 key -> wpa2-enterprise")
			assert_nil(vt[1].x_passphrase,
				"the dummy aaa.1.wpa.psk never becomes a passphrase")
			assert_eq(vt[1].radius.auth[2].ip, "192.0.2.11",
				"both auth servers parsed, in index order")
			assert_eq(vt[1].radius.interim_interval, "900", "interim interval parsed")
			assert_eq(vt[1].radius.dynamic_vlan, "2",
				"vlan_wlan_mode=required reaches the wire as dynamic_vlan=2")

			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			local s = db.wireless["openuf_radio0_openuf_eap_"
				.. ucihelper.derive_mobility_domain("openuf-eap")]
			assert_true(s ~= nil, "vap section created")
			assert_eq(s.encryption, "wpa2+ccmp",
				"wpa2-enterprise -> the encryption ucode maps to auth_type eap")
			assert_nil(s.key, "no passphrase on an EAP BSS")
			assert_eq(table.concat(s.auth_server_addr, " "), "192.0.2.10 192.0.2.11",
				"both auth servers in the list (same port and secret)")
			assert_eq(s.auth_server_port, "1812", "auth port")
			assert_eq(s.auth_server_shared_secret, "openufradius", "auth secret")
			assert_eq(table.concat(s.acct_server_addr, " "), "192.0.2.10", "acct server")
			assert_eq(s.acct_server_port, "1813", "acct port")
			assert_eq(s.radius_acct_interim_interval, "900", "interim interval")
			assert_eq(s.dynamic_vlan, "2", "dynamic VLAN required")
		end
	},
	{
		-- Verbatim lab capture (controller 10.6.106, 2026-10-26): the WLAN's
		-- embedded `hotspot2` object filled with every field
		-- api/fields/WlanConf.json allows, pushed to an openUF AP claiming
		-- fw_caps 0x800000 + fw2_caps 0x80000. The RADIUS and wireless keys of
		-- the same push are exercised by the WPA-Enterprise replay above; this
		-- one keeps the hs20 block whole, including what the controller does
		-- NOT send.
		name = "inform packet: captured Hotspot 2.0 push reaches UCI as interworking and hs20 lines",
		fn = function()
			local ucihelper, db = new_apply_env()
			local sys_cfg = table.concat({
				"aaa.1.ssid=openuf-eap", "aaa.1.status=enabled", "aaa.1.wpa=2",
				"aaa.1.wpa.key.1.mgmt=WPA-EAP", "aaa.1.wpa.1.pairwise=CCMP",
				"aaa.1.id=2", "aaa.1.auth_cache=enabled",
				"aaa.1.radius.auth.1.ip=192.0.2.10",
				"aaa.1.radius.auth.1.port=1812",
				"aaa.1.radius.auth.1.secret=openufradius",
				"aaa.1.hs20.status=enabled",
				"aaa.1.hs20.access_network_type=2",
				"aaa.1.hs20.internet=enabled",
				"aaa.1.hs20.asra=disabled",
				"aaa.1.hs20.esr=disabled",
				"aaa.1.hs20.uesa=disabled",
				"aaa.1.hs20.venue_group=2",
				"aaa.1.hs20.venue_type=8",
				"aaa.1.hs20.disable_dgaf=disabled",
				"aaa.1.hs20.deauth_req_timeout=60",
				"aaa.1.hs20.network_availability=13",
				"aaa.1.hs20.venue_name.1.lang=eng",
				"aaa.1.hs20.venue_name.1.name=openUF Lab",
				"aaa.1.hs20.venue_name.1.url=https://example.com/venue",
				"aaa.1.hs20.venue_name.2.lang=fra",
				"aaa.1.hs20.venue_name.2.name=Labo openUF",
				"aaa.1.hs20.hs20_domain_name_list=example.com,example.net",
				"aaa.1.hs20.nai_realm.1.status=enabled",
				"aaa.1.hs20.nai_realm.1.encoding=0",
				"aaa.1.hs20.nai_realm.1.name=example.com",
				"aaa.1.hs20.nai_realm.1.eap_method=13",
				"aaa.1.hs20.nai_realm.1.eap_method.auth.1.id=5",
				"aaa.1.hs20.nai_realm.1.eap_method.auth.1.val=6",
				"aaa.1.hs20.nai_realm.2.status=enabled",
				"aaa.1.hs20.nai_realm.2.encoding=0",
				"aaa.1.hs20.nai_realm.2.name=example.net",
				"aaa.1.hs20.nai_realm.2.eap_method=21",
				"aaa.1.hs20.nai_realm.2.eap_method.auth.1.id=2",
				"aaa.1.hs20.nai_realm.2.eap_method.auth.1.val=4",
				"aaa.1.hs20.nai_realm.2.eap_method.auth.2.id=5",
				"aaa.1.hs20.nai_realm.2.eap_method.auth.2.val=7",
				"aaa.1.hs20.1.roaming_consortium=506f9a",
				"aaa.1.hs20.2.roaming_consortium=001bc504bd",
				"aaa.1.hs20.3gpp.1.mcc=230",
				"aaa.1.hs20.3gpp.1.mnc=01",
				"aaa.1.hs20.3gpp.2.mcc=262",
				"aaa.1.hs20.3gpp.2.mnc=002",
				"aaa.1.hs20.friendly_name.1.language=eng",
				"aaa.1.hs20.friendly_name.1.text=openUF Operator",
				"aaa.1.hs20.capab.1.protocol=6",
				"aaa.1.hs20.capab.1.port=80",
				"aaa.1.hs20.capab.1.status=open",
				"aaa.1.hs20.capab.2.protocol=17",
				"aaa.1.hs20.capab.2.port=5060",
				"aaa.1.hs20.capab.2.status=closed",
				"aaa.1.hs20.capab.3.protocol=1",
				"aaa.1.hs20.capab.3.port=0",
				"aaa.1.hs20.capab.3.status=unknown",
				"aaa.1.hs20.metrics.status=enabled",
				"aaa.1.hs20.metrics.info=1",
				"aaa.1.hs20.metrics.downlink_speed=8000",
				"aaa.1.hs20.metrics.uplink_speed=1000",
				"aaa.1.hs20.metrics.downlink_load=80",
				"aaa.1.hs20.metrics.uplink_load=40",
				"aaa.1.hs20.metrics.measurement=3000",
				"wireless.1.ssid=openuf-eap", "wireless.1.parent=radio0",
				"wireless.1.usage=user", "wireless.1.dgaf_disable=disabled",
				"radio.1.phyname=radio0", "radio.1.devname=ath0",
				"radio.1.channel=auto", "radio.1.status=enabled",
			}, "\n") .. "\n"

			local rt, vt = inform._parse_wifi_system_cfg(sys_cfg)
			local hs = vt[1].hs20
			assert_true(hs ~= nil, "the hs20 block parsed")
			assert_eq(hs.access_network_type, "2", "access network type")
			assert_true(hs.internet, "internet reachable")
			assert_eq(hs.asra, false, "no additional step required")
			assert_eq(hs.uesa, false, "no unauthenticated emergency services")
			assert_eq(hs.venue_group, "2", "venue group")
			assert_eq(hs.venue_type, "8", "venue type")
			assert_eq(hs.disable_dgaf, false, "DGAF left on")
			assert_eq(hs.deauth_req_timeout, "60", "deauth request timeout")
			assert_eq(hs.ipaddr_type_avail, "13",
				"v4=3, v6=1 arrive already combined as (v4 << 2) | v6")
			assert_eq(hs.domain_name, "example.com,example.net",
				"the domain list is comma-separated on the wire already")
			assert_eq(#hs.venue_name, 2, "both venue names")
			assert_eq(hs.venue_name[1].url, "https://example.com/venue",
				"the first venue's URL")
			assert_nil(hs.venue_name[2].url, "the second venue has none")
			assert_eq(#hs.nai_realm, 2, "both realms")
			assert_eq(hs.nai_realm[2].name, "example.net", "second realm")
			assert_eq(hs.nai_realm[2].eap_method, "21", "its EAP method (TTLS)")
			assert_eq(#hs.nai_realm[2].auth, 2, "its two auth parameters")
			assert_eq(hs.nai_realm[2].auth[2].val, "7", "third-level auth value")
			assert_eq(table.concat(hs.roaming_consortium, " "),
				"506f9a 001bc504bd", "both OIs, in index order")
			assert_eq(hs.cell_net[1].mnc, "01",
				"a two-digit MNC stays two digits")
			assert_eq(hs.cell_net[2].mnc, "002", "and a three-digit one does too")
			assert_eq(hs.friendly_name[1].text, "openUF Operator", "operator name")
			assert_eq(#hs.conn_capab, 3, "all three connection capabilities")
			assert_eq(hs.conn_capab[2].status, "0", "closed -> 0")
			assert_eq(hs.conn_capab[3].status, "2", "unknown -> 2")
			assert_eq(hs.wan_metrics.downlink_speed, "8000", "downlink speed")

			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			local s = db.wireless["openuf_radio0_openuf_eap_"
				.. ucihelper.derive_mobility_domain("openuf-eap")]
			assert_true(s ~= nil, "vap section created")
			assert_eq(s.iw_enabled, "1", "iface_interworking's gate")
			assert_eq(s.hs20, "1", "iface_hs20's gate")
			assert_eq(s.access_network_type, "2", "scalar through UCI")
			assert_eq(s.internet, "1", "boolean as 1/0")
			assert_eq(s.asra, "0", "and an off one as 0")
			assert_eq(s.disable_dgaf, "0", "DGAF option written explicitly")
			assert_eq(s.hs20_deauth_req_timeout, "60", "deauth timeout")
			assert_eq(s.hs20_wan_metrics, "01:8000:1000:80:40:3000",
				"WAN metrics as one colon-separated hostapd value, the WAN "
				.. "info octet in hex (hostapd hexstr2bin's it and rejects "
				.. "the whole config if it is not two hex chars)")
			local raw = table.concat(s.hostapd_bss_options or {}, "\n")
			for _, want in ipairs({
				"ipaddr_type_availability=13",
				"domain_name=example.com,example.net",
				"venue_name=eng:openUF Lab",
				"venue_name=fra:Labo openUF",
				"venue_url=1:https://example.com/venue",
				"nai_realm=0,example.com,13[5:6]",
				"nai_realm=0,example.net,21[2:4][5:7]",
				"roaming_consortium=506f9a",
				"roaming_consortium=001bc504bd",
				"anqp_3gpp_cell_net=230,01;262,002",
				"hs20_oper_friendly_name=eng:openUF Operator",
				"hs20_conn_capab=6:80:1",
				"hs20_conn_capab=17:5060:0",
				"hs20_conn_capab=1:0:2",
			}) do
				assert_contains(raw, want, "raw hostapd line: " .. want)
			end
			assert_true(raw:find("venue_url=2:") == nil,
				"no venue_url for the venue that has no URL")
			-- The SAE tuning lines share hostapd_bss_options; nothing here may
			-- have replaced a previous producer's list.
			assert_eq(#s.hostapd_bss_options, 14,
				"one raw line per entry, nothing lost or duplicated")
		end
	},
	{
		name = "inform packet: the Hotspot 2.0 key table is indexed once, not once per collector",
		fn = function()
			-- _wire_hs20 has seven indexed collectors plus one per NAI realm,
			-- and each used to re-walk the WLAN's whole key table. Counted
			-- through string.match, since the hs20 patterns are the only ones
			-- in the parser naming the block: one decomposition attempt per
			-- hs20.* key, and nothing per collector.
			local keys = {
				"aaa.1.hs20.status=enabled",
				"aaa.1.hs20.access_network_type=2",
				"aaa.1.hs20.internet=enabled",
				"aaa.1.hs20.venue_group=2",
				"aaa.1.hs20.venue_type=8",
				"aaa.1.hs20.venue_name.1.lang=eng",
				"aaa.1.hs20.venue_name.1.name=openUF Lab",
				"aaa.1.hs20.venue_name.2.lang=fra",
				"aaa.1.hs20.venue_name.2.name=Labo openUF",
				"aaa.1.hs20.nai_realm.1.name=example.com",
				"aaa.1.hs20.nai_realm.1.eap_method=13",
				"aaa.1.hs20.nai_realm.1.eap_method.auth.1.id=5",
				"aaa.1.hs20.nai_realm.1.eap_method.auth.1.val=6",
				"aaa.1.hs20.nai_realm.2.name=example.net",
				"aaa.1.hs20.nai_realm.2.eap_method=21",
				"aaa.1.hs20.nai_realm.2.eap_method.auth.1.id=2",
				"aaa.1.hs20.nai_realm.2.eap_method.auth.1.val=4",
				"aaa.1.hs20.1.roaming_consortium=506f9a",
				"aaa.1.hs20.2.roaming_consortium=001bc504bd",
				"aaa.1.hs20.3gpp.1.mcc=230",
				"aaa.1.hs20.3gpp.1.mnc=01",
				"aaa.1.hs20.friendly_name.1.language=eng",
				"aaa.1.hs20.friendly_name.1.text=openUF Operator",
				"aaa.1.hs20.capab.1.protocol=6",
				"aaa.1.hs20.capab.1.port=80",
				"aaa.1.hs20.capab.1.status=open",
			}
			local lines = {
				"aaa.1.ssid=openuf-eap", "aaa.1.status=enabled", "aaa.1.wpa=2",
				"aaa.1.wpa.key.1.mgmt=WPA-EAP", "aaa.1.wpa.1.pairwise=CCMP",
				"aaa.1.id=2", "aaa.1.auth_cache=enabled",
				"aaa.1.radius.auth.1.ip=192.0.2.10",
				"aaa.1.radius.auth.1.port=1812",
				"aaa.1.radius.auth.1.secret=openufradius",
			}
			for _, l in ipairs(keys) do lines[#lines + 1] = l end
			lines[#lines + 1] = "wireless.1.ssid=openuf-eap"
			lines[#lines + 1] = "wireless.1.parent=radio0"
			lines[#lines + 1] = "radio.1.phyname=radio0"
			lines[#lines + 1] = "radio.1.devname=ath0"
			local sys_cfg = table.concat(lines, "\n") .. "\n"

			local real, calls = string.match, 0
			string.match = function(s, p, ...)
				if type(p) == "string" and p:find("hs20", 1, true) then
					calls = calls + 1
				end
				return real(s, p, ...)
			end
			local ok, rt, vt = pcall(inform._parse_wifi_system_cfg, sys_cfg)
			string.match = real
			if not ok then error(rt, 0) end

			local hs = vt[1].hs20
			assert_true(hs ~= nil, "the hs20 block still parsed")
			assert_eq(#hs.venue_name, 2, "both venue names")
			assert_eq(#hs.nai_realm, 2, "both realms")
			assert_eq(#hs.nai_realm[1].auth, 1, "the first realm's auth pair")
			assert_eq(hs.nai_realm[2].auth[1].id, "2",
				"and the second realm's own, not the first realm's")
			assert_eq(table.concat(hs.roaming_consortium, " "),
				"506f9a 001bc504bd", "both OIs, in index order")
			assert_eq(#hs.cell_net, 1, "the 3GPP cell")
			assert_eq(#hs.friendly_name, 1, "the operator name")
			assert_eq(#hs.conn_capab, 1, "the connection capability")
			-- Two attempts per key at the very most: the indexed shape, then
			-- the roaming_consortium one. Ten scans of the table would be
			-- #keys * 10 or more.
			assert_true(calls <= 2 * #keys, string.format(
				"one index pass, not one per collector (%d matches for %d "
				.. "hs20 keys)", calls, #keys))
		end
	},
	{
		name = "inform packet: a WAN info octet above 9 is hex, not zero-padded decimal",
		fn = function()
			-- "At Capacity" (bit 3) plus "link up" (bits 0-1) is decimal 9 on
			-- the wire; the symmetric-link bit takes it to 10, which hostapd
			-- must see as 0a. Zero-padding the decimal would silently change
			-- the advertised WAN status rather than fail loudly.
			local ucihelper, db = new_apply_env()
			local sys_cfg = table.concat({
				"aaa.1.ssid=corp", "aaa.1.wpa=2",
				"aaa.1.wpa.key.1.mgmt=WPA-EAP",
				"aaa.1.radius.auth.1.ip=192.0.2.10",
				"aaa.1.radius.auth.1.secret=s",
				"aaa.1.hs20.status=enabled",
				"aaa.1.hs20.metrics.status=enabled",
				"aaa.1.hs20.metrics.info=10",
				"aaa.1.hs20.metrics.downlink_speed=0",
				"aaa.1.hs20.metrics.uplink_speed=0",
				"aaa.1.hs20.metrics.downlink_load=0",
				"aaa.1.hs20.metrics.uplink_load=0",
				"aaa.1.hs20.metrics.measurement=0",
				"wireless.1.ssid=corp", "wireless.1.parent=radio0",
				"radio.1.phyname=radio0", "radio.1.devname=ath0",
			}, "\n") .. "\n"
			local rt, vt = inform._parse_wifi_system_cfg(sys_cfg)
			with_stderr(function()
				ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			end)
			local s = db.wireless["openuf_radio0_corp"]
			assert_true(s ~= nil, "vap section created")
			assert_eq(s.hs20_wan_metrics, "0a:0:0:0:0:0", "WAN info in hex")
		end
	},
	{
		name = "inform packet: a Hotspot 2.0 block is dropped on a WLAN that is not WPA-Enterprise",
		fn = function()
			-- hostapd refuses a config with hs20=1 and anything but
			-- WPA2-Enterprise/CCMP, so writing the block out would leave a BSS
			-- that never starts. The controller only offers Passpoint on an
			-- EAP/OSEN WLAN; this pins what happens if that ever changes.
			local sys_cfg = table.concat({
				"aaa.1.ssid=home", "aaa.1.wpa=2", "aaa.1.wpa.key.1.mgmt=WPA-PSK",
				"aaa.1.wpa.psk=hunter22", "aaa.1.hs20.status=enabled",
				"aaa.1.hs20.access_network_type=2",
				"wireless.1.ssid=home", "wireless.1.parent=radio0",
			}, "\n") .. "\n"
			local vap_table
			local logged = with_stderr(function()
				local _
				_, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			end)
			assert_eq(#vap_table, 1, "the WLAN itself is still provisioned")
			assert_nil(vap_table[1].hs20, "but with no hs20 field")
			assert_contains(logged, "not WPA-Enterprise", "and a line says why")
		end
	},
	{
		name = "inform packet: Hotspot 2.0 entries that cannot be expressed are dropped individually",
		fn = function()
			-- Every value here reaches a hostapd config FILE. A control
			-- character would end the line and let the rest be read as further
			-- hostapd options, and a malformed OI or MCC is rejected by hostapd
			-- outright -- so each bad entry is dropped on its own, leaving the
			-- good ones.
			local sys_cfg = table.concat({
				"aaa.1.ssid=corp", "aaa.1.wpa=2",
				"aaa.1.wpa.key.1.mgmt=WPA-EAP",
				"aaa.1.radius.auth.1.ip=192.0.2.10",
				"aaa.1.radius.auth.1.secret=a",
				"aaa.1.hs20.status=enabled",
				"aaa.1.hs20.venue_name.1.lang=eng",
				"aaa.1.hs20.venue_name.1.name=good venue",
				"aaa.1.hs20.venue_name.2.lang=eng",
				"aaa.1.hs20.venue_name.2.name=bad\tvenue",
				"aaa.1.hs20.venue_name.3.lang=english",
				"aaa.1.hs20.venue_name.3.name=bad lang",
				"aaa.1.hs20.1.roaming_consortium=506f9a",
				"aaa.1.hs20.2.roaming_consortium=notahexstring",
				"aaa.1.hs20.3.roaming_consortium=abc",
				"aaa.1.hs20.3gpp.1.mcc=230", "aaa.1.hs20.3gpp.1.mnc=01",
				"aaa.1.hs20.3gpp.2.mcc=23", "aaa.1.hs20.3gpp.2.mnc=01",
				"aaa.1.hs20.nai_realm.1.name=live.example",
				"aaa.1.hs20.nai_realm.1.eap_method=13",
				"aaa.1.hs20.nai_realm.2.status=disabled",
				"aaa.1.hs20.nai_realm.2.name=off.example",
				"aaa.1.hs20.nai_realm.2.eap_method=13",
				"aaa.1.hs20.nai_realm.3.name=norealm.example",
				"aaa.1.hs20.capab.1.protocol=6", "aaa.1.hs20.capab.1.port=80",
				"aaa.1.hs20.capab.1.status=open",
				"aaa.1.hs20.capab.2.protocol=6", "aaa.1.hs20.capab.2.port=81",
				"aaa.1.hs20.capab.2.status=maybe",
				"aaa.1.hs20.metrics.status=enabled",
				"aaa.1.hs20.metrics.info=1",
				"aaa.1.hs20.metrics.downlink_speed=8000",
				"wireless.1.ssid=corp", "wireless.1.parent=radio0",
			}, "\n") .. "\n"
			local _, vt = inform._parse_wifi_system_cfg(sys_cfg)
			local hs = vt[1].hs20
			assert_eq(#hs.venue_name, 1, "only the clean venue name survives")
			assert_eq(hs.venue_name[1].name, "good venue", "and it is the right one")
			assert_eq(table.concat(hs.roaming_consortium, " "), "506f9a",
				"a non-hex and a too-short OI are both dropped")
			assert_eq(#hs.cell_net, 1, "a two-digit MCC is dropped")
			assert_eq(#hs.nai_realm, 1, "a disabled realm and one with no EAP method go")
			assert_eq(hs.nai_realm[1].name, "live.example", "the enabled one stays")
			assert_nil(hs.nai_realm[1].auth, "a realm with no auth parameters has none")
			assert_eq(#hs.conn_capab, 1, "an unknown status word is dropped")
			assert_nil(hs.wan_metrics,
				"WAN metrics are all-or-nothing: one missing field drops the set")
		end
	},
	{
		name = "inform packet: Hotspot 2.0 off leaves no interworking option behind",
		fn = function()
			-- aaa.<n>.hs20.status=disabled is what every non-Passpoint EAP push
			-- carries. The section is rebuilt from scratch on each push, so the
			-- options must simply not be there.
			local ucihelper, db = new_apply_env()
			local function push(on)
				local sys_cfg = table.concat({
					"aaa.1.ssid=corp", "aaa.1.wpa=2",
					"aaa.1.wpa.key.1.mgmt=WPA-EAP",
					"aaa.1.radius.auth.1.ip=192.0.2.10",
					"aaa.1.radius.auth.1.secret=a",
					"aaa.1.hs20.status=" .. (on and "enabled" or "disabled"),
					on and "aaa.1.hs20.access_network_type=2" or "aaa.1.id=2",
					on and "aaa.1.hs20.1.roaming_consortium=506f9a"
						or "aaa.1.hide_ssid=false",
					"wireless.1.ssid=corp", "wireless.1.parent=radio0",
					"radio.1.phyname=radio0", "radio.1.channel=auto",
				}, "\n") .. "\n"
				local rt, vt = inform._parse_wifi_system_cfg(sys_cfg)
				ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
				return db.wireless["openuf_radio0_corp"]
			end
			local s = push(true)
			assert_eq(s.iw_enabled, "1", "on first")
			s = push(false)
			assert_nil(s.iw_enabled, "no iw_enabled left")
			assert_nil(s.hs20, "no hs20 left")
			assert_nil(s.access_network_type, "no access_network_type left")
			assert_nil(s.hostapd_bss_options, "and no raw interworking lines")
		end
	},
	{
		-- aaa.<n>.iapp_key is the wlanconf's x_iapp_key, sent on every
		-- radio's aaa block for the WLAN (seen live from a 10.x UCG Ultra and
		-- the 10.4.57 lab). It is the 802.11r key-holder secret.
		name = "inform packet: aaa.<n>.iapp_key reaches UCI as the r0kh/r1kh key",
		fn = function()
			local key = "00112233445566778899AABBCCDDEEFF"
			local function cfg(k)
				return table.concat({
					"aaa.1.ft.status=enabled", "aaa.1.id=6ab8c7ecc18fc00c5f8f66ed",
					k and ("aaa.1.iapp_key=" .. k) or "aaa.1.status=enabled",
					"aaa.1.ssid=corp", "aaa.1.wpa.1.pairwise=CCMP",
					"aaa.1.wpa.key.1.mgmt=WPA-PSK", "aaa.1.wpa.psk=hunter22",
					"aaa.1.wpa3.support=enabled", "aaa.1.wpa3.transition=enabled",
					"aaa.1.wpa=2",
					"wireless.1.parent=radio0", "wireless.1.ssid=corp",
					"wireless.1.usage=user",
				}, "\n") .. "\n"
			end

			local _, vt = inform._parse_wifi_system_cfg(cfg(key))
			assert_eq(vt[1].iapp_key, key:lower(), "key carried, lowercased")
			for _, bad in ipairs({"0011", key .. "00", "zz" .. key:sub(3)}) do
				local _, bvt = inform._parse_wifi_system_cfg(cfg(bad))
				assert_nil(bvt[1].iapp_key, "malformed key dropped: " .. bad)
			end
			_, vt = inform._parse_wifi_system_cfg(cfg(nil))
			assert_nil(vt[1].iapp_key, "absent key -> nil")

			local ucihelper, db = new_apply_env()
			local rt
			rt, vt = inform._parse_wifi_system_cfg(cfg(key))
			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			local s = db.wireless.openuf_radio0_corp
			assert_true(s ~= nil, "vap section created")
			assert_eq(s.ieee80211r, "1", "FT on")
			assert_eq(s.r0kh and s.r0kh[1], "ff:ff:ff:ff:ff:ff,*," .. key:lower(),
				"r0kh carries the controller's key")
			assert_eq(s.r1kh and s.r1kh[1],
				"00:00:00:00:00:00,00:00:00:00:00:00," .. key:lower(),
				"r1kh carries the controller's key")
		end
	},
	{
		name = "inform packet: wpa3.support without transition is WPA3-only",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "aaa.1.wpa.key.1.mgmt=SAE\n"
				.. "aaa.1.wpa3.support=enabled\naaa.1.wpa3.transition=disabled\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].security, "wpa3", "support without transition -> WPA3 only")
		end
	},
	{
		name = "inform packet: an Enhanced Open WLAN parses as owe",
		fn = function()
			-- Captured on 10.4.57 with radio_caps2 0xB (2026-09-27), trimmed.
			-- The akm is the only marker: no aaa.<n>.wpa, psk or pmf keys.
			local sys_cfg = "aaa.5.devname=ath4\naaa.5.ssid=ouf-owe\naaa.5.hide_ssid=false\n"
				.. "aaa.5.ft.status=disabled\naaa.5.id=6ab8d43fc18fc00c5f8f6756\n"
				.. "aaa.5.wpa.key.1.mgmt=OWE\n"
				.. "wireless.5.devname=ath4\nwireless.5.ssid=ouf-owe\n"
				.. "wireless.5.parent=radio0\nwireless.5.authmode=0\nwireless.5.hide_ssid=false\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(#vap_table, 1, "one vap")
			assert_eq(vap_table[1].security, "owe", "OWE akm -> owe, not open")
			assert_nil(vap_table[1].owe_transition, "no transition without a partner")
		end
	},
	{
		name = "inform packet: an OWE transition pair collapses into one owe_transition vap",
		fn = function()
			-- Captured on 10.4.57 (2026-09-27), trimmed to one radio: the open
			-- half and the hidden OWE half share the SSID and name each other
			-- in owe_devname. OpenWrt builds both BSSes from one section, and
			-- two sections on one radio with one SSID would collapse anyway.
			local sys_cfg = "aaa.5.devname=ath4\naaa.5.ssid=ouf-owe\naaa.5.hide_ssid=false\n"
				.. "aaa.5.id=6ab8d43fc18fc00c5f8f6756\naaa.5.owe_devname=ath6\n"
				.. "wireless.5.devname=ath4\nwireless.5.ssid=ouf-owe\n"
				.. "wireless.5.parent=radio0\nwireless.5.authmode=0\nwireless.5.hide_ssid=false\n"
				.. "aaa.7.devname=ath6\naaa.7.ssid=ouf-owe\naaa.7.hide_ssid=true\n"
				.. "aaa.7.id=6ab8d43fc18fc00c5f8f6756\naaa.7.owe_devname=ath4\n"
				.. "aaa.7.wpa.key.1.mgmt=OWE\n"
				.. "wireless.7.devname=ath6\nwireless.7.ssid=ouf-owe\n"
				.. "wireless.7.parent=radio0\nwireless.7.authmode=0\nwireless.7.hide_ssid=true\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(#vap_table, 1, "the hidden OWE half is not a vap of its own")
			local v = vap_table[1]
			assert_eq(v.security, "owe", "the open half carries the WLAN as owe")
			assert_true(v.owe_transition, "marked for owe_transition")
			assert_false(v.hide_ssid, "the visible half's hide_ssid, not the hidden one's")
			assert_eq(v.wlanconf_id, "6ab8d43fc18fc00c5f8f6756", "id kept")
		end
	},
	{
		name = "inform packet: private pre-shared keys parse into vap.ppsk in wire order",
		fn = function()
			-- Captured on 10.4.57 with wifi_caps 0x10002C (2026-09-27),
			-- trimmed: a key on a VLAN-1 network has no vlanid, and the WLAN's
			-- own wpa.psk is a random passphrase the controller generated.
			local sys_cfg = "aaa.1.devname=ath0\naaa.1.ssid=ouf-ppsk\naaa.1.wpa=2\n"
				.. "aaa.1.id=6ab8f2ae1819ec65363e3257\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.1.wpa.psk=A[fGy>a~#h^o2_50ZcGbfGnb2.Y\"*W9Z\naaa.1.dynamic_vlan=1\n"
				.. "aaa.1.wpa.psk_file.status=enabled\n"
				.. "aaa.1.wpa.psk_file.1.psk=keydefault1\n"
				.. "aaa.1.wpa.psk_file.2.psk=keyvlan20a\naaa.1.wpa.psk_file.2.vlanid=20\n"
				.. "aaa.1.wpa.psk_file.3.psk=keyvlan30a\naaa.1.wpa.psk_file.3.vlanid=30\n"
				.. "aaa.1.wpa.1.pairwise=CCMP\naaa.1.br.devname=br0\n"
				.. "wireless.1.devname=ath0\nwireless.1.ssid=ouf-ppsk\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(#vap_table, 1, "one vap")
			local v = vap_table[1]
			assert_eq(v.security, "wpa2", "still a WPA2 WLAN")
			assert_eq(v.x_passphrase, 'A[fGy>a~#h^o2_50ZcGbfGnb2.Y"*W9Z', "its own key kept")
			assert_false(v.vlan_enabled, "the WLAN itself is untagged")
			assert_eq(#v.ppsk, 3, "three keys")
			assert_eq(v.ppsk[1].key, "keydefault1", "wire order")
			assert_nil(v.ppsk[1].vid, "no vlanid: the VAP's own network")
			assert_eq(v.ppsk[2].vid, 20, "numeric VLAN")
			assert_eq(v.ppsk[3].key, "keyvlan30a", "third key")
			assert_eq(v.ppsk[3].vid, 30, "third VLAN")
		end
	},
	{
		name = "inform packet: a WLAN whose keys come from RADIUS only is skipped, optional kept",
		fn = function()
			-- UID IoT: aaa.<n>.wpa.psk_radius (0/1/2, hostapd's own values).
			-- The push carries no RADIUS server for it, as for Enterprise.
			local function parse(mode)
				local sys_cfg = "aaa.1.ssid=iot\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
					.. "aaa.1.wpa.psk=basepass123\naaa.1.wpa.psk_radius=" .. mode .. "\n"
					.. "wireless.1.ssid=iot\nwireless.1.parent=radio0\n"
				local _, vt = inform._parse_wifi_system_cfg(sys_cfg)
				return vt
			end
			assert_eq(#parse("2"), 0, "required: nobody could join it")
			assert_eq(#parse("1"), 1, "optional: the local key still works")
			assert_eq(#parse("0"), 1, "disabled: an ordinary WLAN")
		end
	},
	{
		name = "inform packet: mesh backhaul entries (uplink station, downlink vwire AP) are never provisioned as user APs",
		fn = function()
			-- Captured live 2026-10-03 (AP2, 10.6.106): a meshing device's push
			-- adds, on the 5 GHz radio, the DOWNLINK `mode=master usage=downlink`
			-- (a hidden WPA2 AP, ssid vwire-<site>, the backhaul PSK) and the
			-- UPLINK `mode=managed usage=uplink` (a 4addr station, ssid
			-- vport-<mac>). Every entry this parser passes becomes an ordinary
			-- AP SSID, so both must be dropped. Wired pushes carry
			-- mode=master/usage=user.
			local sys_cfg = "aaa.1.ssid=user-wlan\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.1.wpa.psk=basepass123\n"
				.. "wireless.1.ssid=user-wlan\nwireless.1.parent=radio0\n"
				.. "wireless.1.mode=master\nwireless.1.usage=user\n"
				-- the uplink station (fxkr's 2015 capture and the 2026 one agree on vport-)
				.. "aaa.2.ssid=vport-ac10076fc670\naaa.2.status=disabled\n"
				.. "wireless.2.ssid=vport-ac10076fc670\nwireless.2.parent=radio1\n"
				.. "wireless.2.mode=managed\nwireless.2.usage=uplink\nwireless.2.wds=enabled\n"
				.. "wireless.2.vport=enabled\nwireless.2.hide_ssid=true\n"
				-- the downlink AP
				.. "aaa.3.ssid=vwire-5f3369181f7fbab5\naaa.3.wpa=2\naaa.3.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.3.wpa.psk=backhaulsecret\naaa.3.hide_ssid=true\n"
				.. "wireless.3.ssid=vwire-5f3369181f7fbab5\nwireless.3.parent=radio1\n"
				.. "wireless.3.mode=master\nwireless.3.usage=downlink\nwireless.3.wds=enabled\n"
				.. "wireless.3.vwire=enabled\nwireless.3.hide_ssid=true\n"
			local _, vt, bh = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(#vt, 1, "only the user WLAN survives")
			assert_eq(vt[1].ssid, "user-wlan", "and it is the user one")
			-- ... and both come back as backhaul entries for backhaul.lua
			assert_eq(#bh, 2, "two backhaul entries")
			local by_role = {}
			for _, e in ipairs(bh) do by_role[e.role] = e end
			assert_eq(by_role.uplink.radio, "radio1", "uplink on the 5 GHz radio")
			assert_eq(by_role.uplink.ssid, "vport-ac10076fc670", "the station's own vport name")
			assert_eq(by_role.downlink.ssid, "vwire-5f3369181f7fbab5", "the downlink beacons the mesh essid")
			assert_eq(by_role.downlink.psk, "backhaulsecret", "with the site PSK from its aaa block")
			assert_true(by_role.downlink.hidden, "hidden")
			-- Either marker alone is enough; an entry without them is untouched.
			local function count(extra)
				local cfg = "aaa.1.ssid=x\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\naaa.1.wpa.psk=basepass123\n"
					.. "wireless.1.ssid=x\nwireless.1.parent=radio0\n" .. extra
				local _, v = inform._parse_wifi_system_cfg(cfg)
				return #v
			end
			assert_eq(count("wireless.1.mode=managed\n"), 0, "mode alone")
			assert_eq(count("wireless.1.usage=uplink\n"), 0, "usage alone")
			assert_eq(count(""), 1, "no markers: an ordinary WLAN")
			assert_eq(count("wireless.1.mode=master\nwireless.1.usage=user\n"), 1, "the wired shape")
		end
	},
	{
		name = "inform packet: the mesh and connectivity blocks are parsed (captured 2026-10-03)",
		fn = function()
			local raw = "# mesh\nmesh.status=enabled\nmesh.version=3\nmesh.essid=vwire-5f3369181f7fbab5\n"
				.. "mesh.psk=0123456789abcdef0123456789abcdef\nmesh.serial1=78:bb:c1:fe:3f:c9\n"
				.. "# connectivity\nconnectivity.status=enabled\nconnectivity.uplink_wds=ath4\n"
				.. "connectivity.uplink_eth=eth0\nconnectivity.uplink_bridge=br0\n"
			local m = inform._parse_mesh_system_cfg(raw)
			assert_true(m.status, "enabled")
			assert_eq(m.version, 3, "version 3")
			assert_eq(m.essid, "vwire-5f3369181f7fbab5", "essid")
			assert_eq(m.psk, "0123456789abcdef0123456789abcdef", "psk")
			assert_eq(m.serial1, "78:bb:c1:fe:3f:c9", "priority-1 parent")
			assert_true(m.connectivity.status, "connectivity on")
			assert_eq(m.connectivity.uplink_wds, "ath4", "the wireless uplink devname")
			assert_eq(m.connectivity.uplink_eth, "eth0", "the wired one")
			local off = inform._parse_mesh_system_cfg("mesh.status=disabled\nconnectivity.status=disabled\n")
			assert_false(off.status, "the wired baseline: disabled")
			assert_nil(inform._parse_mesh_system_cfg("radio.1.channel=auto\n"), "no mesh block at all: nil")
		end
	},
	{
		name = "inform packet: invalid private pre-shared keys are dropped, the rest kept",
		fn = function()
			local function parse(extra, head)
				local sys_cfg = (head or "aaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n")
					.. "aaa.1.ssid=k\naaa.1.wpa.psk=basepass123\n" .. extra
					.. "wireless.1.ssid=k\nwireless.1.parent=radio0\n"
				local _, vt = inform._parse_wifi_system_cfg(sys_cfg)
				return vt[1]
			end
			local on = "aaa.1.wpa.psk_file.status=enabled\n"
			local v = parse(on .. "aaa.1.wpa.psk_file.1.psk=short\n"
				.. "aaa.1.wpa.psk_file.2.psk=goodkey12\naaa.1.wpa.psk_file.2.vlanid=0\n"
				.. "aaa.1.wpa.psk_file.3.psk=goodkey34\naaa.1.wpa.psk_file.3.vlanid=4095\n"
				.. "aaa.1.wpa.psk_file.4.psk=goodkey56\naaa.1.wpa.psk_file.4.vlanid=abc\n"
				.. "aaa.1.wpa.psk_file.5.psk=" .. string.rep("a", 64) .. "\n"
				.. "aaa.1.wpa.psk_file.6.psk=" .. string.rep("z", 64) .. "\n"
				.. "aaa.1.wpa.psk_file.10.psk=goodkey78\naaa.1.wpa.psk_file.10.vlanid=4094\n")
			assert_eq(#v.ppsk, 2, "only the two valid keys survive")
			assert_eq(v.ppsk[1].key, string.rep("a", 64), "64 hex digits is a raw PSK")
			assert_eq(v.ppsk[2].vid, 4094, "index 10 sorts after 5, numerically")
			assert_nil(parse("aaa.1.wpa.psk_file.status=disabled\n"
				.. "aaa.1.wpa.psk_file.1.psk=goodkey12\n").ppsk, "status off: no keys")
			assert_nil(parse("aaa.1.wpa.psk_file.1.psk=goodkey12\n").ppsk,
				"no status: no keys")
			assert_nil(parse(on .. "aaa.1.wpa.psk_file.1.psk=goodkey12\n", "").ppsk,
				"an open WLAN has no keys to add")
			assert_nil(parse(on .. "aaa.1.wpa.psk_file.1.psk=goodkey12\n",
				"aaa.1.wpa.key.1.mgmt=OWE\n").ppsk, "nor has an Enhanced Open one")
		end
	},
	{
		name = "inform packet: owe_devname pointing at a non-OWE vap is not a transition",
		fn = function()
			-- Only a partner that really is OWE makes a pair. Anything else
			-- stays as the wire says, rather than silently dropping a WLAN.
			local sys_cfg = "aaa.1.devname=ath0\naaa.1.ssid=a\naaa.1.owe_devname=ath1\n"
				.. "wireless.1.ssid=a\nwireless.1.parent=radio0\n"
				.. "aaa.2.devname=ath1\naaa.2.ssid=b\n"
				.. "wireless.2.ssid=b\nwireless.2.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(#vap_table, 2, "both kept")
			assert_eq(vap_table[1].security, "open", "still open")
			assert_nil(vap_table[1].owe_transition, "no transition")
		end
	},
	{
		name = "inform packet: a WLAN with no akm is OWE, WEP (skipped) or open, in the firmware's order",
		fn = function()
			local logged = {}
			local function parse(extra)
				local sys_cfg = "aaa.1.ssid=s\n" .. extra
					.. "wireless.1.ssid=s\nwireless.1.parent=radio0\n"
				local real = io.stderr
				io.stderr = {write = function(_, m) logged[#logged + 1] = m end}
				local _, vt = inform._parse_wifi_system_cfg(sys_cfg)
				io.stderr = real
				return vt
			end
			local on, off = "aaa.1.wpa3.support=enabled\n", "aaa.1.wpa3.transition=disabled\n"
			-- The OWE-only reading needs a hostapd with OWE (the same probe
			-- that claims radio_caps2 0x8). Without one the WLAN stays open,
			-- as it was before the rule existed, and says so.
			local o_owe = inform._sysinfo._owe_supported_cache
			inform._sysinfo._owe_supported_cache = false
			local ok_no, err_no = pcall(function()
				local v0 = parse(on .. off)
				assert_eq(#v0, 1, "no OWE in hostapd: still built")
				assert_eq(v0[1].security, "open", "... as the open network it was")
				assert_eq(#logged, 1, "... and logged")
				assert_eq(#parse(on .. off .. "aaa.1.security=wep128\n"), 0,
					"no OWE and WEP: skipped, never open")
			end)
			inform._sysinfo._owe_supported_cache = true
			logged = {}
			local ok_all, err_all = pcall(function()
			if not ok_no then error(err_no, 0) end
			local vt = parse(on .. off)
			assert_eq(#vt, 1, "wpa3.support + transition off: built")
			assert_eq(vt[1].security, "owe", "... as an OWE-only BSS")
			assert_nil(vt[1].owe_transition, "not a transition pair")
			assert_eq(parse(on)[1].security, "open",
				"an absent wpa3.transition counts as on: open, as the firmware does")
			assert_eq(parse(on .. "aaa.1.wpa3.transition=enabled\n")[1].security, "open",
				"transition on: open")
			assert_eq(parse(on .. off .. "aaa.1.security=wep128\n")[1].security, "owe",
				"OWE-only is decided before WEP")
			logged = {}
			assert_eq(#parse("aaa.1.security=wep128\n"), 0, "WEP: skipped, never built open")
			assert_eq(#parse("aaa.1.security=wep64\n"), 0, "wep64 too")
			assert_eq(#logged, 2, "each WEP skip is logged")
			assert_eq(parse("aaa.1.security=open\n")[1].security, "open", "security=open: open")
			assert_eq(parse("aaa.1.security=bogus\n")[1].security, "open",
				"an unknown security value stays open, as the firmware does")
			assert_eq(parse("")[1].security, "open", "no security key at all: open")
			local sae = parse("aaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=SAE\naaa.1.security=wep128\n" .. on .. off)
			assert_eq(#sae, 1, "a key management overrides a stray WEP value")
			assert_eq(sae[1].security, "wpa3", "... and builds the WPA path")
			end)
			inform._sysinfo._owe_supported_cache = o_owe
			if not ok_all then error(err_all, 0) end
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg wpa=2 without any key.mgmt stays wpa2",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].security, "wpa2", "wpa=2, no akm -> wpa2 (unchanged)")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.no2ghz_oui (Band Steering)",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\nwireless.1.no2ghz_oui=enabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].no2ghz_oui, true, "no2ghz_oui=enabled -> true")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.no2ghz_oui=disabled as false",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\nwireless.1.no2ghz_oui=disabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].no2ghz_oui, false, "no2ghz_oui=disabled -> false")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves no2ghz_oui nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].no2ghz_oui, nil, "no no2ghz_oui key -> nil")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg parses wireless.<n>.advertise_ap_name (Show AP Name in Beacon)",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\nwireless.1.advertise_ap_name=enabled\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].advertise_ap_name, true, "advertise_ap_name=enabled -> true")
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg leaves advertise_ap_name nil when absent",
		fn = function()
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local _, vap_table = inform._parse_wifi_system_cfg(sys_cfg)
			assert_eq(vap_table[1].advertise_ap_name, nil, "no advertise_ap_name key -> nil")
		end
	},
	{
		name = "inform packet: handle_response parses resolv.host.1.name and threads it as opts.device_name",
		fn = function()
			local st = sample_state()
			local applied_opts
			inform._ucihelper = {
				apply_config = function(_, _, opts) applied_opts = opts end,
			}
			local orig_usteer = inform._usteer.set_enabled
			inform._usteer.set_enabled = function() end
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
				.. "resolv.host.1.name=Living-Room-AP\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg:gsub("\n", "\\n"))
			inform.handle_response(resp, st, {net = {lan_cpueth = "eth0"}})
			inform._ucihelper = nil
			inform._usteer.set_enabled = orig_usteer
			assert_eq(applied_opts.device_name, "Living-Room-AP", "resolv.host.1.name threaded through as opts.device_name")
		end
	},
	{
		name = "inform packet: handle_response setparam applies WiFi config from system_cfg via ucihelper",
		fn = function()
			local st = sample_state()
			local applied_resp, applied_cfg, applied_opts
			inform._ucihelper = {
				apply_config = function(resp, cfg, opts)
					applied_resp, applied_cfg, applied_opts = resp, cfg, opts
				end,
			}
			local orig_usteer = inform._usteer.set_enabled
			inform._usteer.set_enabled = function() end  -- avoid touching real UCI in this test
			local cfg = {net = {lan_cpueth = "eth0"}}
			local sys_cfg = "radio.1.phyname=radio0\nradio.1.channel=6\nradio.1.txpower=20\n"
				.. "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.wpa.psk=TestPass123\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local resp = ('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg:gsub("\n", "\\n"))
			inform.handle_response(resp, st, cfg)
			inform._ucihelper = nil
			inform._usteer.set_enabled = orig_usteer
			assert_true(applied_resp ~= nil, "ucihelper.apply_config was called")
			assert_eq(#applied_resp.vap_table, 1, "one vap passed through")
			assert_eq(applied_resp.vap_table[1].ssid, "openuf-test", "ssid passed through")
			assert_eq(applied_cfg, cfg, "cfg passed through unchanged")
			assert_false(applied_opts.band_steering_active,
				"band_steering_active false -- no vap has no2ghz_oui enabled")
		end
	},
	{
		-- syswrapper.sh apply-config (U7LR 6.8.2): a failed fast apply falls
		-- back to ONE full provision from the stored system.cfg, and the
		-- cfgversion -- adopted before the apply -- is never taken back.
		-- system_cfg only arrives with a new cfgversion, so a failure dropped
		-- without a retry kept the old WLANs until the next controller change.
		name = "inform packet: a failed WiFi apply is retried once as a full provision, cfgversion kept",
		fn = function()
			local orig_usteer, orig_err = inform._usteer.set_enabled, io.stderr
			inform._usteer.set_enabled = function() end
			local logged = {}
			io.stderr = {write = function(_, s) logged[#logged + 1] = s end}
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\naaa.1.wpa.psk=TestPass123\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			local resp = ('{"_type":"setparam","mgmt_cfg":"cfgversion=abc123\\n","system_cfg":"%s"}')
				:format(sys_cfg:gsub("\n", "\\n"))
			local function run(fail_times)
				local st, calls, inputs = sample_state({cfgversion = "old"}), 0, {}
				inform._ucihelper = {apply_config = function(r)
					calls = calls + 1
					inputs[calls] = r
					if calls <= fail_times then error("uci commit wireless failed") end
				end}
				logged = {}
				inform.handle_response(resp, st, {net = {lan_cpueth = "eth0"}})
				return st, calls, inputs
			end

			local st, calls, inputs = run(1)
			assert_eq(calls, 2, "one failure -> one full-provision retry")
			assert_eq(inputs[2].vap_table[1].ssid, "openuf-test", "the retry applies the same push")
			assert_eq(st.cfgversion, "abc123", "cfgversion adopted, as the firmware does")
			assert_contains(table.concat(logged), "full provision", "the fallback is logged")

			st, calls = run(5)
			assert_eq(calls, 2, "a second failure gives up: no loop")
			assert_eq(st.cfgversion, "abc123", "cfgversion still adopted after both fail")
			assert_contains(table.concat(logged), "failed too", "the give-up is logged")

			st, calls = run(0)
			assert_eq(calls, 1, "a clean apply runs once")
			assert_eq(#logged, 0, "and logs nothing")

			inform._ucihelper = nil
			inform._usteer.set_enabled, io.stderr = orig_usteer, orig_err
		end
	},
	{
		name = "inform packet: handle_response setparam skips ucihelper.apply_config when system_cfg has no WiFi keys",
		fn = function()
			local st = sample_state()
			local called = false
			inform._ucihelper = {
				apply_config = function() called = true end,
			}
			local cfg = {net = {lan_cpueth = "eth0"}}
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.2\\ndhcpc.1.status=enabled\\n"}'
			inform.handle_response(resp, st, cfg)
			inform._ucihelper = nil
			assert_false(called, "apply_config not called without any aaa./wireless./radio. keys")
		end
	},
	{
		name = "inform packet: handle_response setdefault resets state",
		fn = function()
			local st = sample_state({
				authkey  = "aabbccddeeff00112233445566778899",
				adopted  = true,
				use_gcm  = true,
			})
			inform.handle_response('{"_type":"setdefault"}', st)
			assert_false(st.adopted,  "adopted reset to false")
			assert_false(st.use_gcm, "use_gcm reset to false")
			assert_eq(st.authkey, state.DEFAULT_KEY, "authkey reset to default")
		end
	},
	{
		name = "inform packet: handle_response setdefault preserves mac/ip/hostname",
		fn = function()
			-- mac/ip/hostname are populated once at M.run() startup and never
			-- persisted to state.json -- a factory reset must not wipe the
			-- device's live-detected identity mid-run.
			local st = sample_state({adopted = true})
			inform.handle_response('{"_type":"setdefault"}', st)
			assert_eq(st.mac,      "aa:bb:cc:dd:ee:ff", "mac preserved across reset")
			assert_eq(st.ip,       "192.168.1.100",     "ip preserved across reset")
			assert_eq(st.hostname, "testap",            "hostname preserved across reset")
		end
	},
	{
		name = "inform packet: setdefault keeps the inform URL that reached the controller",
		fn = function()
			-- The default names the controller by host name, and an L3
			-- re-adoption over it fails (HTTP 400, "invalid inform_ip").
			local st = sample_state({adopted = true, inform_url = "http://192.0.2.1:8080/inform"})
			inform.handle_response('{"_type":"setdefault"}', st)
			assert_false(st.adopted, "reset")
			assert_eq(st.inform_url, "http://192.0.2.1:8080/inform", "kept in memory")
			assert_eq(inform._state.load().inform_url, "http://192.0.2.1:8080/inform", "and on disk")
		end
	},
	{
		name = "inform packet: handle_response setdefault unlocks bootstrap account when configured",
		fn = function()
			local st = sample_state({adopted = true})
			local calls = {}
			local orig = inform._run_cmd
			inform._run_cmd = function(cmd) calls[#calls + 1] = cmd; return "" end
			inform.handle_response('{"_type":"setdefault"}', st, {config = {bootstrap_adopt_user = "ubnt"}})
			inform._run_cmd = orig
			assert_eq(#calls, 1, "exactly one passwd command issued")
			assert_contains(calls[1], "passwd -u", "unlock command issued")
			assert_contains(calls[1], "ubnt", "unlock command targets ubnt")
		end
	},
	{
		name = "inform packet: handle_response setdefault does nothing when bootstrap account not configured",
		fn = function()
			local st = sample_state({adopted = true})
			local calls = {}
			local orig = inform._run_cmd
			inform._run_cmd = function(cmd) calls[#calls + 1] = cmd; return "" end
			inform.handle_response('{"_type":"setdefault"}', st, {config = {}})
			inform._run_cmd = orig
			assert_eq(#calls, 0, "no passwd command issued when bootstrap_adopt_user unset")
		end
	},
	{
		name = "inform packet: handle_response accepts an upgrade virtually: version recorded, reported, two stage notifs queued",
		fn = function()
			local st = sample_state()
			inform._event_queue = {}
			local resp = '{"_type":"upgrade","version":"8.8.14.20179","url":"http://unifi/fw.bin"}'
			local result = inform.handle_response(resp, st)
			assert_eq(st.upgrade_requested_version, "8.8.14.20179", "version stored")
			assert_eq(st.upgrade_requested_url, "http://unifi/fw.bin", "url stored")
			assert_eq(st.fw_version, "8.8.14.20179", "the offered version is now the reported one")
			assert_true(result, "a follow-up inform carries the new version at once")
			assert_eq(#inform._event_queue, 2, "the two UpgradeReady stages are queued")
			assert_eq(inform._event_queue[1].event_string, "Upgrade", "event_string")
			assert_eq(inform._event_queue[1].up_stage, "FWDownloading", "first stage")
			assert_eq(inform._event_queue[2].up_stage, "FWCheckOK", "second stage")
			assert_eq(inform._fw_version(st, {fw = {ver = "6.8.2.15592"}}), "8.8.14.20179", "build_json reports it over the identity")
			inform._event_queue = {}
		end
	},
	{
		name = "inform packet: an upgrade whose version is not bare M.m.p.build is stored only, as before",
		fn = function()
			local st = sample_state()
			inform._event_queue = {}
			local result = inform.handle_response('{"_type":"upgrade","version":"U6IW.6.6.99","url":"http://unifi/fw.bin"}', st)
			assert_eq(st.upgrade_requested_version, "U6IW.6.6.99", "still recorded")
			assert_eq(st.fw_version, nil, "not reported: the controller would never match it")
			assert_false(result, "no follow-up inform")
			assert_eq(#inform._event_queue, 0, "no stage notifs")
			assert_eq(inform._fw_version(st, {fw = {ver = "6.8.2.15592"}}), "6.8.2.15592", "the identity's version stays")
		end
	},
	{
		name = "inform packet: a setparam's interval moves the cadence like a noop's",
		fn = function()
			local st = sample_state()
			local o_ci = inform._controller_interval
			inform._controller_interval = 30
			inform.handle_response('{"_type":"setparam","interval":7}', st)
			assert_eq(inform._controller_interval, 7, "setparam interval adopted")
			inform.handle_response('{"_type":"setparam"}', st)
			assert_eq(inform._controller_interval, 7, "a setparam without one leaves it")
			inform._controller_interval = o_ci
		end
	},
	{
		name = "inform packet: handle_response upgrade never flashes/reboots",
		fn = function()
			-- state.save() legitimately calls os.execute("mkdir -p ...") --
			-- what must NEVER happen is a sysupgrade/reboot/download command.
			local st = sample_state()
			local orig_execute = os.execute
			local commands = {}
			os.execute = function(cmd, ...)
				commands[#commands + 1] = cmd
				return orig_execute(cmd, ...)
			end
			local ok = pcall(inform.handle_response,
				'{"_type":"upgrade","version":"6.6.99","url":"http://unifi/fw.bin"}', st)
			os.execute = orig_execute
			assert_true(ok, "handle_response did not error")
			for _, cmd in ipairs(commands) do
				assert_true(type(cmd) == "string", "command is a string")
				assert_false(cmd:find("sysupgrade") ~= nil, "no sysupgrade: " .. cmd)
				assert_false(cmd:find("reboot") ~= nil, "no reboot: " .. cmd)
				assert_false(cmd:find("wget") ~= nil or cmd:find("curl") ~= nil,
					"no download command: " .. cmd)
			end
		end
	},
	{
		name = "inform packet: handle_response cmd set-locate sets st.locating",
		fn = function()
			local st = sample_state()
			local result = inform.handle_response('{"_type":"cmd","cmd":"set-locate"}', st)
			assert_true(st.locating, "locating true after set-locate")
			assert_true(result, "re-inform immediately after executing a command (fxkr protocol notes)")
		end
	},
	{
		name = "inform packet: handle_response cmd unset-locate clears st.locating",
		fn = function()
			local st = sample_state({locating = true})
			local result = inform.handle_response('{"_type":"cmd","cmd":"unset-locate"}', st)
			assert_false(st.locating, "locating false after unset-locate")
			assert_true(result, "re-inform immediately after executing a command")
		end
	},
	{
		name = "inform packet: build_json passes the modelmap's hwassign to get_radio_table",
		fn = function()
			-- The knob is documented in USAGE.md and conf.lua and was read by
			-- nothing at all. Pin the whole path, not just get_radio_table's
			-- filtering: hwassign lives at dev.openuf.uap in the modelmap while
			-- build_json only ever receives dev.conf, so a lookup on the wrong
			-- table would leave it just as dead as before while looking wired.
			local seen = "not called"
			inform._ucihelper = {
				get_vap_table   = function() return {} end,
				get_radio_table = function(hwassign) seen = hwassign; return {} end,
			}
			inform.build_json(sample_state(), {
				net = {lan_cpueth = "eth0"},
				uap = {hwassign = {"radio0", "radio1"}},
			})
			inform._ucihelper = nil
			assert_true(type(seen) == "table", "hwassign reached get_radio_table")
			assert_eq(seen[1], "radio0", "first radio name passed through")
			assert_eq(seen[2], "radio1", "second radio name passed through")
		end
	},
	{
		name = "inform packet: build_json passes no hwassign when the modelmap has none",
		fn = function()
			local seen, called = "sentinel", false
			inform._ucihelper = {
				get_vap_table   = function() return {} end,
				get_radio_table = function(hwassign) called = true; seen = hwassign; return {} end,
			}
			inform.build_json(sample_state(), {net = {lan_cpueth = "eth0"}})
			inform._ucihelper = nil
			assert_true(called, "get_radio_table still called")
			assert_nil(seen, "no hwassign -> nil, i.e. report every radio")
		end
	},
	{
		name = "inform packet: handle_response cmd block-sta adds the MAC, persists, reconciles, and deauths",
		fn = function()
			local st = sample_state()
			local reconciled, deauthed, denied
			local order = {}
			inform._firewall = {
				reconcile = function(macs) reconciled = macs end,
				deauth = function(mac, ifnames)
					deauthed = {mac = mac, ifnames = ifnames}; order[#order + 1] = "deauth"
				end,
				hostapd_sockets = function() return "" end, deny_sync = function(macs, bsses)
					denied = {macs = macs, bsses = bsses}; order[#order + 1] = "deny"
					return false
				end,
			}
			inform._ucihelper = bss_mock()
			inform._deny_pending = false
			local result = inform.handle_response(
				'{"_type":"cmd","cmd":"block-sta","mac":"aa:bb:cc:dd:ee:01"}', st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform._ucihelper = nil
			assert_eq(#st.blocked_stas, 1, "one MAC persisted")
			assert_eq(st.blocked_stas[1], "aa:bb:cc:dd:ee:01", "correct MAC persisted")
			assert_eq(#reconciled, 1, "reconcile called with the updated list")
			assert_eq(reconciled[1], "aa:bb:cc:dd:ee:01", "reconcile sees the newly blocked MAC")
			assert_eq(deauthed.mac, "aa:bb:cc:dd:ee:01", "deauth targets the blocked MAC")
			-- Every BSS, not one per radio: the IoT SSID shares radio0 with
			-- the home SSID, and its VLAN netdev folds into its own BSS.
			assert_eq(table.concat(deauthed.ifnames, ","), "phy0-ap0,phy0-ap1,phy1-ap0",
				"deauth issued on every BSS, VLAN netdevs folded into theirs")
			-- The refusal goes into hostapd before the deauth, so the client
			-- has no gap to reassociate in.
			assert_eq(table.concat(denied.macs, ","), "aa:bb:cc:dd:ee:01", "hostapd's deny list gets the MAC")
			assert_eq(table.concat(denied.bsses, ","), "phy0-ap0,phy0-ap1,phy1-ap0", "on every BSS")
			assert_eq(table.concat(order, ","), "deny,deauth", "refused before it is kicked")
			assert_true(result, "re-inform immediately after executing a command")
		end
	},
	{
		name = "inform packet: handle_response cmd block-sta is idempotent for an already-blocked MAC",
		fn = function()
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:01"}})
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform.handle_response('{"_type":"cmd","cmd":"block-sta","mac":"aa:bb:cc:dd:ee:01"}', st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			assert_eq(#st.blocked_stas, 1, "MAC not duplicated")
		end
	},
	{
		name = "inform packet: handle_response cmd unblock-sta removes the MAC and reconciles",
		fn = function()
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:01", "aa:bb:cc:dd:ee:02"}})
			local reconciled, denied
			inform._firewall = {
				reconcile = function(macs) reconciled = macs end,
				deauth = function() end,
				hostapd_sockets = function() return "" end, deny_sync = function(macs) denied = macs; return true end,
			}
			inform._deny_pending = false
			local result = inform.handle_response(
				'{"_type":"cmd","cmd":"unblock-sta","mac":"aa:bb:cc:dd:ee:01"}', st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			assert_eq(table.concat(denied or {}, ","), "aa:bb:cc:dd:ee:02",
				"hostapd's deny list is synced to what is still blocked")
			assert_true(inform._deny_pending, "and looked at again next tick, as deny_sync asked")
			inform._deny_pending = false
			assert_eq(#st.blocked_stas, 1, "one MAC remains")
			assert_eq(st.blocked_stas[1], "aa:bb:cc:dd:ee:02", "the other MAC is untouched")
			assert_eq(#reconciled, 1, "reconcile called with the updated (shorter) list")
			assert_true(result, "re-inform immediately after executing a command")
		end
	},
	{
		name = "inform packet: handle_response cmd kick-sta deauths on every BSS and blocks nothing",
		fn = function()
			-- Client -> Reconnect. A one-shot deauth: the client may come
			-- straight back, so no ledger entry and no nft reconcile.
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:02"}})
			local deauthed, reconciled
			inform._firewall = {
				reconcile = function() reconciled = true end,
				deauth = function(mac, ifnames) deauthed = {mac = mac, ifnames = ifnames} end,
			}
			inform._ucihelper = bss_mock()
			local result = inform.handle_response(
				'{"_type":"cmd","cmd":"kick-sta","mac":"aa:bb:cc:dd:ee:01"}', st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform._ucihelper = nil
			assert_true(deauthed ~= nil, "kick-sta deauthenticates")
			assert_eq(deauthed.mac, "aa:bb:cc:dd:ee:01", "deauth targets the kicked MAC")
			assert_eq(table.concat(deauthed.ifnames, ","), "phy0-ap0,phy0-ap1,phy1-ap0",
				"deauth issued on every BSS")
			assert_eq(reconciled, nil, "a kick does not touch the block table")
			assert_eq(#st.blocked_stas, 1, "a kick adds nothing to the block ledger")
			assert_true(result, "re-inform immediately after executing a command")
		end
	},
	{
		name = "inform packet: handle_response cmd kick-sta without a mac is a safe no-op",
		fn = function()
			local st = sample_state()
			local deauthed = false
			inform._firewall = { reconcile = function() end, deauth = function() deauthed = true end }
			inform._ucihelper = bss_mock()
			local result = inform.handle_response('{"_type":"cmd","cmd":"kick-sta"}', st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform._ucihelper = nil
			assert_eq(deauthed, false, "nothing to deauth without a mac")
			assert_true(result, "still re-informs")
		end
	},
	{
		name = "inform packet: handle_response cmd block-sta without a mac field is a safe no-op",
		fn = function()
			local st = sample_state()
			local called = false
			inform._firewall = {
				reconcile = function() called = true end,
				deauth = function() called = true end,
			}
			inform.handle_response('{"_type":"cmd","cmd":"block-sta"}', st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			assert_true(st.blocked_stas == nil, "state untouched without a mac field in the command")
			assert_false(called, "firewall not touched without a mac field")
		end
	},
	{
		name = "inform packet: authorize-guest / unauthorize-guest drive the guest ledger",
		fn = function()
			local st = sample_state()
			local saved = 0
			local save = inform._state.save
			inform._state.save = function() saved = saved + 1 end
			local ok, err = pcall(function()
				local r = inform.handle_response(
					'{"_type":"cmd","cmd":"authorize-guest","mac":"AA:BB:CC:DD:EE:01"}', st)
				assert_true(r, "re-inform so the controller sees authorized at once")
				assert_not_nil(st.guest_authorized["aa:bb:cc:dd:ee:01"], "recorded, lowercased")
				assert_eq(saved, 1, "persisted")
				inform.handle_response('{"_type":"cmd","cmd":"authorize-guest","mac":"x;reboot"}', st)
				inform.handle_response('{"_type":"cmd","cmd":"authorize-guest"}', st)
				local n = 0
				for _ in pairs(st.guest_authorized) do n = n + 1 end
				assert_eq(n, 1, "a malformed or missing mac records nothing")
				inform.handle_response(
					'{"_type":"cmd","cmd":"unauthorize-guest","mac":"aa:bb:cc:dd:ee:01"}', st)
				assert_eq(next(st.guest_authorized), nil, "unauthorize-guest drops it")
			end)
			inform._state.save = save
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: the guest ledger is capped, oldest authorization first",
		fn = function()
			local st = sample_state({guest_authorized = {}})
			local max = inform.GUEST_LEDGER_MAX
			for i = 1, max do
				st.guest_authorized[("02:00:00:00:%02x:%02x"):format(math.floor(i / 256), i % 256)] = 1000 + i
			end
			inform._guest_authorize(st, "aa:bb:cc:dd:ee:01", true)
			local n = 0
			for _ in pairs(st.guest_authorized) do n = n + 1 end
			assert_eq(n, max, "held at the cap")
			assert_eq(st.guest_authorized["02:00:00:00:00:01"], nil, "the oldest went")
			assert_not_nil(st.guest_authorized["aa:bb:cc:dd:ee:01"], "the new one stays")
		end
	},
	{
		name = "inform packet: system_cfg records the portal WLANs; portal off clears them",
		fn = function()
			-- Shape from the 10.4.57 lab capture (PROTOCOL-VALIDATION.md,
			-- "Guest portal"): wireless.<n>.is_guest per WLAN, one
			-- redirector.status for the site, "disabled" when off.
			local function push(st, portal)
				local sys = "aaa.1.id=w1\nwireless.1.ssid=g\nwireless.1.parent=wifi0\n"
					.. "wireless.1.is_guest=true\naaa.2.id=w2\nwireless.2.ssid=h\n"
					.. "wireless.2.parent=wifi0\nwireless.2.is_guest=false\n"
					.. "redirector.status=" .. portal .. "\n"
				inform.handle_response('{"_type":"setparam","system_cfg":"' .. sys .. '"}',
					st, {net = {lan_cpueth = "eth0"}})
			end
			local st = sample_state()
			push(st, "enabled")
			assert_true(st.guest_wlans.w1, "the guest WLAN needs the portal")
			assert_eq(st.guest_wlans.w2, nil, "the other WLAN does not")
			push(st, "disabled")
			assert_eq(next(st.guest_wlans), nil, "portal off: no WLAN needs it")
		end
	},
	{
		name = "inform packet: setparam blocked_sta replaces the ledger, reconciles, deauths only new MACs",
		fn = function()
			-- The wire form captured from 10.4.57: the site's blocked
			-- clients joined with "\n", beside system_cfg/mgmt_cfg.
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:01", "aa:bb:cc:dd:ee:09"}})
			local reconciled, deauthed, denied = nil, {}, nil
			inform._firewall = {
				reconcile = function(macs) reconciled = macs end,
				deauth = function(mac, ifnames) deauthed[#deauthed + 1] = mac .. "@" .. table.concat(ifnames, ",") end,
				hostapd_sockets = function() return "" end, deny_sync = function(macs) denied = table.concat(macs, ","); return false end,
			}
			inform._ucihelper = bss_mock()
			inform._deny_pending = false
			local result = inform.handle_response(cjson.encode({_type = "setparam",
				blocked_sta = "aa:bb:cc:dd:ee:01\nAA:BB:CC:DD:EE:02"}), st)
			assert_eq(denied, "aa:bb:cc:dd:ee:01,aa:bb:cc:dd:ee:02", "hostapd's deny list follows the new list")
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform._ucihelper = nil
			assert_eq(table.concat(st.blocked_stas, ","), "aa:bb:cc:dd:ee:01,aa:bb:cc:dd:ee:02",
				"ledger is the controller's list, lowercased; a MAC it dropped is gone")
			assert_eq(table.concat(reconciled, ","), "aa:bb:cc:dd:ee:01,aa:bb:cc:dd:ee:02",
				"nft rebuilt from the new list")
			assert_eq(table.concat(deauthed, " "), "aa:bb:cc:dd:ee:02@phy0-ap0,phy0-ap1,phy1-ap0",
				"only the newly blocked MAC is deauthed, on every BSS")
			assert_false(result, "a plain setparam does not re-inform")
		end
	},
	{
		name = "inform packet: a fresh start looks at hostapd's deny lists once even with nothing blocked",
		fn = function()
			-- An unblock that happened while openUF was down (state.json
			-- edited, a reset) leaves hostapd refusing the MAC: the first
			-- tick cleans it up.
			local fresh = dofile("openuf/inform.lua")
			assert_true(fresh._deny_pending, "pending from the start")
		end
	},
	{
		name = "inform packet: _block_resync syncs hostapd every tick only while a sync is pending",
		fn = function()
			-- hostapd's deny list is runtime-only. While a sync has not
			-- settled (a BSS that did not answer, a change to read back) it
			-- runs every tick, also once the ledger is empty, until a pass
			-- finds nothing left to clean.
			local calls, answer, now = {}, true, 1000
			local real_time = inform._time
			inform._time = function() return now end
			inform._firewall = {reconcile = function() end, deauth = function() end,
				hostapd_sockets = function() return "s" end,
				deny_sync = function(macs, bsses)
					calls[#calls + 1] = table.concat(macs, ",") .. "@" .. table.concat(bsses, ",")
					return answer
				end}
			inform._ucihelper = bss_mock()
			inform._deny_at, inform._deny_socks, inform._deny_settle = nil, nil, nil
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:01"}})
			inform._deny_pending = false
			assert_true(inform._block_resync(st), "first look: synced")
			assert_eq(calls[1], "aa:bb:cc:dd:ee:01@phy0-ap0,phy0-ap1,phy1-ap0", "on every BSS")
			assert_true(inform._block_resync(st), "that pass asked for another: synced the same second")
			st.blocked_stas = {}
			assert_true(inform._block_resync(st), "empty but pending from the last pass: synced")
			answer = false
			assert_true(inform._block_resync(st), "still pending (that pass changed something): synced")
			assert_false(inform._block_resync(st), "a clean pass: nothing more to do")
			now = now + 3600
			assert_false(inform._block_resync(st), "nothing blocked, nothing pending: never")
			assert_eq(#calls, 4, "no call once clean")
			inform._time = real_time
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform._ucihelper = nil
		end
	},
	{
		name = "inform packet: a settled block is re-checked once a minute, or at once when a hostapd socket is replaced",
		fn = function()
			local n, now, socks = 0, 1000, "/var/run/hostapd/phy0-ap0=11"
			local real_time = inform._time
			inform._time = function() return now end
			inform._firewall = {reconcile = function() end, deauth = function() end,
				hostapd_sockets = function() return socks end,
				deny_sync = function() n = n + 1; return false end}
			inform._ucihelper = bss_mock()
			inform._deny_at, inform._deny_socks, inform._deny_settle = nil, nil, nil
			inform._deny_pending = false
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:01"}})
			assert_true(inform._block_resync(st), "first look")
			for _, dt in ipairs({15, 30, 59}) do
				now = 1000 + dt
				assert_false(inform._block_resync(st), "settled: not at +" .. dt .. " s")
			end
			now = 1060
			assert_true(inform._block_resync(st), "DENY_INTERVAL later: again")
			assert_eq(n, 2, "two syncs in a minute of ticks")
			-- A hostapd restart, or a BSS torn down and rebuilt, threw the
			-- runtime list away; its control socket is a new one.
			now = 1075
			socks = "/var/run/hostapd/phy0-ap0=12"
			assert_true(inform._block_resync(st), "a replaced socket: at once")
			now = 1090
			assert_false(inform._block_resync(st), "and settled again after")
			now = 1000
			assert_true(inform._block_resync(st), "a clock stepped back: looked at, not skipped for an hour")
			assert_eq(n, 4, "no other syncs")
			inform._time = real_time
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform._ucihelper = nil
		end
	},
	{
		name = "inform packet: after openUF's own wifi reload the deny list is checked every tick for DENY_SETTLE",
		fn = function()
			-- `wifi reload` lands asynchronously and can reload a BSS in
			-- place, keeping its socket: a clean sync the tick after the push
			-- may have read the list before hostapd dropped it.
			local n, now = 0, 2000
			local real_time = inform._time
			inform._time = function() return now end
			inform._firewall = {reconcile = function() end, deauth = function() end,
				hostapd_sockets = function() return "s" end,
				deny_sync = function() n = n + 1; return false end}
			inform._ucihelper = bss_mock()
			inform._deny_at, inform._deny_socks, inform._deny_settle = nil, nil, nil
			inform._deny_pending = false
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:01"}})
			assert_true(inform._block_resync(st), "first look")
			inform._deny_reloaded()
			for _, dt in ipairs({0, 15, 30, 59}) do
				now = 2000 + dt
				assert_true(inform._block_resync(st), "within the settle window: +" .. dt .. " s")
			end
			now = 2060
			assert_false(inform._block_resync(st), "window over, and the last sync was 1 s ago")
			now = 2119
			assert_true(inform._block_resync(st), "back to once a minute")
			inform._deny_reloaded()          -- settle until 2179
			now = 1000                       -- a clock stepped back 1119 s
			assert_true(inform._block_resync(st), "stepped back: one look")
			now = 1010
			assert_false(inform._block_resync(st), "but the window is not stretched over the step")
			inform._time = real_time
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform._ucihelper = nil
		end
	},
	{
		name = "inform packet: a WiFi push and a Forget open the deny-sync settle window",
		fn = function()
			local real_time = inform._time
			inform._time = function() return 5000 end
			inform._deny_settle = nil
			local orig = inform._usteer.set_enabled
			inform._usteer.set_enabled = function() end
			inform._ucihelper = {apply_config = function() end}
			local sys_cfg = "aaa.1.ssid=openuf-test\naaa.1.wpa=2\n"
				.. "wireless.1.ssid=openuf-test\nwireless.1.parent=radio0\n"
			inform.handle_response(('{"_type":"setparam","system_cfg":"%s"}'):format(sys_cfg),
				sample_state(), {net = {lan_cpueth = "eth0"}})
			assert_eq(inform._deny_settle, 5000 + inform.DENY_SETTLE, "the push ran wifi reload")
			inform._deny_settle = nil
			inform._ucihelper = {forget = function() end}
			inform._forget_controller()
			assert_eq(inform._deny_settle, 5000 + inform.DENY_SETTLE, "so did the Forget")
			inform._usteer.set_enabled = orig
			inform._deny_settle = nil
			inform._ucihelper = nil
			inform._time = real_time
		end
	},
	{
		name = "inform packet: setparam blocked_sta \"\" clears every block",
		fn = function()
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:01"}})
			local reconciled, deauthed = nil, false
			inform._firewall = {
				reconcile = function(macs) reconciled = macs end,
				deauth = function() deauthed = true end,
			}
			inform.handle_response('{"_type":"setparam","blocked_sta":""}', st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			assert_eq(#st.blocked_stas, 0, "present-but-empty means nothing is blocked")
			assert_eq(#reconciled, 0, "nft set emptied")
			assert_false(deauthed, "unblocking deauths nobody")
		end
	},
	{
		name = "inform packet: setparam without blocked_sta leaves the ledger alone",
		fn = function()
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:01"}})
			local called = false
			inform._firewall = {
				reconcile = function() called = true end,
				deauth = function() called = true end,
			}
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"cfgversion=abc"}', st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			assert_eq(table.concat(st.blocked_stas, ","), "aa:bb:cc:dd:ee:01", "absent is not empty")
			assert_false(called, "firewall untouched")
		end
	},
	{
		name = "inform packet: setparam blocked_sta with the same set does not rebuild nft",
		fn = function()
			-- Every config push carries the list: reconcile drops and
			-- recreates the table, so an unchanged list must not touch it.
			local st = sample_state({blocked_stas = {"aa:bb:cc:dd:ee:02", "aa:bb:cc:dd:ee:01"}})
			local called = false
			inform._firewall = {
				reconcile = function() called = true end,
				deauth = function() called = true end,
			}
			inform.handle_response(cjson.encode({_type = "setparam",
				blocked_sta = "aa:bb:cc:dd:ee:01\naa:bb:cc:dd:ee:02\naa:bb:cc:dd:ee:01"}), st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			assert_false(called, "same set in another order (with a duplicate) is a no-op")
			assert_eq(#st.blocked_stas, 2, "ledger kept")
		end
	},
	{
		name = "inform packet: setparam blocked_sta skips malformed entries",
		fn = function()
			local st = sample_state()
			local reconciled
			inform._firewall = {
				reconcile = function(macs) reconciled = macs end,
				deauth = function() end,
			}
			inform._ucihelper = bss_mock()
			inform.handle_response(cjson.encode({_type = "setparam",
				blocked_sta = "aa:bb:cc:dd:ee:01\n\nnot-a-mac\naa:bb:cc:dd:ee:0;reboot\n aa:bb:cc:dd:ee:03 \n"}), st)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			inform._ucihelper = nil
			assert_eq(table.concat(st.blocked_stas, ","), "aa:bb:cc:dd:ee:01,aa:bb:cc:dd:ee:03",
				"only well-formed MACs kept (surrounding whitespace trimmed)")
			assert_eq(table.concat(reconciled, ","), "aa:bb:cc:dd:ee:01,aa:bb:cc:dd:ee:03",
				"nft sees the same list")
		end
	},
	{
		name = "inform packet: handle_response cmd re-informs immediately even for unhandled commands",
		fn = function()
			local st = sample_state()
			local result = inform.handle_response('{"_type":"cmd","cmd":"mfi-output"}', st)
			assert_true(result, "re-inform immediately regardless of which command was received")
		end
	},
	{
		name = "inform packet: handle_response cmd spectrum-scan queues a sweep; the heartbeat runs it and reports every width's rows",
		fn = function()
			local st = sample_state()
			-- Save/restore everything this test stubs: these are module-level
			-- seams, and leaking them would make any later build_json/
			-- radio_stats test silently run against this test's fixtures.
			local orig_uci, orig_stats = inform._ucihelper, inform._sysinfo.radio_stats
			local orig_cache, orig_freqs = inform._spectrum_cache, inform._sysinfo.phy_frequencies
			inform._spectrum_cache, inform._scan_jobs, inform._pending_notif = {}, {}, nil
			inform._sysinfo.phy_frequencies = function() return nil end  -- no list: one sweep
			local popens = {}
			inform._ucihelper = {
				get_radio_table = function()
					return { { name = "radio0", radio = "ng", channel = "6", ht = "HT40" } }
				end,
				get_ifname_for_radio = function() return "wlan0" end,
				_popen = function(cmd) popens[#popens + 1] = cmd; return "scan-ok\n" end,
			}
			inform._sysinfo.radio_stats = function()
				return {
					{ freq = 2437, noise = -95, channel_time = 5000, channel_time_busy = 1850,
					  channel_time_rx = 1000, channel_time_tx = 500 },
					{ freq = 2412, noise = -90, channel_time = 100,  channel_time_busy = 12,
					  channel_time_rx = 2, channel_time_tx = 0 },
					-- never visited: a bare frequency line, no counters
					{ freq = 2462, noise = -91 },
				}
			end

			local ok, err = pcall(function()
				local result = inform.handle_response('{"_type":"cmd","cmd":"spectrum-scan"}', st)
				assert_true(result, "re-inform immediately after executing a command")
				-- The command only queues: nothing has gone on the air yet.
				assert_eq(#popens, 0, "no sweep inside the dispatch -- a sweep in one go silenced the radio for seconds")
				assert_eq(#inform._scan_jobs, 1, "one job for the one radio")
				assert_true(inform._scan_job_active("spectrum-scan"), "spectrum_scanning reads true meanwhile")
				assert_false(inform._scan_job_active("quick-scan"), "but not quickscan_scanning")
				-- The heartbeat runs it.
				assert_true(inform._scan_job_tick(), "a chunk ran")
				assert_eq(#popens, 1, "one sweep")
				-- Forced: ap-force guards against a driver that refuses to
				-- scan on a beaconing AP (ours do not; see inform._force_scan),
				-- and its exit status is what is judged. No channel list could
				-- be read, so it is the whole band, as the 11k path always was.
				assert_contains(popens[1], "iw dev wlan0 scan ap-force >/dev/null", "forced, whole band")
				assert_eq(#inform._scan_jobs, 0, "a whole-band sweep is one chunk: job done")
				assert_false(inform._scan_job_active("spectrum-scan"), "and the flag drops")

				local cached = inform._spectrum_cache.radio0
				assert_true(cached ~= nil, "the sweep populates _spectrum_cache for the radio")
				assert_true(cached.scanned_at ~= nil, "the sweep's time is kept, for the age the payload reports")
				assert_eq(#cached.table, 4, "two measured channels x the two 2.4 GHz widths; the unvisited one is left out")
				local r20, r40 = cached.table[1], cached.table[2]
				assert_eq(r20.channel, 6, "channel derived from 2437MHz")
				assert_eq(r20.width, 20, "a 20 MHz row first")
				assert_eq(r20.center_freq, 2437, "a 20 MHz block is the channel itself")
				assert_eq(r20.utilization, 37, "utilization = channel_time_busy/channel_time * 100")
				assert_eq(r20.interference, 7, "interference = (busy - rx - tx)/channel_time * 100, a percentage")
				assert_eq(r40.width, 40, "then the 40 MHz row for the same channel")
				assert_eq(r40.center_freq, 2447, "channel 6 pairs upward (HT40+): centre 2447")
				assert_eq(r40.utilization, 37, "the row carries its own channel's figures; the view averages a block")
				assert_eq(cached.table[3].channel, 1, "the second measured channel")
				-- The event the controller dates the sweep by.
				local ev = inform._pending_notif
				assert_true(ev ~= nil, "a finished chunk queues one EVT_AP_QuickScanEvent")
				assert_eq(ev.event_string, "EVT_AP_QuickScanEvent", "the handler's name")
				assert_eq(ev.radio .. "/" .. ev.radio_name, "ng/radio0", "the radio")
				assert_eq(ev.channel .. "/" .. ev.width, "6/20", "one 20 MHz row")
				assert_eq(ev.utilization, 37, "its utilization")
				assert_eq(ev.interference, 7, "its interference")
				assert_false(inform._scan_job_tick(), "queue drained: nothing more to run")
			end)
			inform._ucihelper, inform._sysinfo.radio_stats = orig_uci, orig_stats
			inform._spectrum_cache, inform._sysinfo.phy_frequencies = orig_cache, orig_freqs
			inform._scan_jobs, inform._pending_notif = {}, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a refused spectrum sweep is logged and still reports the survey it has",
		fn = function()
			local st = sample_state()
			local orig_uci, orig_stats = inform._ucihelper, inform._sysinfo.radio_stats
			local orig_cache, orig_stderr, orig_freqs = inform._spectrum_cache, io.stderr, inform._sysinfo.phy_frequencies
			inform._spectrum_cache, inform._scan_jobs, inform._pending_notif = {}, {}, nil
			inform._sysinfo.phy_frequencies = function() return nil end
			local logged = {}
			io.stderr = {write = function(_, ...)
				for _, v in ipairs({...}) do logged[#logged + 1] = tostring(v) end
			end}
			inform._ucihelper = {
				get_radio_table = function() return { { name = "radio0", radio = "ng", channel = "6", ht = "HT20" } } end,
				get_ifname_for_radio = function() return "wlan0" end,
				_popen = function() return "" end,   -- iw failed: no scan-ok
			}
			inform._sysinfo.radio_stats = function()
				return { { freq = 2437, noise = -95, channel_time = 100, channel_time_busy = 10 } }
			end
			local ok, err = pcall(function()
				assert_true(inform.handle_response('{"_type":"cmd","cmd":"spectrum-scan"}', st), "re-informs")
				assert_true(inform._scan_job_tick(), "the chunk ran")
			end)
			local cached = inform._spectrum_cache.radio0
			inform._ucihelper, inform._sysinfo.radio_stats = orig_uci, orig_stats
			inform._spectrum_cache, io.stderr, inform._sysinfo.phy_frequencies = orig_cache, orig_stderr, orig_freqs
			inform._scan_jobs, inform._pending_notif = {}, nil
			assert_true(ok, tostring(err))
			assert_contains(table.concat(logged), "spectrum-scan: iw refused to scan wlan0",
				"the refusal is visible, not silent")
			assert_true(cached ~= nil and #cached.table == 2, "the operating channel is still reported, at both widths")
			assert_eq(cached.table[1].utilization, 10, "from the counters it has")
			assert_nil(cached.table[1].interference, "no rx/tx counters: no interference figure rather than a guess")
		end
	},
	{
		name = "inform packet: the scan cmd sweeps the named radio, a frequency's band, or everything",
		fn = function()
			local st = sample_state()
			local orig_uci, orig_scan, orig_stderr = inform._ucihelper, inform._spectrum_scan, io.stderr
			local swept, logged = {}, {}
			io.stderr = {write = function(_, ...)
				for _, v in ipairs({...}) do logged[#logged + 1] = tostring(v) end
			end}
			inform._ucihelper = {
				get_radio_table = function()
					return {{name = "radio0", radio = "ng"}, {name = "radio1", radio = "na"}}
				end,
			}
			inform._spectrum_scan = function(_, band, who)
				swept[#swept + 1] = tostring(band) .. "/" .. tostring(who)
				return 1
			end
			local ok, err = pcall(function()
				assert_true(inform.handle_response('{"_type":"cmd","cmd":"scan","type":"active","mode":"sync","radio_name":"radio0"}', st),
					"re-inform right after the cmd")
				assert_true(inform.handle_response('{"_type":"cmd","cmd":"scan","type":"passive","mode":"sync","freq":"5180"}', st),
					"a frequency picks its band")
				assert_true(inform.handle_response('{"_type":"cmd","cmd":"scan","type":"active","mode":"sync"}', st),
					"nothing named: every radio")
				assert_true(inform.handle_response('{"_type":"cmd","cmd":"scan","radio_name":"radio9"}', st),
					"an unknown radio still re-informs")
				assert_eq(table.concat(swept, " "), "ng/scan na/scan nil/scan",
					"the named radio's band, the frequency's band, then all radios; the unknown radio swept nothing")
				assert_true(table.concat(logged):find("unknown radio radio9", 1, true) ~= nil, "and said so")
				assert_nil(inform._unhandled.entry("cmd", "scan"), "scan is handled, not ledgered")
			end)
			inform._ucihelper, inform._spectrum_scan, io.stderr = orig_uci, orig_scan, orig_stderr
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: quick-scan sweeps the requested band only, scan_band the named one, unknown bands nothing",
		fn = function()
			local st = sample_state()
			local orig_uci, orig_stats = inform._ucihelper, inform._sysinfo.radio_stats
			local orig_cache, orig_stderr, orig_freqs = inform._spectrum_cache, io.stderr, inform._sysinfo.phy_frequencies
			inform._spectrum_cache, inform._scan_jobs, inform._pending_notif = {}, {}, nil
			inform._sysinfo.phy_frequencies = function() return nil end
			local logged, popens = {}, {}
			io.stderr = {write = function(_, ...)
				for _, v in ipairs({...}) do logged[#logged + 1] = tostring(v) end
			end}
			inform._ucihelper = {
				get_radio_table = function()
					return {
						{ name = "radio0", radio = "ng", channel = "6",  ht = "HT40" },
						{ name = "radio1", radio = "na", channel = "36", ht = "HE160" },
					}
				end,
				get_ifname_for_radio = function(name) return name == "radio0" and "wlan0" or "wlan1" end,
				_popen = function(cmd) popens[#popens + 1] = cmd; return "scan-ok\n" end,
			}
			inform._sysinfo.radio_stats = function(ifname)
				if ifname == "wlan1" then
					return {
						{ freq = 5180, channel_time = 1000, channel_time_busy = 300, channel_time_rx = 100, channel_time_tx = 50 },
						{ freq = 5745, channel_time = 1000, channel_time_busy = 100, channel_time_rx = 0,   channel_time_tx = 0 },
					}
				end
				return { { freq = 2437, channel_time = 1000, channel_time_busy = 100, channel_time_rx = 10, channel_time_tx = 10 } }
			end
			local ok, err = pcall(function()
				-- The controller's own encoding: band index 1 = 5 GHz, width in MHz.
				assert_true(inform.handle_response('{"_type":"cmd","cmd":"quick-scan","scan-band":1,"scan-bw":80}', st),
					"re-inform right after queueing")
				assert_eq(#inform._scan_jobs, 1, "one job")
				assert_eq(inform._scan_jobs[1].ifname, "wlan1", "for the 5 GHz radio only")
				assert_true(inform._scan_job_active("quick-scan"), "quickscan_scanning true meanwhile")
				assert_true(inform._scan_job_tick(), "swept")
				assert_eq(#popens, 1, "one sweep")
				assert_contains(popens[1], "iw dev wlan1 scan ap-force", "on the 5 GHz radio only")
				assert_nil(inform._spectrum_cache.radio0, "the 2.4 GHz radio was not touched")
				assert_false(inform._scan_job_active("quick-scan"), "done: the flag drops")
				local t = inform._spectrum_cache.radio1.table
				assert_eq(#t, 8, "two channels x the four 5 GHz widths")
				local centres = {}
				for _, r in ipairs(t) do
					if r.channel == 36 then centres[r.width] = r.center_freq end
				end
				assert_eq(centres[20], 5180, "36 @20: itself")
				assert_eq(centres[40], 5190, "36 @40: 36+40 block")
				assert_eq(centres[80], 5210, "36 @80: 36-48 block")
				assert_eq(centres[160], 5250, "36 @160: 36-64 block")
				local upper = {}
				for _, r in ipairs(t) do
					if r.channel == 149 then upper[r.width] = r.center_freq end
				end
				assert_eq(upper[40], 5755, "149 @40: the upper run is aligned from 5745, not from 5180")
				assert_eq(upper[80], 5775, "149 @80: 149-161 block")
				assert_eq(upper[160], 5815, "149 @160: 149-177 block")
				assert_eq(t[1].utilization, 30, "busy 300/1000")
				assert_eq(t[1].interference, 15, "(300-100-50)/1000")
				local ev = inform._pending_notif
				assert_true(ev ~= nil and ev.radio_name == "radio1", "the quick-scan's event names its radio")
				assert_eq(ev.channel .. "/" .. ev.width, "36/20", "one row of the sweep")
				inform._pending_notif = nil

				-- Radio AI's own verb names the band in words; it is tracked by
				-- the controller's `scanning` flag and gets no event.
				assert_true(inform.handle_response('{"_type":"cmd","cmd":"scan_band","band":"ng"}', st), "re-inform")
				assert_true(inform._scan_job_tick(), "swept")
				assert_eq(#popens, 2, "a second sweep")
				assert_contains(popens[2], "iw dev wlan0 scan ap-force", "on the 2.4 GHz radio")
				assert_eq(#inform._spectrum_cache.radio0.table, 2, "its survey at both 2.4 GHz widths")
				assert_nil(inform._pending_notif, "no event for a Radio AI neighbour sweep")

				-- A band this device cannot map sweeps nothing and says so.
				assert_true(inform.handle_response('{"_type":"cmd","cmd":"quick-scan","scan-band":7,"scan-bw":20}', st), "still re-informs")
				assert_eq(#inform._scan_jobs, 0, "no job for an unknown band")
				assert_contains(table.concat(logged), "quick-scan: unknown scan-band 7", "logged")
			end)
			inform._ucihelper, inform._sysinfo.radio_stats = orig_uci, orig_stats
			inform._spectrum_cache, io.stderr, inform._sysinfo.phy_frequencies = orig_cache, orig_stderr, orig_freqs
			inform._scan_jobs, inform._pending_notif = {}, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a sweep runs in chunks of SCAN_CHUNK_CHANNELS, one per heartbeat, with an event per chunk",
		fn = function()
			-- 2026-10-03: a Quick Scan from Channel AI emptied the house -- a
			-- 25-channel sweep in one go is ~3 s without beacons on an AP radio,
			-- every client gave up, and Radio AI had asked every AP at once.
			local st = sample_state()
			local orig_uci, orig_stats = inform._ucihelper, inform._sysinfo.radio_stats
			local orig_cache, orig_freqs = inform._spectrum_cache, inform._sysinfo.phy_frequencies
			inform._spectrum_cache, inform._scan_jobs, inform._pending_notif = {}, {}, nil
			local popens, visited = {}, {}
			inform._ucihelper = {
				get_radio_table = function()
					return {
						{ name = "radio0", radio = "ng", channel = "6",  ht = "HT40" },
						{ name = "radio1", radio = "na", channel = "36", ht = "HE160" },
					}
				end,
				get_ifname_for_radio = function(name) return name == "radio0" and "wlan0" or "wlan1" end,
				-- The sweep marks its channels visited, as the real survey would.
				_popen = function(cmd)
					popens[#popens + 1] = cmd
					for f in cmd:gmatch("%d%d%d%d") do visited[tonumber(f)] = true end
					return "scan-ok\n"
				end,
			}
			-- A 5 GHz list of ten channels (the lower run plus two DFS), 2.4 GHz three.
			inform._sysinfo.phy_frequencies = function(ifname)
				if ifname == "wlan1" then
					local out = {}
					for _, f in ipairs({5180, 5200, 5220, 5240, 5260, 5280, 5300, 5320, 5500, 5520}) do
						out[#out + 1] = {freq = f, channel = (f - 5000) / 5, passive = f >= 5260}
					end
					return out
				end
				return {{freq = 2412, channel = 1}, {freq = 2437, channel = 6}, {freq = 2462, channel = 11}}
			end
			-- Only visited channels have counters, as a real survey would.
			inform._sysinfo.radio_stats = function()
				local out = {}
				for f in pairs(visited) do
					out[#out + 1] = { freq = f, channel_time = 1000, channel_time_busy = 100 + (f % 7),
						channel_time_rx = 10, channel_time_tx = 10 }
				end
				table.sort(out, function(a, b) return a.freq < b.freq end)
				return out
			end
			local ok, err = pcall(function()
				inform.handle_response('{"_type":"cmd","cmd":"quick-scan","scan-band":1,"scan-bw":80}', st)
				assert_eq(#inform._scan_jobs, 1, "queued")
				assert_eq(#inform._scan_jobs[1].freqs, 10, "with the radio's channel list")
				assert_true(inform._scan_job_tick(), "chunk 1")
				assert_eq(#popens, 1, "one iw call")
				assert_contains(popens[1], "iw dev wlan1 scan ap-force freq 5180 5200 5220 5240 >/dev/null", "the first four channels only")
				assert_true(inform._scan_job_active("quick-scan"), "still in progress")
				local ev = inform._pending_notif
				assert_true(ev ~= nil and ev.radio_name == "radio1" and ev.channel == 36, "an event from the first chunk")
				assert_true(inform._scan_job_tick(), "chunk 2")
				assert_contains(popens[2], "freq 5260 5280 5300 5320 >/dev/null", "the next four")
				ev = inform._pending_notif
				assert_true(ev ~= nil, "an event per chunk, so the controller's prescan sees rows arriving")
				assert_eq(ev.width, 20, "a 20 MHz row")
				assert_true(ev.channel == 52 or ev.channel == 56 or ev.channel == 60 or ev.channel == 64,
					"from THIS chunk, got channel " .. tostring(ev.channel))
				assert_true(inform._scan_job_tick(), "chunk 3")
				assert_contains(popens[3], "freq 5500 5520 >/dev/null", "the last two")
				assert_eq(#inform._scan_jobs, 0, "job finished after its last chunk")
				assert_false(inform._scan_job_active("quick-scan"), "quickscan_scanning drops: the controller's completion edge")
				assert_false(inform._scan_job_tick(), "nothing left")
				assert_eq(#inform._spectrum_cache.radio1.table, 10 * 4, "every visited channel at every width")

				-- An Airtime Scan queues both radios; they run one after the other.
				-- The same sweep asked again keeps a running job's progress; a
				-- different kind replaces the job where it stands.
				inform.handle_response('{"_type":"cmd","cmd":"spectrum-scan"}', st)
				assert_eq(#inform._scan_jobs, 2, "both radios queued")
				assert_eq(inform._scan_jobs[1].ifname .. "," .. inform._scan_jobs[2].ifname, "wlan0,wlan1", "radio order")
				assert_true(inform._scan_job_tick(), "radio0's one chunk")
				assert_true(inform._scan_job_tick(), "radio1 chunk 1")
				assert_eq(inform._scan_jobs[1].next, 5, "radio1 is four channels in")
				inform.handle_response('{"_type":"cmd","cmd":"spectrum-scan"}', st)
				assert_eq(#inform._scan_jobs, 2, "asked again: radio0 re-queued behind, radio1 kept")
				assert_eq(inform._scan_jobs[1].ifname, "wlan1", "radio1 still first")
				assert_eq(inform._scan_jobs[1].next, 5, "and not restarted -- a 90 s interval used to restart the 5 GHz sweep forever")
				inform.handle_response('{"_type":"cmd","cmd":"quick-scan","scan-band":1,"scan-bw":20}', st)
				assert_eq(#inform._scan_jobs, 2, "a different kind for radio1 replaces its job")
				assert_eq(inform._scan_jobs[1].who .. "@" .. inform._scan_jobs[1].next, "quick-scan@1", "in place, from the top")
				assert_true(inform._scan_job_active("spectrum-scan") and inform._scan_job_active("quick-scan"), "both flags up")
				local before = #popens
				for _ = 1, 3 do inform._scan_job_tick() end
				assert_eq(#popens, before + 3, "radio1's three chunks")
				assert_false(inform._scan_job_active("quick-scan"), "quick-scan done")
				assert_true(inform._scan_job_tick(), "then radio0 again")
				assert_contains(popens[#popens], "iw dev wlan0 scan ap-force freq 2412 2437 2462 >/dev/null", "its three channels in one chunk")
				assert_eq(#inform._scan_jobs, 0, "all done")
			end)
			inform._ucihelper, inform._sysinfo.radio_stats = orig_uci, orig_stats
			inform._spectrum_cache, inform._sysinfo.phy_frequencies = orig_cache, orig_freqs
			inform._scan_jobs, inform._pending_notif = {}, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _populate_net_info does not trigger announce.lua's self-executing entry point outside test mode",
		fn = function()
			-- Regression test: _populate_net_info dofile()s announce.lua to
			-- reuse get_mac/get_ip. Outside of test mode, announce.lua's own
			-- bottom "script entry point" block would otherwise fire (it's
			-- only guarded by `if not OPENUF_TEST_MODE`), spawning an
			-- infinite broadcast loop nested inside the caller, or calling
			-- os.exit(1) on this test process if the broadcast send errors --
			-- either way this test would visibly hang or the whole suite
			-- would abort if the suppression regresses.
			local prev = OPENUF_TEST_MODE
			OPENUF_TEST_MODE = nil  -- simulate real (non-test) execution
			local st = {}
			local ok = pcall(inform._populate_net_info, st, nil)
			local restored = OPENUF_TEST_MODE
			OPENUF_TEST_MODE = prev
			assert_true(ok, "_populate_net_info did not error/exit with OPENUF_TEST_MODE unset")
			assert_true(restored == nil, "OPENUF_TEST_MODE restored to its prior (unset) value after the call")
		end
	},
	{
		name = "inform: _populate_net_info fills st.hostname from the real system hostname",
		fn = function()
			-- The doc comments always claimed mac/ip/hostname were populated
			-- here, but hostname never was -- so build_json's
			-- `st.hostname or "openUF"` fallback labeled every device
			-- "openUF" in the controller. Runs against the dev machine's real
			-- `hostname` binary (get_mac/get_ip harmlessly find nothing).
			local st = {}
			inform._populate_net_info(st, nil)
			assert_true(type(st.hostname) == "string" and st.hostname ~= "",
				"st.hostname populated with a nonempty string")
		end
	},
	{
		name = "inform packet: handle_response dumps raw JSON when debug_dump_file set",
		fn = function()
			local st = sample_state()
			local path = "/tmp/openuf_test_dump.log"
			os.remove(path)
			local cfg = { config = { debug_dump_file = path } }
			inform.handle_response('{"_type":"noop"}', st, cfg)
			local f = io.open(path, "r")
			assert_true(f ~= nil, "dump file was created")
			local contents = f:read("*a")
			f:close()
			os.remove(path)
			assert_true(contents:find('{"_type":"noop"}', 1, true) ~= nil,
				"dump file contains the raw response JSON")
		end
	},
	{
		name = "inform packet: handle_response does not dump when debug_dump_file unset",
		fn = function()
			local st = sample_state()
			local path = "/tmp/openuf_test_dump_unset.log"
			os.remove(path)
			inform.handle_response('{"_type":"noop"}', st, { config = {} })
			local f = io.open(path, "r")
			assert_true(f == nil, "no dump file created when flag is unset")
		end
	},
	{
		name = "inform packet: parse_packet inflates a zlib-compressed response",
		fn = function()
			-- OpenWrt 25.12 has no Lua zlib binding, so this exercises the in-tree
			-- pure-Lua inflater on the parse path. The fixture is a real zlib stream
			-- (tests/fixtures/zlib_response.bin) whose plaintext is asserted below.
			-- The mgmt_cfg newlines are JSON-escaped (\n), so the decompressed bytes
			-- contain literal backslash-n, written here as \\n.
			local expected = '{"_type":"setparam","mgmt_cfg":"mgmt_url=http://unifi:8080/inform\\n'
				.. 'use_aes_gcm=false\\ncfgversion=7\\n","note":"padding to ensure zlib actually '
				.. 'shrinks this payload below its original size aaaaaaaaaaaaaaaaaaaa"}'
			local ff = io.open("tests/fixtures/zlib_response.bin", "rb")
			assert_not_nil(ff, "fixture present")
			local compressed = ff:read("*a"); ff:close()

			local st = sample_state()
			-- Encrypt the compressed bytes exactly as a controller would, then frame.
			local iv = FIXED_IV
			local ct = crypto.aes_cbc_encrypt(st.authkey, iv, compressed)
			local FLAG_ENCRYPTED, FLAG_COMPRESSED = 0x01, 0x02
			local flags = FLAG_ENCRYPTED + FLAG_COMPRESSED
			local function u32(n)
				return string.char(math.floor(n/16777216)%256, math.floor(n/65536)%256,
					math.floor(n/256)%256, n%256)
			end
			local pkt = MAGIC .. u32(1) .. "\170\187\204\221\238\255"
				.. string.char(math.floor(flags/256), flags%256)
				.. iv .. u32(1) .. u32(#ct) .. ct
			local recovered = inform.parse_packet(pkt, st)
			assert_eq(recovered, expected, "compressed response inflated to original JSON")
		end
	},
	{
		name = "inform packet: zlib is looked up and the inflater loaded once, not per packet",
		fn = function()
			-- A failed require is not remembered by Lua: asking for zlib per
			-- packet walked every package.path/cpath entry on every inform and
			-- notification, and the inflater was dofile'd per compressed reply.
			-- A fresh inform instance, so an earlier test's lookup doesn't count.
			local zlib_asks, inflate_loads = 0, 0
			local orig_require, orig_dofile = require, dofile
			require = function(name)
				if name == "zlib" then zlib_asks = zlib_asks + 1 end
				return orig_require(name)
			end
			dofile = function(path)
				if tostring(path):find("inflate", 1, true) then inflate_loads = inflate_loads + 1 end
				return orig_dofile(path)
			end
			local ok, err = pcall(function()
				local fresh = dofile("openuf/inform.lua")
				fresh._crypto = inform._crypto
				local st = sample_state()
				local ff = io.open("tests/fixtures/zlib_response.bin", "rb")
				local compressed = ff:read("*a"); ff:close()
				local ct = crypto.aes_cbc_encrypt(st.authkey, FIXED_IV, compressed)
				local function u32(n)
					return string.char(math.floor(n/16777216)%256, math.floor(n/65536)%256,
						math.floor(n/256)%256, n%256)
				end
				local pkt = MAGIC .. u32(1) .. "\170\187\204\221\238\255"
					.. string.char(0, 3) .. FIXED_IV .. u32(1) .. u32(#ct) .. ct
				for _ = 1, 3 do
					fresh.build_packet('{"x":1}', st)
					assert_true(fresh.parse_packet(pkt, st):find("setparam", 1, true) ~= nil,
						"the reply still inflates")
				end
			end)
			require, dofile = orig_require, orig_dofile
			if not ok then error(err, 0) end
			assert_true(zlib_asks <= 1, "zlib asked for at most once, got " .. zlib_asks)
			assert_true(inflate_loads <= 1, "inflater loaded at most once, got " .. inflate_loads)
		end
	},
	{
		name = "inform packet: parse_packet errors on snappy-compressed response",
		fn = function()
			-- Build a raw packet with FLAG_SNAPPY (0x04) set
			local FLAG_SNAPPY = 0x04
			local st = sample_state()
			local pkt = inform.build_packet('{"_type":"state"}', st)
			-- Patch byte 15-16 (flags, big-endian) to set FLAG_SNAPPY
			local flags_byte = string.byte(pkt, 15) * 256 + string.byte(pkt, 16)
			flags_byte = flags_byte + FLAG_SNAPPY
			local patched = pkt:sub(1, 14)
				.. string.char(math.floor(flags_byte / 256))
				.. string.char(flags_byte % 256)
				.. pkt:sub(17)
			assert_error(function()
				inform.parse_packet(patched, st)
			end, "snappy flag raises error")
		end
	},
	{
		name = "inform: _state_mtime forks nothing and returns nil for a missing file",
		fn = function()
			-- This runs on the first line of every heartbeat. It used to fork
			-- `stat -c %Y` and keep the file contents as a fallback; the fork
			-- bought strictly less than the fallback (mtime has one-second
			-- granularity) and on a board with no stat applet it could only
			-- ever fail. Nothing here may spawn a process.
			local orig, orig_read = inform._run_cmd, inform._read_file
			local forks = 0
			inform._run_cmd = function() forks = forks + 1; return "1700000000\n" end
			inform._read_file = function() return nil end
			local mtime = inform._state_mtime("/nonexistent")
			inform._run_cmd, inform._read_file = orig, orig_read
			assert_eq(forks, 0, "no process is spawned to poll the state file")
			assert_true(mtime == nil, "nil when the file cannot be read")
		end
	},
	{
		name = "inform: a changed identity MAC on an adopted device is reported loudly",
		fn = function()
			-- lan_cpueth's MAC is the device's identity. Moving it on an
			-- adopted device (a modelmap switch) makes the controller reject
			-- every inform with HTTP 400 while the old record goes Offline --
			-- with nothing on the device to explain it. Observed for real.
			local out = with_stderr(function()
				local warned = inform._warn_identity_change(
					"00:00:5e:00:53:1a",
					{adopted = true, mac = "00:00:5e:00:53:19"},
					{net = {lan_cpueth = "eth0"}})
				assert_true(warned, "warns")
			end)
			assert_contains(out, "IDENTITY MAC CHANGED", "names the problem")
			assert_contains(out, "00:00:5e:00:53:1a", "the MAC it was adopted as")
			assert_contains(out, "00:00:5e:00:53:19", "the MAC it now reports")
			assert_contains(out, "eth0", "and which setting decides it")
			assert_contains(out, "re-adopt", "says how to fix it")
		end
	},
	{
		name = "inform: no identity warning when unadopted, unchanged, or first run",
		fn = function()
			-- Not adopted yet: a MAC change is harmless, the controller has no
			-- record. Unchanged: nothing to say. First run: nothing persisted
			-- to compare against, which must not read as a change.
			local cfg = {net = {lan_cpueth = "eth0"}}
			local out = with_stderr(function()
				assert_false(inform._warn_identity_change("aa:bb:cc:dd:ee:01",
					{adopted = false, mac = "aa:bb:cc:dd:ee:02"}, cfg), "unadopted")
				assert_false(inform._warn_identity_change("aa:bb:cc:dd:ee:01",
					{adopted = true, mac = "aa:bb:cc:dd:ee:01"}, cfg), "unchanged")
				assert_false(inform._warn_identity_change(nil,
					{adopted = true, mac = "aa:bb:cc:dd:ee:01"}, cfg), "first run")
			end)
			assert_eq(out, "", "and stays silent in all three")
		end
	},
	{
		name = "inform: a missing Lua UCI binding is reported loudly at startup",
		fn = function()
			-- The one dependency failure that leaves no trace: every ucihelper
			-- call is pcall-wrapped, so the daemon adopts, reports its ports
			-- and statistics and looks healthy while radio_table goes out
			-- EMPTY and the controller has no radio to provision a WLAN onto.
			-- Confirmed on a real JIDU6101 -- four pushed WLANs, zero UCI
			-- sections, nothing logged anywhere. Cost a full debugging session,
			-- hence this warning and this test.
			local had = package.loaded["uci"]
			package.loaded["uci"] = nil
			-- Force require("uci") to fail regardless of the host having it.
			local orig_path, orig_cpath = package.path, package.cpath
			package.path, package.cpath = "/nonexistent/?.lua", "/nonexistent/?.so"
			local out = with_stderr(function()
				assert_true(inform._warn_missing_uci(), "warns")
			end)
			package.path, package.cpath = orig_path, orig_cpath
			package.loaded["uci"] = had

			assert_contains(out, "UCI binding is MISSING", "names the problem")
			assert_contains(out, "ZERO", "says radio_table goes out empty")
			assert_contains(out, "libuci-lua", "names the package")
			assert_contains(out, "opkg", "and the pre-25.12 command")
		end
	},
	{
		name = "inform: no UCI warning when the binding is present",
		fn = function()
			-- Already-loaded is the common case on a healthy device and must
			-- not re-require or warn.
			local had = package.loaded["uci"]
			package.loaded["uci"] = {cursor = function() return {} end}
			local out = with_stderr(function()
				assert_false(inform._warn_missing_uci(), "silent")
			end)
			package.loaded["uci"] = had
			assert_eq(out, "", "and writes nothing")
		end
	},
	{
		name = "inform: the state token tracks the file's contents",
		fn = function()
			-- Detecting an SSH set-adopt or a manual reset-inform hangs on
			-- this: a state file written since the last heartbeat must produce
			-- a different token. Contents, not mtime -- two writes inside one
			-- second are indistinguishable by mtime and not by this, and
			-- BusyBox builds without a stat applet (a real TL-WDR3500) could
			-- never have answered the mtime question anyway.
			local orig_read = inform._read_file
			inform._read_file = function() return '{"adopted":false}' end
			local a = inform._state_mtime("/etc/openuf/state.json")
			inform._read_file = function() return '{"adopted":true}' end
			local b = inform._state_mtime("/etc/openuf/state.json")
			inform._read_file = orig_read
			assert_not_nil(a, "a token is produced")
			assert_true(a ~= b, "and it changes when the file changes")
		end
	},
	{
		name = "inform: _reload_if_changed reloads on a contents-only change",
		fn = function()
			-- The whole point of the fallback: with no stat, a changed file
			-- must still trigger the reload path.
			local orig, orig_read = inform._run_cmd, inform._read_file
			local orig_state = inform._state
			inform._run_cmd = function() return "" end
			inform._read_file = function() return '{"adopted":true}' end
			inform._state = {
				_state_file = "/etc/openuf/state.json",
				load = function() return {adopted = true, authkey = "new"} end,
			}
			local st = {adopted = false, authkey = "old"}
			local token = inform._reload_if_changed(st, nil, "an-older-token")
			inform._run_cmd, inform._read_file = orig, orig_read
			inform._state = orig_state
			assert_eq(st.adopted, true, "state reloaded from disk")
			assert_eq(st.authkey, "new", "including the rotated key")
			assert_eq(token, '{"adopted":true}', "token advanced to the new contents")
		end
	},
	{
		name = "inform: _sync_bootstrap_account is a no-op without a configured user",
		fn = function()
			local calls = {}
			local orig = inform._run_cmd
			inform._run_cmd = function(cmd) calls[#calls + 1] = cmd; return "" end
			inform._sync_bootstrap_account(true, nil)
			inform._run_cmd = orig
			assert_eq(#calls, 0, "no shell-out without a configured user")
		end
	},
	{
		name = "inform: _sync_bootstrap_account locks the account when adopted",
		fn = function()
			local calls = {}
			local orig = inform._run_cmd
			inform._run_cmd = function(cmd) calls[#calls + 1] = cmd; return "" end
			inform._sync_bootstrap_account(true, "ubnt")
			inform._run_cmd = orig
			assert_eq(#calls, 1, "one command issued")
			assert_contains(calls[1], "passwd -l", "lock command issued")
			assert_contains(calls[1], "ubnt", "targets ubnt")
		end
	},
	{
		name = "inform: _sync_bootstrap_account unlocks the account when not adopted",
		fn = function()
			local calls = {}
			local orig = inform._run_cmd
			inform._run_cmd = function(cmd) calls[#calls + 1] = cmd; return "" end
			inform._sync_bootstrap_account(false, "ubnt")
			inform._run_cmd = orig
			assert_eq(#calls, 1, "one command issued")
			assert_contains(calls[1], "passwd -u", "unlock command issued")
		end
	},
	{
		name = "inform: _reload_if_changed is a no-op when mtime is unchanged",
		fn = function()
			local orig_mtime = inform._state_mtime
			inform._state_mtime = function(path) return 42 end
			local st = sample_state({adopted = false})
			local last = inform._reload_if_changed(st, {config = {}}, 42)
			inform._state_mtime = orig_mtime
			assert_eq(last, 42, "mtime unchanged")
			assert_eq(st.mac, "aa:bb:cc:dd:ee:ff", "st left untouched")
		end
	},
	{
		name = "inform: _reload_if_changed ignores this process's own state.save, not an external write",
		fn = function()
			-- Real file, real token: the token is the file's contents.
			local path = inform._state._state_file
			inform._state.save(sample_state({adopted = true, cfgversion = "v1"}))
			local token = inform._state_mtime(path)
			local reconciles = 0
			local orig_fw = inform._firewall
			inform._firewall = {reconcile = function() reconciles = reconciles + 1 end,
				deauth = function() end, hostapd_sockets = function() return "" end, deny_sync = function() return false end}
			local ok, err = pcall(function()
				-- A save from inside the daemon (a setparam, a guest cmd ...).
				local st = sample_state({adopted = true, cfgversion = "v2"})
				inform._state.save(st)
				token = inform._reload_if_changed(st, {config = {}}, token)
				assert_eq(reconciles, 0, "own save is not reloaded")
				assert_eq(token, inform._state_mtime(path), "token follows the own write")
				assert_eq(st.mac, "aa:bb:cc:dd:ee:ff", "st untouched")
				-- syswrapper writing the file from another process.
				local f = assert(io.open(path, "w"))
				f:write('{"adopted":false,"cfgversion":"v3"}')
				f:close()
				inform._reload_if_changed(st, {config = {}}, token)
				-- Twice: the reload itself, and -- since this write also
				-- un-adopted the device -- the forget that lifts the
				-- controller's blocks.
				assert_eq(reconciles, 2, "an external write still reloads")
				assert_eq(st.cfgversion, "v3", "external contents loaded")
			end)
			inform._firewall = orig_fw
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _reload_if_changed reloads state and preserves mac/ip/hostname when mtime changes",
		fn = function()
			-- Write a real fixture to the redirected state file, distinct
			-- from sample_state()'s in-memory values, so a genuine
			-- state.load() picks it up -- exercises the real disk round-trip
			-- rather than mocking state.load itself. Must go through
			-- inform._state (not the test file's own `state` local) --
			-- dofile never caches, so those are separate module instances
			-- and only inform._state._state_file was redirected above.
			inform._state.save({
				authkey    = "11112222333344445555666677778888",
				adopted    = true,
				cfgversion = "abc123",
				inform_url = "http://controller/inform",
				use_gcm    = true,
				upgrade_requested_version = "",
				upgrade_requested_url     = "",
			})

			local orig_mtime = inform._state_mtime
			inform._state_mtime = function(path) return 100 end

			local calls = {}
			local orig_run = inform._run_cmd
			inform._run_cmd = function(cmd) calls[#calls + 1] = cmd; return "" end

			local st = sample_state({adopted = false})
			local last = inform._reload_if_changed(
				st, {config = {bootstrap_adopt_user = "ubnt"}}, 1)

			inform._state_mtime = orig_mtime
			inform._run_cmd = orig_run

			assert_eq(last, 100, "returns new mtime")
			assert_true(st.adopted, "adopted reloaded from disk")
			assert_eq(st.authkey, "11112222333344445555666677778888",
				"authkey reloaded from disk")
			assert_eq(st.cfgversion, "abc123", "cfgversion reloaded from disk")
			assert_eq(st.mac,      "aa:bb:cc:dd:ee:ff", "mac preserved across reload")
			assert_eq(st.ip,       "192.168.1.100",     "ip preserved across reload")
			assert_eq(st.hostname, "testap",            "hostname preserved across reload")
			assert_eq(#calls, 1, "bootstrap account synced")
			assert_contains(calls[1], "passwd -l",
				"locked since reloaded state is adopted")
		end
	},
	{
		name = "inform: _tick survives a build_json error -- one heartbeat, one log line, no POST",
		fn = function()
			-- One nil in one field once took the whole daemon down (`nil +
			-- noise`), and procd's respawn turned it into a crash loop that
			-- reported nothing. The loop body is now pcall-bounded per stage.
			with_tick_env(function()
				inform.build_json = function() error("nil + noise") end
				local posted = false
				inform._http_post = function() posted = true; return nil, "unreachable" end
				local st, ctx = sample_state(), fresh_ctx()
				local wait
				local out = with_stderr(function() wait = inform._tick(st, nil, nil, ctx) end)
				assert_eq(wait, 10, "waits one ordinary interval")
				assert_false(posted, "nothing is sent when there is nothing to send")
				assert_contains(out, "build_json failed", "and the failure is logged")
				assert_contains(out, "nil + noise", "with the error text")
			end)
		end
	},
	{
		name = "inform: _tick ends the ucihelper lookup pass even when build_json throws",
		fn = function()
			-- build_json opens a per-payload ubus cache and closes it on its
			-- normal return; an error skips the close, and a stale open pass
			-- would then feed handle_response pre-reload interface names.
			with_tick_env(function()
				local ended = false
				inform._ucihelper = {end_pass = function() ended = true end}
				inform.build_json = function() error("boom") end
				with_stderr(function() inform._tick(sample_state(), nil, nil, fresh_ctx()) end)
				assert_true(ended, "the pass is closed on the error path")
			end)
		end
	},
	{
		name = "inform: _tick backs off on POST failure, to a 60 s ceiling, and resets on success",
		fn = function()
			with_tick_env(function()
				inform._http_post = function() return nil, "connect failed: timeout" end
				local st, ctx = sample_state(), fresh_ctx()
				local waits = {}
				with_stderr(function()
					for _ = 1, 5 do waits[#waits + 1] = inform._tick(st, nil, nil, ctx) end
				end)
				assert_eq(table.concat(waits, ","), "20,40,60,60,60", "doubles, then holds at 60")
				inform._http_post = function() return response('{"_type":"noop"}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 10, "a success waits the plain interval")
				inform._http_post = function() return nil, "connect failed: timeout" end
				with_stderr(function() waits = {inform._tick(st, nil, nil, ctx)} end)
				assert_eq(waits[1], 20, "and the backoff starts over from the interval")
			end)
		end
	},
	{
		name = "inform: a persistent HTTP 400 on an adopted device is explained once per streak",
		fn = function()
			-- The startup identity warning needs a previous MAC to compare
			-- against; this one fires on the symptom itself so the log names
			-- the likely cause instead of filling with anonymous 400s.
			with_tick_env(function()
				inform._http_post = function() return nil, "HTTP 400" end
				local st  = sample_state({adopted = true})
				local cfg = {net = {lan_cpueth = "br-lan"}}
				local ctx = fresh_ctx()
				local out = with_stderr(function()
					inform._tick(st, cfg, nil, ctx)
					inform._tick(st, cfg, nil, ctx)
				end)
				assert_eq(select(2, out:gsub("HTTP 400 although", "")), 1, "warned exactly once")
				assert_contains(out, "aa:bb:cc:dd:ee:ff", "names the MAC it informs as")
				assert_contains(out, "br-lan", "and the setting that decides it")
				assert_contains(out, "re-adopt", "and how to fix it")
				-- A success re-arms it for the next streak.
				inform._http_post = function() return response('{"_type":"noop"}', st) end
				inform._tick(st, cfg, nil, ctx)
				inform._http_post = function() return nil, "HTTP 400" end
				out = with_stderr(function() inform._tick(st, cfg, nil, ctx) end)
				assert_contains(out, "HTTP 400 although", "warned again after the streak broke")
				-- Unadopted: a 400 is not an identity problem and stays plain.
				inform._warned_400 = false
				out = with_stderr(function() inform._tick(sample_state(), cfg, nil, fresh_ctx()) end)
				assert_true(out:find("although", 1, true) == nil, "no identity hint when unadopted")
			end)
		end
	},
	{
		name = "inform: _tick waits the interval on noop and re-informs at once after a command",
		fn = function()
			with_tick_env(function()
				local st, ctx = sample_state(), fresh_ctx()
				inform._http_post = function() return response('{"_type":"noop"}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 10, "noop: one interval")
				inform._http_post = function()
					return response('{"_type":"cmd","cmd":"mfi-output"}', st)
				end
				local wait
				with_stderr(function() wait = inform._tick(st, nil, nil, ctx) end)
				assert_eq(wait, 0, "command executed: inform again immediately")
			end)
		end
	},
	{
		name = "inform: _tick survives a parse error and a handler error",
		fn = function()
			with_tick_env(function()
				local st, ctx = sample_state(), fresh_ctx()
				inform._http_post = function() return "not a TNBU packet at all" end
				local wait
				local out = with_stderr(function() wait = inform._tick(st, nil, nil, ctx) end)
				assert_eq(wait, 10, "parse error: one interval")
				assert_contains(out, "parse error", "logged as such")
				inform._http_post = function() return response('{"_type":"noop"}', st) end
				inform.handle_response = function() error("dispatcher bug") end
				out = with_stderr(function() wait = inform._tick(st, nil, nil, ctx) end)
				assert_eq(wait, 10, "handler error: one interval, daemon alive")
				assert_contains(out, "handle_response failed", "logged")
				assert_contains(out, "dispatcher bug", "with the error")
			end)
		end
	},
	{
		name = "inform: debug_dump_requests adds tagged TX/ERR lines and leaves response lines untagged",
		fn = function()
			-- The documented capture recipes grep the untagged response
			-- lines; requests and transport errors are opt-in and tagged so
			-- they can be filtered in or out.
			with_tick_env(function()
				local path = "/tmp/openuf_test_dump_tx.log"
				os.remove(path)
				local st, ctx = sample_state(), fresh_ctx()
				local cfg = {config = {debug_dump_file = path}}
				inform._http_post = function() return response('{"_type":"noop"}', st) end
				inform._tick(st, cfg, nil, ctx)
				local f = io.open(path, "r"); local body = f:read("*a"); f:close()
				assert_true(body:find(" TX ", 1, true) == nil, "no TX line unless asked for")
				assert_contains(body, ' {"_type":"noop"}', "the response line, untagged")

				cfg.config.debug_dump_requests = true
				inform._tick(st, cfg, nil, ctx)
				inform._http_post = function() return nil, "HTTP 400" end
				with_stderr(function() inform._tick(st, cfg, nil, ctx) end)
				f = io.open(path, "r"); body = f:read("*a"); f:close()
				os.remove(path)
				assert_contains(body, ' TX {"_type":"state"}', "the request, tagged")
				assert_contains(body, " ERR HTTP 400", "the transport failure, tagged")
				assert_true(body:match("^%d%d%d%d%-%d%d%-%d%dT") ~= nil, "every line is timestamped")
			end)
		end
	},
	{
		name = "inform: every completed cycle leaves a heartbeat file the updater can wait on",
		fn = function()
			-- update.sh restarts the daemon and then has to decide whether the
			-- new version is alive and talking to the controller before it
			-- commits (or rolls back). This file is that signal: last_ok moves
			-- on a successful cycle, last_fail on a transport failure, and both
			-- are kept so a controller outage after a good update reads as
			-- "up but unanswered", not as a broken daemon.
			with_tick_env(function()
				local t = 7000
				inform._time = function() return t end
				local st, ctx = sample_state({adopted = true, cfgversion = "abc"}), fresh_ctx()
				inform._http_post = function() return response('{"_type":"noop"}', st) end
				inform._tick(st, nil, nil, ctx)
				local f = io.open(STATUS_TMP, "r"); local body = f:read("*a"); f:close()
				assert_contains(body, "last_ok=7000", "success stamps last_ok")
				assert_contains(body, "last_type=noop", "and what came back")
				assert_contains(body, "adopted=true", "adoption state for check.sh")
				assert_contains(body, "cfgversion=abc", "the config version the device is at")
				assert_contains(body, "mac=aa:bb:cc:dd:ee:ff", "and the identity it informs under")
				assert_contains(body, "build=", "and the installed build stamp")
				t = 7010
				inform._http_post = function() return nil, "connect failed: timeout" end
				with_stderr(function() inform._tick(st, nil, nil, ctx) end)
				f = io.open(STATUS_TMP, "r"); body = f:read("*a"); f:close()
				assert_contains(body, "last_fail=7010", "a failure stamps last_fail")
				assert_contains(body, "last_fail_msg=connect failed: timeout", "with the reason")
				assert_contains(body, "last_ok=7000", "and the last success is still there")
				assert_nil(io.open(STATUS_TMP .. ".tmp", "r"), "written atomically, no temp file left")
			end)
		end
	},
	{
		name = "inform: _maybe_scan_neighbours is off by default, skips its first pass, then scans per radio",
		fn = function()
			with_tick_env(function()
				local cmds = {}
				local o_stats, o_freqs = inform._sysinfo.radio_stats, inform._sysinfo.phy_frequencies
				inform._sysinfo.radio_stats = function() return {} end
				inform._sysinfo.phy_frequencies = function() return nil end
				inform._scan_jobs = {}
				inform._ucihelper = {
					get_radio_table = function() return {{name = "radio0"}, {name = "radio1"}} end,
					get_ifname_for_radio = function(r)
						if r == "radio0" then return "phy0-ap0" end
						return "phy1-ap0"
					end,
					_popen = function(cmd) cmds[#cmds + 1] = cmd; return "scan-ok\n" end,
				}
				local t = 1000
				inform._time = function() return t end
				assert_false(inform._maybe_scan_neighbours({config = {}}, {}), "off with no interval")
				assert_false(inform._maybe_scan_neighbours({config = {neighbour_scan_interval = 0}}, {}),
					"off at 0")
				local cfg, ctx = {config = {neighbour_scan_interval = 300}}, {}
				assert_false(inform._maybe_scan_neighbours(cfg, ctx),
					"never on the first pass -- ACS is still scanning at boot")
				t = 1299
				assert_false(inform._maybe_scan_neighbours(cfg, ctx), "not before the interval")
				t = 1300
				assert_true(inform._maybe_scan_neighbours(cfg, ctx), "queues a sweep once the interval is up")
				assert_eq(#cmds, 0, "nothing on the air yet: sweeps run in chunks, one per heartbeat")
				assert_eq(#inform._scan_jobs, 2, "one job per radio")
				assert_true(inform._scan_job_tick(), "first heartbeat: radio0")
				assert_true(inform._scan_job_tick(), "second: radio1")
				assert_eq(#cmds, 2, "one sweep per radio")
				assert_contains(cmds[1], "iw dev phy0-ap0 scan ap-force", "the same forced sweep the spectrum-scan cmd uses")
				assert_contains(cmds[2], "iw dev phy1-ap0 scan ap-force", "on the second radio too")
				assert_false(inform._scan_job_tick(), "queue drained")
				t = 1301
				assert_false(inform._maybe_scan_neighbours(cfg, ctx), "and then waits again")
				assert_eq(#cmds, 2, "no extra scans")
				-- An interval shorter than the sweep does not start it over.
				t = 1600
				assert_true(inform._maybe_scan_neighbours(cfg, ctx), "next sweep queued")
				assert_true(inform._scan_job_tick(), "radio0 swept")
				t = 1900
				assert_false(inform._maybe_scan_neighbours(cfg, ctx), "radio1 still queued: not restarted")
				assert_eq(#inform._scan_jobs, 1, "one job left")
				assert_true(inform._scan_job_tick(), "radio1 swept")
				t = 1910
				assert_true(inform._maybe_scan_neighbours(cfg, ctx), "sweep over and the interval long past: the next one starts")
				inform._scan_jobs = {}
				inform._sysinfo.radio_stats, inform._sysinfo.phy_frequencies = o_stats, o_freqs
				inform._scan_jobs = {}
			end)
		end
	},
	{
		name = "inform: _mcsnoop_resync hands the option and the LAN bridge to mcsnoop once a minute",
		fn = function()
			local orig = {mc = inform._mcsnoop, time = inform._time, lb = inform._sysinfo.lan_bridge}
			local seen = {}
			inform._mcsnoop = {resync = function(on, br) seen[#seen + 1] = {on, br}; return 3 end}
			inform._sysinfo.lan_bridge = function(ifname) return ifname == "lan1" and "br-lan" or nil end
			local now = 9000
			inform._time = function() return now end
			inform._mcsnoop_next = 0
			local first = inform._mcsnoop_resync({config = {igmp_snooping = true}, net = {lan_cpueth = "lan1"}})
			now = now + 10
			local too_soon = inform._mcsnoop_resync({config = {igmp_snooping = true}})
			now = now + 60
			inform._mcsnoop_resync({config = {}, net = {lan_cpueth = "eth9"}})
			inform._mcsnoop, inform._time, inform._sysinfo.lan_bridge = orig.mc, orig.time, orig.lb
			inform._mcsnoop_next = 0
			assert_eq(first, 3, "the values mcsnoop wrote")
			assert_eq(too_soon, 0, "rate-limited")
			assert_eq(#seen, 2, "two passes in 70 s")
			assert_true(seen[1][1], "on")
			assert_eq(seen[1][2], "br-lan", "a socket named as lan_cpueth resolves to its bridge")
			assert_false(seen[2][1], "the option absent is off, so an earlier run is undone")
			assert_nil(seen[2][2], "an unresolvable LAN bridge is passed as none")
		end
	},
	{
		name = "inform: _hairpin_resync checks once a minute, whether or not the ebtables block was pushed",
		fn = function()
			local orig = {l2 = inform._l2guard, time = inform._time}
			local calls = 0
			inform._l2guard = {reconcile_hairpin = function() calls = calls + 1; return 1 end}
			local now = 5000
			inform._time = function() return now end
			inform._hairpin_next = 0
			local first = inform._hairpin_resync()
			now = now + 10
			local too_soon = inform._hairpin_resync()
			now = now + 60
			inform._hairpin_resync()
			inform._l2guard = {}
			now = now + 60
			local absent = inform._hairpin_resync()
			inform._l2guard, inform._time = orig.l2, orig.time
			inform._hairpin_next = 0
			assert_eq(first, 1, "first tick checks")
			assert_eq(too_soon, 0, "rate-limited")
			assert_eq(calls, 2, "checked again after a minute")
			assert_eq(absent, 0, "a module without it is tolerated")
		end
	},
	{
		name = "inform: _usteer_filter_resync rebuilds once a minute only when wanted-ness or the VAPs change",
		fn = function()
			local orig = {u = inform._usteer, time = inform._time, live = inform._l2guard_live_ifnames}
			local builds, wanted, live = {}, true, {"phy0-ap0"}
			inform._usteer = {
				filter_wanted = function() return wanted end,
				reconcile_filter = function(names) builds[#builds + 1] = table.concat(names, " ") end,
			}
			inform._l2guard_live_ifnames = function() return live end
			local now = 9000
			inform._time = function() return now end
			inform._usteer_filter_next, inform._usteer_filter_built = 0, nil
			local r = {}
			local function step(dt) now = now + dt; r[#r + 1] = inform._usteer_filter_resync() end
			step(0)                        -- 1 builds
			step(10)                       -- 2 rate-limited
			step(60)                       -- 3 unchanged: no rebuild
			live = {"phy0-ap0", "phy1-ap0"}
			step(60)                       -- 4 VAP added: rebuild
			live = {}
			step(60)                       -- 5 wireless not answering: leave it
			live = {"phy0-ap0", "phy1-ap0"}
			wanted = false
			step(60)                       -- 6 usteer stopped: remove
			step(60)                       -- 7 still stopped: nothing
			inform._usteer, inform._time, inform._l2guard_live_ifnames = orig.u, orig.time, orig.live
			inform._usteer_filter_next, inform._usteer_filter_built = 0, nil
			assert_eq(table.concat(builds, "|"), "phy0-ap0|phy0-ap0 phy1-ap0|", "built, extended, removed")
			assert_true(r[1] and not r[2] and not r[3] and r[4] and not r[5] and r[6] and not r[7],
				"returns whether it rebuilt")
		end
	},
	{
		name = "inform: _rrm_tick is on unless conf.lua says false, so a kept conf.lua picks it up",
		fn = function()
			-- install.sh keeps a device's conf.lua across upgrades, so a device
			-- installed before rrm_enrichment existed has no such key. Absent
			-- must mean the documented default (on); only `false` turns it off.
			local calls = {}
			local o_rrm = inform._rrmscan
			inform._rrmscan = {
				collector_ensure  = function() calls[#calls + 1] = "ensure" end,
				collector_running = function() return false end,
				harvest           = function() return {} end,
				hostapd_objects   = function() return {} end,
				capable_stations  = function() return {} end,
				request           = function() end,
			}
			inform._rrm_collector_next = 0
			local ok, err = pcall(function()
				assert_false(inform._rrm_tick(nil), "no cfg at all -> off")
				assert_false(inform._rrm_tick({}), "no config block -> off")
				assert_false(inform._rrm_tick({config = {rrm_enrichment = false}}), "explicit false -> off")
				assert_eq(#calls, 0, "and nothing ran")
				-- The liveness check is rate-limited (RRM_COLLECTOR_CHECK_INTERVAL),
				-- so re-arm it between the two on-ticks to see each one check.
				inform._rrm_collector_next = 0
				assert_true(inform._rrm_tick({config = {}}), "absent key -> on (the kept-conf.lua case)")
				inform._rrm_collector_next = 0
				assert_true(inform._rrm_tick({config = {rrm_enrichment = true}}), "explicit true -> on")
				assert_eq(#calls, 2, "the collector was kept alive on each on-tick")
			end)
			inform._rrmscan = o_rrm
			inform._rrm_collector_next = 0
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _rrm_tick asks a 2.4 GHz station for operating class 81, a 5 GHz one for 115",
		fn = function()
			-- A 2.4 GHz-only client asked for the 5 GHz class 115 answers
			-- "incapable" (report mode 0x02) and reports nothing -- AP2's one
			-- capable station did exactly that on the first live request.
			local reqs = {}
			local o_rrm, o_sys, o_time = inform._rrmscan, inform._sysinfo, inform._time
			inform._rrmscan = {
				collector_ensure = function() end,
				harvest          = function() return {} end,
				hostapd_objects  = function() return {"hostapd.phy0-ap0", "hostapd.phy1-ap0"} end,
				capable_stations = function(ifname)
					if ifname == "phy0-ap0" then return {"d2:cf:3e:f3:52:f5"} end
					return {"aa:bb:cc:dd:ee:55"}
				end,
				request          = function(ifname, sta, opts)
					reqs[#reqs + 1] = ifname .. " " .. sta .. " " .. tostring(opts and opts.op_class)
				end,
			}
			inform._sysinfo = {radio_caps = function(ifname)
				if ifname == "phy0-ap0" then return {channel = 1} end
				return {channel = 161}
			end}
			local t = 5000
			inform._time = function() return t end
			local ok, err = pcall(function()
				inform._rrm_next_request = 0
				inform._rrm_rr = 0
				local cfg = {config = {rrm_request_interval = 100}}
				inform._rrm_tick(cfg)
				t = t + 100
				inform._rrm_tick(cfg)
				assert_eq(reqs[1], "phy0-ap0 d2:cf:3e:f3:52:f5 81", "2.4 GHz station: class 81")
				assert_eq(reqs[2], "phy1-ap0 aa:bb:cc:dd:ee:55 115", "5 GHz station: class 115")
				t = t + 50
				inform._rrm_tick(cfg)
				assert_eq(#reqs, 2, "no request inside the interval")
			end)
			inform._rrmscan, inform._sysinfo, inform._time = o_rrm, o_sys, o_time
			inform._rrm_next_request, inform._rrm_rr = 0, 0
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: HTTP 503 waits the cap at once, and 404 on an unadopted device keeps the cadence",
		fn = function()
			local orig = {
				build_json = inform.build_json, build_packet = inform.build_packet,
				http_post = inform.http_post, parse_packet = inform.parse_packet,
				handle_response = inform.handle_response,
				reload = inform._reload_if_changed, rrm = inform._rrm_tick,
				stderr = io.stderr,
			}
			local logged = {}
			io.stderr = {write = function(_, m) logged[#logged + 1] = m end}
			inform._reload_if_changed = function(_, _, last) return last end
			inform._rrm_tick = function() return false end
			inform.build_json = function() return "{}" end
			inform.build_packet = function() return "pkt" end
			inform.parse_packet = function() return '{"_type":"noop"}' end
			inform.handle_response = function() return false end
			inform._logged_pending = false
			local ok, err = pcall(function()
				local ctx = {interval = 10, backoff = 10}
				local st = {inform_url = "http://unifi:8080/inform", adopted = true}

				inform.http_post = function() return nil, "HTTP 503" end
				assert_eq(inform._tick(st, nil, nil, ctx), 60, "503 waits the cap straight away")
				ctx.interval, ctx.backoff = 90, 90
				assert_eq(inform._tick(st, nil, nil, ctx), 90, "or the controller's own longer interval")

				-- Adopted: a 404 is a failure like any other and doubles.
				ctx.interval, ctx.backoff = 10, 10
				inform.http_post = function() return nil, "HTTP 404" end
				assert_eq(inform._tick(st, nil, nil, ctx), 20, "404 after adoption backs off")

				-- Unadopted: the controller's normal answer; keep the cadence.
				st.adopted = false
				ctx.interval, ctx.backoff = 10, 10
				logged = {}
				assert_eq(inform._tick(st, nil, nil, ctx), 10, "pending: own cadence")
				assert_eq(inform._tick(st, nil, nil, ctx), 10, "and again")
				local pending = 0
				for _, m in ipairs(logged) do
					if m:find("pending adoption", 1, true) then pending = pending + 1 end
				end
				assert_eq(pending, 1, "logged once")
				-- Other failures still back off for an unadopted device.
				inform.http_post = function() return nil, "connection refused" end
				assert_eq(inform._tick(st, nil, nil, ctx), 20, "a refused connection backs off")
			end)
			io.stderr = orig.stderr
			inform.build_json, inform.build_packet, inform.http_post,
				inform.parse_packet, inform.handle_response,
				inform._reload_if_changed, inform._rrm_tick =
				orig.build_json, orig.build_packet, orig.http_post,
				orig.parse_packet, orig.handle_response, orig.reload, orig.rrm
			inform._logged_pending = false
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _rrm_tick benches a station that never answers, and forgives one that does",		fn = function()
			-- AP2's one "capable" station advertises every measurement mode
			-- (rrm byte 0xF9) and answers all of them with "incapable" -- and
			-- hostapd does not notify a bodiless refusal, so from here it is a
			-- station that never reports. Asking it forever costs it an ack
			-- per interval and finds nothing.
			local reqs, reporters = {}, {}
			local o_rrm, o_sys, o_time = inform._rrmscan, inform._sysinfo, inform._time
			inform._rrmscan = {
				collector_ensure = function() end,
				harvest          = function() local r = reporters; reporters = {}; return {}, r end,
				hostapd_objects  = function() return {"hostapd.phy0-ap0"} end,
				capable_stations = function() return {"d2:cf:3e:f3:52:f5", "aa:bb:cc:dd:ee:55"} end,
				request          = function(_, sta) reqs[#reqs + 1] = sta end,
			}
			inform._sysinfo = {radio_caps = function() return {channel = 1} end}
			local t = 10000
			inform._time = function() return t end
			local cfg = {config = {rrm_request_interval = 100}}
			local out = with_stderr(function()
				inform._rrm_next_request, inform._rrm_rr, inform._rrm_asked = 0, 0, {}
				-- Round-robin: A, B, A, B -- after which each has two unanswered asks.
				for _ = 1, 4 do inform._rrm_tick(cfg); t = t + 100 end
				assert_eq(table.concat(reqs, ","),
					"d2:cf:3e:f3:52:f5,aa:bb:cc:dd:ee:55,d2:cf:3e:f3:52:f5,aa:bb:cc:dd:ee:55",
					"both asked twice, in turn")
				-- Both benched: intervals pass, nobody is asked.
				for _ = 1, 3 do inform._rrm_tick(cfg); t = t + 100 end
				assert_eq(#reqs, 4, "benched stations are not asked again")
				-- B answers (a mode-0 report body carried its address): B is
				-- forgiven and asked again; A stays benched.
				reporters = {["aa:bb:cc:dd:ee:55"] = true}
				inform._rrm_tick(cfg); t = t + 100
				assert_eq(reqs[#reqs], "aa:bb:cc:dd:ee:55", "the answering station is asked again")
				inform._rrm_tick(cfg); t = t + 100
				assert_eq(reqs[#reqs], "aa:bb:cc:dd:ee:55", "and only it -- the silent one stays benched")
				-- The bench expires: A gets one more try.
				t = t + inform.RRM_BENCH_SECONDS
				inform._rrm_tick(cfg); t = t + 100
				inform._rrm_tick(cfg); t = t + 100
				local saw_a = false
				for i = #reqs - 1, #reqs do if reqs[i] == "d2:cf:3e:f3:52:f5" then saw_a = true end end
				assert_true(saw_a, "after the bench the silent station is tried again")
			end)
			inform._rrmscan, inform._sysinfo, inform._time = o_rrm, o_sys, o_time
			inform._rrm_next_request, inform._rrm_rr, inform._rrm_asked = 0, 0, {}
			assert_contains(out, "answered none of", "the benching is logged")
			-- Three benchings in this scenario: A once, B once, and B again
			-- after its forgiveness was followed by two more unanswered asks.
			assert_eq(select(2, out:gsub("not asking again", "")), 3,
				"one log line per benching, never per skipped interval")
		end
	},
	{
		name = "inform: _warn_debug_overrides is silent by default and loud when the overrides are set",
		fn = function()
			assert_false(inform._warn_debug_overrides(nil), "no cfg")
			assert_false(inform._warn_debug_overrides({config = {}}), "nothing set")
			assert_false(inform._warn_debug_overrides({config = {debug_caps = {}}}), "empty table = unset")
			local out = with_stderr(function()
				assert_true(inform._warn_debug_overrides({config = {
					debug_caps = {wifi_caps2 = 0x41},
					debug_payload_extra = {uplink = {}},
				}}), "warns")
			end)
			assert_contains(out, "DEBUG OVERRIDES ACTIVE", "unmistakable")
			assert_contains(out, "wifi_caps2=0x41", "names the overridden mask")
			assert_contains(out, "uplink", "and the extra field")
			assert_contains(out, "does\nopenuf: not implement", "says what the risk is")
		end
	},
	{
		name = "inform: _populate_net_info warns when lan_cpueth has no MAC, and keeps the persisted identity",
		fn = function()
			-- A generic profile's eth1 on a DSA board, say. The MAC state.json
			-- persisted from the previous run is kept rather than informing
			-- as 00:00:00:00:00:00 -- but that hides the misconfiguration, so
			-- the log has to name it.
			local st = {mac = "00:00:5e:00:53:1a"}
			local out = with_stderr(function()
				inform._populate_net_info(st, {net = {lan_cpueth = "openuf-nosuch0"}})
			end)
			assert_contains(out, "cannot read a MAC", "warns")
			assert_contains(out, "openuf-nosuch0", "names the interface")
			assert_eq(st.mac, "00:00:5e:00:53:1a", "the persisted identity is kept")
		end
	},
	{
		name = "inform packet: handle_response refuses an IP Settings push with a malformed address",
		fn = function()
			-- These values are spliced into `ip addr`/`ip route` command lines
			-- by netconfig.lua, and pre-adoption the inform channel is plain
			-- HTTP under the well-known key. Nothing may run, and nothing may
			-- be recorded either -- a recorded static_ip would drive the
			-- DHCP-revert logic later.
			local st = sample_state()
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd) cmds[#cmds + 1] = cmd; return true end
			local cfg = {net = {lan_cpueth = "eth0"}}
			local out = with_stderr(function()
				inform.handle_response('{"_type":"setparam","system_cfg":'
					.. '"netconf.1.ip=10.0.0.5; reboot\\nnetconf.1.netmask=255.255.255.0\\n'
					.. 'route.1.gateway=10.0.0.1\\n"}', st, cfg)
				inform.handle_response('{"_type":"setparam","system_cfg":'
					.. '"netconf.1.ip=10.0.0.5\\nnetconf.1.netmask=255.255.255.0\\n'
					.. 'route.1.gateway=$(reboot)\\n"}', st, cfg)
			end)
			inform._netconfig._exec = orig
			assert_eq(#cmds, 0, "nothing was run")
			assert_nil(st.ip_mode, "nothing was recorded")
			assert_nil(st.static_ip, "no static address remembered")
			assert_eq(select(2, out:gsub("malformed", "")), 2, "each refusal is logged")
		end
	},
	{
		name = "inform packet: handle_response cmd block-sta ignores a malformed MAC",
		fn = function()
			local st = sample_state()
			local touched = false
			inform._firewall = {
				reconcile = function() touched = true end,
				deauth    = function() touched = true end,
			}
			local out = with_stderr(function()
				inform.handle_response(
					'{"_type":"cmd","cmd":"block-sta","mac":"aa:bb }\' ; reboot ; \'{"}', st)
			end)
			inform._firewall = { reconcile = function() end, deauth = function() end }
			assert_true(st.blocked_stas == nil, "state untouched")
			assert_false(touched, "firewall untouched")
			assert_contains(out, "malformed MAC", "and the refusal is logged")
		end
	},
	{
		name = "inform packet: a Locate persists the trigger it took over",
		fn = function()
			-- set-locate and unset-locate are two independent commands with
			-- nothing bounding the gap between them, so a restart lands there
			-- easily. Holding the snapshot only in memory means the process
			-- that stops the blink is not the one that started it and has
			-- nothing to put back -- on a board whose only LED belongs to a
			-- radio, that costs the activity light until someone notices.
			local st = sample_state()
			local writes = {}
			local orig_w, orig_r = inform._led._write_file, inform._led._read_file
			inform._led._write_file = function(path, contents)
				writes[#writes + 1] = {path = path, contents = contents}
				return true
			end
			inform._led._read_file = function(path)
				if path:find("/trigger", 1, true) then
					return "none timer [phy0tpt] phy1tpt\n"
				end
				return nil
			end
			local cfg = {led = "/sys/class/leds/mt76-phy0"}
			local ok, err = pcall(function()
				inform.handle_response('{"_type":"cmd","cmd":"set-locate"}', st, cfg)
				assert_true(st.locating, "locating set")
				assert_eq(st.locate_prev_trigger, "phy0tpt",
					"and the trigger it took over is in state, not just in memory")
				-- The restart: a fresh module with no in-memory snapshot.
				inform._led._saved_trigger = {}
				inform.handle_response('{"_type":"cmd","cmd":"unset-locate"}', st, cfg)
				assert_eq(writes[#writes].contents, "phy0tpt",
					"the persisted trigger is what gets restored")
				assert_nil(st.locate_prev_trigger, "and is cleared once spent")
			end)
			inform._led._write_file, inform._led._read_file = orig_w, orig_r
			inform._led._saved_trigger = {}
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a second set-locate and an led_enabled push mid-Locate leave the LED right",
		fn = function()
			local st = sample_state({led_enabled = true})
			local cur = "phy0tpt"
			local writes = {}
			local orig_w, orig_r = inform._led._write_file, inform._led._read_file
			inform._led._write_file = function(path, v)
				writes[#writes + 1] = {path = path, contents = v}
				if path:find("/trigger$") then cur = v end
				return true
			end
			inform._led._read_file = function(path)
				if path:find("/trigger$") then return "none [" .. cur .. "] timer phy0tpt\n" end
				return nil
			end
			inform._led._saved_trigger = {}
			local cfg = {led = "/sys/class/leds/mt76-phy0"}
			local ok, err = pcall(function()
				inform.handle_response('{"_type":"cmd","cmd":"set-locate"}', st, cfg)
				inform.handle_response('{"_type":"cmd","cmd":"set-locate"}', st, cfg)
				assert_eq(st.locate_prev_trigger, "phy0tpt", "the second Locate keeps the first snapshot")
				-- Restart between the two set-locates: no in-memory snapshot.
				inform._led._saved_trigger = {}
				inform.handle_response('{"_type":"cmd","cmd":"set-locate"}', st, cfg)
				assert_eq(st.locate_prev_trigger, "phy0tpt", "nor does a restart lose it")
				-- A config push mid-Locate repeats led_enabled.
				inform.handle_response('{"_type":"setparam","mgmt_cfg":"led_enabled=false\\n"}', st, cfg)
				assert_eq(cur, "timer", "the blink is not ended by the push")
				assert_false(st.led_enabled, "the choice is recorded")
				inform.handle_response('{"_type":"cmd","cmd":"unset-locate"}', st, cfg)
				assert_eq(cur, "none", "unset-locate applies the pushed off")
				assert_eq(writes[#writes].contents, "0", "dark, as chosen")
			end)
			inform._led._write_file, inform._led._read_file = orig_w, orig_r
			inform._led._saved_trigger = {}
			if not ok then error(err, 0) end
		end
	},
	{
		-- The one promise of "stop locating": the blink ends. A snapshot that
		-- cannot be restored (a trigger the kernel refuses, a write that does
		-- not take) must not leave the LED blinking.
		name = "inform packet: unset-locate ends the blink even when restoring the old trigger does not take",
		fn = function()
			local st = sample_state({led_enabled = nil})
			local cur = "phy0tpt"
			local orig_w, orig_r = inform._led._write_file, inform._led._read_file
			inform._led._write_file = function(path, v)
				-- This kernel no longer has the trigger the LED was on.
				if path:find("/trigger$") and v ~= "phy0tpt" then cur = v end
				return true
			end
			inform._led._read_file = function(path)
				if path:find("/trigger$") then return "none [" .. cur .. "] timer\n" end
				return nil
			end
			inform._led._saved_trigger = {}
			local cfg = {led = "/sys/class/leds/mt76-phy0"}
			local out
			local ok, err = pcall(function()
				out = with_stderr(function()
					inform.handle_response('{"_type":"cmd","cmd":"set-locate"}', st, cfg)
					assert_eq(cur, "timer", "blinking")
					assert_true(st.locating, "and reported as locating")
					inform.handle_response('{"_type":"cmd","cmd":"unset-locate"}', st, cfg)
				end)
				assert_eq(cur, "none", "the restore did not take, so the LED is put on none: no blink")
				assert_false(st.locating, "and no longer reported as locating")
			end)
			inform._led._write_file, inform._led._read_file = orig_w, orig_r
			inform._led._saved_trigger = {}
			if not ok then error(err, 0) end
			assert_contains(out, "Locate started", "the start is in the log")
			assert_contains(out, "was still blinking", "and so is the forced stop")
		end
	},
	{
		name = "inform packet: stopping a Locate returns the LED to its chosen idle state",
		fn = function()
			-- Restoring the trigger is not the whole idle state. A dedicated
			-- status LED's normal look is "trigger none, brightness on" --
			-- exactly what set_enabled leaves behind -- so restoring only the
			-- trigger brings it back on none/0, i.e. dark.
			local st = sample_state({led_enabled = true})
			local writes = {}
			local orig_w, orig_r = inform._led._write_file, inform._led._read_file
			inform._led._write_file = function(path, contents)
				writes[#writes + 1] = {path = path, contents = contents}
				return true
			end
			inform._led._read_file = function(path)
				if path:find("/trigger", 1, true) then return "[none] timer\n" end
				return nil
			end
			local cfg = {led = "/sys/class/leds/green:status"}
			local ok, err = pcall(function()
				inform.handle_response('{"_type":"cmd","cmd":"set-locate"}', st, cfg)
				inform.handle_response('{"_type":"cmd","cmd":"unset-locate"}', st, cfg)
				local last = writes[#writes]
				assert_eq(last.path, "/sys/class/leds/green:status/brightness",
					"the last write is the brightness, not the trigger")
				assert_eq(last.contents, "1", "and it puts the LED back on")
			end)
			-- Never pushed: the board's own default must be left alone.
			local st2 = sample_state()
			local n_before
			local ok2, err2 = pcall(function()
				inform.handle_response('{"_type":"cmd","cmd":"set-locate"}', st2, cfg)
				n_before = #writes
				inform.handle_response('{"_type":"cmd","cmd":"unset-locate"}', st2, cfg)
				assert_eq(#writes, n_before + 1,
					"one write -- the trigger restore -- and no brightness assertion")
			end)
			inform._led._write_file, inform._led._read_file = orig_w, orig_r
			inform._led._saved_trigger = {}
			if not ok then error(err, 0) end
			if not ok2 then error(err2, 0) end
		end
	},
	{
		name = "inform packet: a push with no switch block tears per-port VLAN down only when a ledger says it was applied",
		fn = function()
			-- Turning Port VLAN off does not always announce itself: a device
			-- that had it on and then has it unticked gets a full system_cfg
			-- with no switch.* keys at all. Absence counts as off -- but only
			-- while openUF holds a reversibility ledger, which is the proof it
			-- ever applied anything.
			local calls = {}
			local orig_sw = inform._switchvlan
			inform._switchvlan = {
				apply       = function() calls[#calls + 1] = "apply"; return false end,
				restore     = function(st, cfg)
					calls[#calls + 1] = "restore"; st.dsa_brlan_ports = nil; return true
				end,
				dsa_members = function() return {} end,
			}
			local cfg = {net = {lan_cpueth = "br-lan"}}
			local push = '{"_type":"setparam","system_cfg":"radio.status=enabled\\n"}'
			local function restores()
				local n = 0
				for _, c in ipairs(calls) do if c == "restore" then n = n + 1 end end
				return n
			end
			local ok, err = pcall(function()
				-- (apply(nil, ...) is still called and is a no-op by contract;
				-- what must not happen without a ledger is a teardown.)
				inform.handle_response(push, sample_state(), cfg)
				assert_eq(restores(), 0, "no ledger -> nothing to undo, no restore")
				local st = sample_state({dsa_brlan_ports = {"lan1", "lan2", "wan"}})
				inform.handle_response(push, st, cfg)
				assert_eq(calls[#calls], "restore", "a ledger makes the absence an off signal")
				assert_nil(st.dsa_brlan_ports, "and restore spent it, so it cannot flap")
				local st2 = sample_state({swvlan_backup = {["1"] = "0t 1 2 3 4"}})
				inform.handle_response(push, st2, cfg)
				assert_eq(calls[#calls], "restore", "the swconfig ledger counts the same way")
			end)
			inform._switchvlan = orig_sw
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: _parse_wifi_system_cfg drops malformed bcfilt and macacl MACs",
		fn = function()
			local blob = table.concat({
				"wireless.1.ssid=corp", "wireless.1.parent=radio0", "wireless.1.devname=ath0",
				"wireless.1.bcfilt.status=enabled",
				"wireless.1.bcfilt.1.mac=01:00:5e:00:00:fb", "wireless.1.bcfilt.1.status=enabled",
				"wireless.1.bcfilt.2.mac=01:00 }' ; reboot ; '{", "wireless.1.bcfilt.2.status=enabled",
				"aaa.1.ssid=corp", "aaa.1.wpa=2", "aaa.1.wpa.psk=hunter22",
				"aaa.1.wpa.key.1.mgmt=WPA-PSK",
				"macacl.status=enabled", "macacl.1.devname=ath0", "macacl.1.status=enabled",
				"macacl.1.acl.status=enabled", "macacl.1.acl.policy=allow",
				"macacl.1.acl.1.mac=02:11:22:33:44:55", "macacl.1.acl.1.status=enabled",
				"macacl.1.acl.2.mac=not-a-mac", "macacl.1.acl.2.status=enabled",
			}, "\n") .. "\n"
			local vaps
			local out = with_stderr(function()
				local _
				_, vaps = inform._parse_wifi_system_cfg(blob)
			end)
			assert_eq(#vaps, 1, "one vap")
			assert_eq(#vaps[1].bcfilt_macs, 1, "one blocker entry survives")
			assert_eq(vaps[1].bcfilt_macs[1], "01:00:5e:00:00:fb", "the well-formed one")
			assert_eq(#vaps[1].mac_filter_list, 1, "one filter entry survives")
			assert_eq(vaps[1].mac_filter_list[1], "02:11:22:33:44:55", "the well-formed one")
			assert_eq(select(2, out:gsub("malformed MAC", "")), 2, "both refusals logged")
		end
	},

	-- ── Adopted from upstream 2026-09-13: debug dump cap, startup reapply of
	--    IP settings, RRM collector housekeeping ──────────────────────────────
	{
		name = "inform packet: handle_response restarts the dump once it passes the cap",
		fn = function()
			-- debug_dump_file is append-only and written every few seconds,
			-- with no ceiling anywhere in the path; its usual home is a tmpfs
			-- /tmp shared with state.json and the package manager. Upstream
			-- measured 31.7 MB on one board.
			local st = sample_state()
			local path = "/tmp/openuf_test_dump_cap.log"
			os.remove(path)
			local pre = io.open(path, "w")
			pre:write(string.rep("x", 5000) .. "\nOLDMARKER\n")
			pre:close()
			inform.handle_response('{"_type":"noop"}', st,
				{ config = { debug_dump_file = path, debug_dump_max_bytes = 1024 } })
			local f = io.open(path, "r")
			local contents = f:read("*a")
			f:close()
			os.remove(path)
			assert_true(contents:find("OLDMARKER", 1, true) == nil,
				"the oversized previous contents are gone")
			assert_true(contents:find("restarted", 1, true) ~= nil,
				"a restart marker records why the history vanished")
			assert_true(contents:find('{"_type":"noop"}', 1, true) ~= nil,
				"the response that triggered the restart is still recorded")
			assert_true(#contents < 1024,
				"the file is back under the cap, not merely appended to")
		end
	},
	{
		name = "inform packet: handle_response appends while the dump is under the cap",
		fn = function()
			local st = sample_state()
			local path = "/tmp/openuf_test_dump_under.log"
			os.remove(path)
			local pre = io.open(path, "w")
			pre:write("OLDMARKER\n")
			pre:close()
			inform.handle_response('{"_type":"noop"}', st,
				{ config = { debug_dump_file = path, debug_dump_max_bytes = 1024 } })
			local f = io.open(path, "r")
			local contents = f:read("*a")
			f:close()
			os.remove(path)
			assert_true(contents:find("OLDMARKER", 1, true) ~= nil,
				"history below the cap is preserved -- the cap is not an unconditional truncate")
			assert_true(contents:find('{"_type":"noop"}', 1, true) ~= nil,
				"the new response was appended after it")
			-- Response lines stay untagged: the shape every grep recipe expects.
			assert_true(contents:match("Z {\"_type\"") ~= nil, "no tag between timestamp and response")
		end
	},
	{
		name = "inform packet: debug_dump_max_bytes = 0 disables the cap",
		fn = function()
			local st = sample_state()
			local path = "/tmp/openuf_test_dump_nocap.log"
			os.remove(path)
			local pre = io.open(path, "w")
			pre:write(string.rep("x", 5000) .. "\nOLDMARKER\n")
			pre:close()
			inform.handle_response('{"_type":"noop"}', st,
				{ config = { debug_dump_file = path, debug_dump_max_bytes = 0 } })
			local f = io.open(path, "r")
			local contents = f:read("*a")
			f:close()
			os.remove(path)
			assert_true(contents:find("OLDMARKER", 1, true) ~= nil,
				"an explicit 0 keeps the unbounded behaviour")
		end
	},
	{
		-- The static address is `ip addr` state only, so it dies with the
		-- reboot, and cfgversion matching means the controller replies noop and
		-- never re-pushes it. Without the startup reapply the device silently
		-- comes back on the board's own boot config.
		name = "inform packet: _reapply_static_ip reapplies a persisted static address at startup",
		fn = function()
			local st = sample_state({
				ip_mode        = "static",
				static_ip      = "172.19.0.50",
				static_netmask = "255.255.255.0",
				static_gateway = "172.19.0.1",
			})
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			local ok = inform._reapply_static_ip(st, {net = {lan_cpueth = "eth0"}})
			inform._netconfig._exec = orig
			assert_true(ok, "reapply reports success")
			assert_eq(#cmds, 3, "three shell commands (flush, add, route)")
			assert_contains(cmds[1], "ip addr flush dev eth0", "flushes the right interface")
			assert_contains(cmds[2], "172.19.0.50/24 dev eth0", "restores address and prefix")
			assert_contains(cmds[3], "172.19.0.1", "restores the default route")
		end
	},
	{
		name = "inform packet: _reapply_static_ip restores the pushed DNS servers too",
		fn = function()
			local st = sample_state({
				ip_mode    = "static",
				static_ip  = "172.19.0.50",
				static_dns = {"1.1.1.1", "9.9.9.9"},
			})
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			inform._reapply_static_ip(st, {net = {lan_cpueth = "eth0"}})
			inform._netconfig._exec = orig
			local resolv = cmds[#cmds]
			assert_contains(resolv, "nameserver 1.1.1.1", "primary nameserver restored")
			assert_contains(resolv, "nameserver 9.9.9.9", "secondary nameserver restored")
		end
	},
	{
		-- The board's own boot config already handles DHCP, and flushing to
		-- re-lease is the destructive no-op handle_response guards against.
		name = "inform packet: _reapply_static_ip does nothing on dhcp or when never pushed",
		fn = function()
			local cmds = {}
			local orig = inform._netconfig._exec
			inform._netconfig._exec = function(cmd)
				cmds[#cmds + 1] = cmd
				return true
			end
			local cfg = {net = {lan_cpueth = "eth0"}}
			assert_false(inform._reapply_static_ip(sample_state({ip_mode = "dhcp"}), cfg),
				"dhcp mode does not reapply")
			assert_false(inform._reapply_static_ip(sample_state(), cfg),
				"never-pushed IP Settings does not reapply")
			assert_false(inform._reapply_static_ip(
				sample_state({ip_mode = "static"}), cfg),
				"static mode with no recorded address does not reapply")
			inform._netconfig._exec = orig
			assert_eq(#cmds, 0, "no interface was touched in any of the three cases")
		end
	},
	{
		-- Upstream found this in its validation lab: usteer raised partway
		-- through handle_response, the AP moved to its pushed static address,
		-- and state.json never learned about it. _tick pcalls handle_response
		-- by design, so the error cost one log line -- but the startup reapply
		-- reads exactly these fields, so the address was unrecoverable after a
		-- reboot. The record has to be written as soon as the interface is
		-- changed, not after another 350 lines of shelling out.
		name = "inform packet: handle_response persists IP settings before the WiFi pass can raise",
		fn = function()
			local st = sample_state()
			local saved = nil
			local orig_save, orig_exec = inform._state.save, inform._netconfig._exec
			local orig_uci = inform._ucihelper
			inform._netconfig._exec = function() return true end
			inform._state.save = function(t)
				-- A copy of the last save before the raise (the rollback arm
				-- saves once before the change; nothing saves after the raise).
				saved = {ip_mode = t.ip_mode, static_ip = t.static_ip,
					static_netmask = t.static_netmask, static_gateway = t.static_gateway}
			end
			-- Everything after the IP branch blows up, the way usteer did.
			inform._ucihelper = setmetatable({
				begin_pass = function() end, end_pass = function() end,
				apply_config = function() error("boom: anything downstream can raise") end,
			}, {__index = orig_uci})

			local cfg = {net = {lan_cpueth = "eth0"}, config = {}}
			local resp = '{"_type":"setparam","system_cfg":"netconf.1.ip=172.19.0.50\\n'
				.. 'netconf.1.netmask=255.255.255.0\\nroute.1.gateway=172.19.0.1\\n'
				.. 'aaa.1.ssid=x\\nwireless.1.ssid=x\\nwireless.1.parent=radio0\\n"}'
			local ok = pcall(inform.handle_response, resp, st, cfg)

			inform._state.save, inform._netconfig._exec = orig_save, orig_exec
			inform._ucihelper = orig_uci

			assert_false(ok, "the downstream failure really did raise")
			assert_true(saved ~= nil, "state was saved anyway, before the raise")
			assert_eq(saved.ip_mode, "static", "ip_mode reached disk")
			assert_eq(saved.static_ip, "172.19.0.50", "static_ip reached disk")
			assert_eq(saved.static_gateway, "172.19.0.1", "static_gateway reached disk")
		end
	},
	{
		name = "inform: the RRM collector is checked once a minute, not every heartbeat",
		fn = function()
			-- collector_ensure forks `pgrep -f` to ask whether the background
			-- `ubus subscribe` child is alive. That ran on every 10-second
			-- heartbeat, but the subscription only dies when one of the
			-- hostapd objects it named goes away -- a config push, not a
			-- ten-second event.
			local orig = {rrm = inform._rrmscan, time = inform._time}
			local clock, checks = 4000, 0
			inform._time = function() return clock end
			inform._rrm_collector_next = 0
			inform._rrmscan = {
				collector_ensure = function() checks = checks + 1 end,
				harvest = function() return {}, {} end,
				hostapd_objects = function() return {} end,
				_now = function() return clock end,
			}
			local cfg = {config = {rrm_enrichment = true}}

			inform._rrm_tick(cfg)
			clock = clock + 10; inform._rrm_tick(cfg)
			clock = clock + 10; inform._rrm_tick(cfg)
			assert_eq(checks, 1, "one liveness check, not one per heartbeat")

			clock = clock + inform.RRM_COLLECTOR_CHECK_INTERVAL
			inform._rrm_tick(cfg)
			assert_eq(checks, 2, "and another once the interval is up")

			inform._rrmscan, inform._time = orig.rrm, orig.time
			inform._rrm_collector_next = 0
		end
	},
	{
		name = "inform: a bodiless 802.11k copy keeps what the beacon body proved",
		fn = function()
			-- hostapd sends each report on its control socket (with the body)
			-- and then over ubus (without). Landing in a later drain, the ubus
			-- copy replaced the named record: live, every row of one office
			-- report reached the controller unnamed, at 20 MHz on channel 42.
			local orig = {rrm = inform._rrmscan, time = inform._time,
				nxt = inform._rrm_next_request, cache = inform._rrm_cache}
			local clock = 5000
			inform._time = function() return clock end
			inform._rrm_collector_next = math.huge
			inform._rrm_next_request = math.huge
			inform._rrm_cache = {}
			local batch
			inform._rrmscan = {harvest = function() return batch, {} end}
			local cfg = {config = {rrm_enrichment = true}}

			batch = {{bssid = "00:00:5e:00:53:01", band = "na", channel = 48, bw = 80,
				essid = "Neighbour", security = "wpa2", signal = -70, seen_at = clock, body = true}}
			inform._rrm_tick(cfg)
			clock = clock + 10
			batch = {{bssid = "00:00:5e:00:53:01", band = "na", channel = 42,
				signal = -71, seen_at = clock}}
			inform._rrm_tick(cfg)
			local n = inform._rrm_neighbours[1]
			assert_eq(n.essid, "Neighbour", "name kept")
			assert_eq(n.security, "wpa2", "security kept")
			assert_eq(n.bw, 80, "width kept")
			assert_eq(n.channel, 48, "primary kept, not the centre channel")
			assert_eq(n.signal, -71, "the fresher level is taken")
			assert_eq(n.seen_at, clock, "and so is the fresher time")

			-- With nothing proven before, a bodiless record stands as it is.
			inform._rrm_cache = {}
			batch = {{bssid = "00:00:5e:00:53:01", band = "na", channel = 42,
				signal = -71, seen_at = clock}}
			inform._rrm_tick(cfg)
			assert_nil(inform._rrm_neighbours[1].essid, "no body, no name")
			assert_eq(inform._rrm_neighbours[1].channel, 42, "fixed-field channel")

			inform._rrmscan, inform._time = orig.rrm, orig.time
			inform._rrm_next_request, inform._rrm_cache = orig.nxt, orig.cache
			inform._rrm_collector_next = 0
		end
	},
	{
		name = "inform: a config push re-arms the RRM collector check immediately",
		fn = function()
			-- `wifi reload` takes every hostapd object the collector subscribed
			-- to away with it and kills the subscription. That is the one
			-- moment the check must not wait out its interval -- otherwise
			-- 802.11k enrichment is dead for up to a minute after every push,
			-- which is exactly when the neighbourhood is worth re-reading.
			local orig = {
				rrm = inform._rrmscan, time = inform._time,
				build = inform.build_json, packet = inform.build_packet,
				post = inform.http_post, parse = inform.parse_packet,
				handle = inform.handle_response, reload = inform._reload_if_changed,
				scan = inform._maybe_scan_neighbours, status = inform._write_status,
			}
			local clock, checks = 4000, 0
			inform._time = function() return clock end
			inform._reload_if_changed = function(_, _, last) return last end
			inform._maybe_scan_neighbours = function() end
			inform._write_status = function() end
			inform._rrmscan = {
				collector_ensure = function() checks = checks + 1 end,
				harvest = function() return {}, {} end,
				hostapd_objects = function() return {} end,
				_now = function() return clock end,
			}
			inform.build_json    = function() return "{}" end
			inform.build_packet  = function() return "pkt" end
			inform.http_post     = function() return "body" end
			inform.parse_packet  = function() return "{}" end
			inform.handle_response = function() return true end   -- config applied
			inform._rrm_collector_next = 0
			local cfg = {config = {rrm_enrichment = true}}
			local ctx = {interval = 10, backoff = 10}

			assert_eq(inform._tick({inform_url = "u"}, cfg, nil, ctx), 0,
				"a config was applied, so the AP re-informs at once")
			assert_eq(checks, 1, "the first heartbeat checked")
			-- Well inside the interval, so without the re-arm this would not.
			clock = clock + 10
			inform._tick({inform_url = "u"}, cfg, nil, ctx)
			assert_eq(checks, 2, "and the push re-armed the check straight away")

			inform._rrmscan, inform._time = orig.rrm, orig.time
			inform.build_json, inform.build_packet = orig.build, orig.packet
			inform.http_post, inform.parse_packet = orig.post, orig.parse
			inform.handle_response, inform._reload_if_changed = orig.handle, orig.reload
			inform._maybe_scan_neighbours, inform._write_status = orig.scan, orig.status
			inform._rrm_collector_next = 0
		end
	},
	{
		-- Turning rrm_enrichment off returned before collector_ensure AND
		-- before harvest, so a collector started while it was on kept
		-- appending to /tmp/openuf-rrm.jsonl with nothing left to drain it.
		-- The child is detached and reparented to init, so nothing else was
		-- going to clean it up either.
		name = "inform: _rrm_tick stops an orphaned collector once enrichment is switched off",
		fn = function()
			local orig_rrm, orig_time = inform._rrmscan, inform._time
			local stopped, ensured = 0, 0
			inform._rrmscan = {
				collector_running = function() return true end,
				collector_stop    = function() stopped = stopped + 1 end,
				collector_ensure  = function() ensured = ensured + 1 end,
				harvest           = function() return {}, {} end,
				hostapd_objects   = function() return {} end,
			}
			local clock = 1000
			inform._time = function() return clock end
			inform._rrm_collector_next = 0

			local cfg = {config = {rrm_enrichment = false}}
			assert_false(inform._rrm_tick(cfg), "still reports disabled")
			assert_eq(stopped, 1, "the stale collector is killed")
			assert_eq(ensured, 0, "and nothing is started in its place")

			-- Rate-limited on the collector's own liveness clock: this is a
			-- pgrep, and there is nothing to catch between checks.
			inform._rrm_tick(cfg)
			inform._rrm_tick(cfg)
			assert_eq(stopped, 1, "not re-run on every tick")
			clock = clock + inform.RRM_COLLECTOR_CHECK_INTERVAL
			inform._rrm_tick(cfg)
			assert_eq(stopped, 2, "checked again once the interval has passed")

			-- Nothing running is the steady state once it has been cleaned up,
			-- and must not turn into a pkill every interval forever.
			inform._rrmscan.collector_running = function() return false end
			clock = clock + inform.RRM_COLLECTOR_CHECK_INTERVAL
			inform._rrm_tick(cfg)
			assert_eq(stopped, 2, "no kill when there is no collector to kill")

			inform._rrmscan, inform._time = orig_rrm, orig_time
			inform._rrm_collector_next = 0
		end
	},

	{
		name = "inform: a build_json that throws still closes the sysinfo lookup pass",
		fn = function()
			-- The sysinfo pass memoizes /proc/net/arp, /tmp/dhcp.leases and the
			-- bucketed switch ARL for the length of one payload. Leaving it
			-- open past an error would feed the NEXT heartbeat this one's
			-- wired-host data -- clients that have since moved socket or
			-- changed address, reported where they used to be.
			local orig = {
				build_json = inform.build_json, sysinfo = inform._sysinfo,
				reload = inform._reload_if_changed, rrm = inform._rrm_tick,
				scan = inform._maybe_scan_neighbours, stderr = io.stderr,
			}
			io.stderr = {write = function() end}
			inform._reload_if_changed = function(_, _, last) return last end
			inform._rrm_tick = function() return false end
			inform._maybe_scan_neighbours = function() end
			local open_passes = 0
			inform._sysinfo = {
				begin_pass = function() open_passes = open_passes + 1 end,
				end_pass   = function() open_passes = open_passes - 1 end,
			}
			inform.build_json = function()
				inform._sysinfo.begin_pass()
				error("boom halfway through the payload")
			end
			inform._tick({inform_url = "http://unifi:8080/inform"}, nil, nil,
				{interval = 10, backoff = 10})

			inform.build_json, inform._sysinfo, inform._reload_if_changed,
				inform._rrm_tick, inform._maybe_scan_neighbours, io.stderr =
				orig.build_json, orig.sysinfo, orig.reload, orig.rrm, orig.scan, orig.stderr
			assert_eq(open_passes, 0, "the pass is closed even on the error path")
		end
	},

	-- ── The controller's interval, and the unhandled-surface ledger ──────────

	{
		name = "inform: _tick adopts the interval a noop names, clamped, and reverts when the next noop has none",
		fn = function()
			with_tick_env(function()
				local st, ctx = sample_state(), fresh_ctx()
				local o_ci = inform._controller_interval
				inform._controller_interval = nil
				inform._http_post = function() return response('{"_type":"noop","interval":30}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 30, "the controller's 30 s is adopted")
				inform._http_post = function() return response('{"_type":"noop","interval":1}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 1, "1 s is adopted: what a watched device gets")
				inform._http_post = function() return response('{"_type":"noop","interval":0}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 1, "0 is clamped up to INTERVAL_MIN")
				inform._http_post = function() return response('{"_type":"noop","interval":100000}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 300, "an hour is clamped down to INTERVAL_MAX")
				inform._http_post = function() return response('{"_type":"noop","interval":"soon"}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 10, "a non-number falls back to the device's own cadence")
				inform._http_post = function() return response('{"_type":"noop","interval":20}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 20, "and a later value moves it again")
				inform._http_post = function() return response('{"_type":"noop"}', st) end
				assert_eq(inform._tick(st, nil, nil, ctx), 10, "a noop with no interval means the default again")
				-- The backoff starts over from the CURRENT interval.
				inform._http_post = function() return response('{"_type":"noop","interval":30}', st) end
				inform._tick(st, nil, nil, ctx)
				inform._http_post = function() return nil, "connect failed" end
				local w
				with_stderr(function() w = inform._tick(st, nil, nil, ctx) end)
				assert_eq(w, 60, "first failure after a 30 s cadence backs off to 60")
				inform._controller_interval = o_ci
			end)
		end
	},
	{
		name = "inform: an unknown cmd lands in the ledger with its whole body",
		fn = function()
			local led = inform._unhandled
			led._reset("/tmp/openuf_test_unhandled_inform.json")
			local st = sample_state()
			local out = with_stderr(function()
				inform.handle_response('{"_type":"cmd","cmd":"mesh-halt","mac":"00:00:5e:00:53:01","device_id":"abc","psk":"secret"}', st)
			end)
			assert_contains(out, "cmd: mesh-halt", "still logged")
			local e = led.entry("cmd", "mesh-halt")
			assert_not_nil(e, "recorded")
			assert_eq(e.count, 1, "once")
			assert_eq(e.payload.cmd, "mesh-halt", "body kept")
			assert_eq(e.payload.mac, "00:00:5e:00:53:01", "with its fields")
			assert_eq(e.payload.psk, "<redacted>", "secret-named fields redacted")
			-- A handled cmd is NOT a ledger entry.
			with_stderr(function()
				inform.handle_response('{"_type":"cmd","cmd":"unblock-sta","mac":"00:00:5e:00:53:02"}', st)
			end)
			assert_nil(led.entry("cmd", "unblock-sta"), "handled commands are not recorded")
			led._reset()
		end
	},
	{
		name = "inform: an unknown response _type lands in the ledger; known ones do not",
		fn = function()
			local led = inform._unhandled
			led._reset("/tmp/openuf_test_unhandled_inform.json")
			local st = sample_state()
			inform.handle_response('{"_type":"stun-ping","target":"x"}', st)
			local e = led.entry("response", "stun-ping")
			assert_not_nil(e, "recorded")
			assert_eq(e.payload.target, "x", "body kept")
			inform.handle_response('{"_type":"noop","interval":10,"include_blocks":[]}', st)
			assert_eq(led.count(), 1, "a noop with only known fields adds nothing")
			led._reset()
		end
	},
	{
		name = "inform: a top-level field no handler reads is recorded under its own name",
		fn = function()
			local led = inform._unhandled
			led._reset("/tmp/openuf_test_unhandled_inform.json")
			local st = sample_state()
			inform.handle_response('{"_type":"noop","interval":10,"guest_token":"abc","new_thing":{"a":1}}', st)
			local e = led.entry("field", "noop.new_thing")
			assert_not_nil(e, "recorded")
			assert_eq(e.payload.new_thing.a, 1, "value kept under the field's own name")
			assert_eq(led.entry("field", "noop.guest_token").payload.guest_token, "<redacted>",
				"a secret-named field is redacted because it is keyed by its own name")
			assert_nil(led.entry("field", "noop.interval"), "known fields are not recorded")
			led._reset()
		end
	},
	{
		name = "inform: unknown mgmt_cfg keys reach the ledger with their value; recognized ones do not",
		fn = function()
			local led = inform._unhandled
			led._reset("/tmp/openuf_test_unhandled_inform.json")
			local st = sample_state({adopted = true})
			local resp = '{"_type":"setparam","mgmt_cfg":"cfgversion=abc\nstun_url=stun://192.0.2.4:3478/\n'
				.. 'selfrun_guest_mode=pass\nmesh_roam_mode=pass\n'
				.. 'capability=notif,notif-assoc-stat\nradius_secret=hunter2\nauthkey=00112233445566778899aabbccddeeff\nuse_aes_gcm=true\n"}'
			inform.handle_response(resp, st)
			-- selfrun_guest_mode is the guest portal's since 2026-11-17 and is
			-- read; a key nothing reads (made up here) is counted as ignored.
			assert_nil(led.entry("mgmt_cfg", "selfrun_guest_mode"), "selfrun_guest_mode is read now")
			local e = led.entry("mgmt_cfg", "mesh_roam_mode")
			assert_not_nil(e, "an unread key is recorded")
			assert_eq(e.payload.sample, "mesh_roam_mode", "example key")
			assert_eq(e.payload.value, "pass", "value kept -- it is the research target")
			assert_eq(e.payload.occurrences, 1, "occurrences in that blob")
			assert_nil(led.entry("mgmt_cfg", "stun_url"),
				"stun_url is recognized since the STUN client (stun.lua) reads it")
			assert_nil(led.entry("mgmt_cfg", "capability"),
				"capability is recognized since the connection tracker reads notif-assoc-stat from it")
			assert_eq(led.entry("mgmt_cfg", "radius_secret").payload.value, "<redacted>",
				"an unknown key with a secret-looking name keeps its name and loses its value")
			assert_nil(led.entry("mgmt_cfg", "authkey"), "authkey is recognized, never recorded")
			assert_nil(led.entry("mgmt_cfg", "cfgversion"), "cfgversion is recognized")
			assert_nil(led.entry("mgmt_cfg", "use_aes_gcm"), "use_aes_gcm is recognized")
			led._reset()
		end
	},
	{
		name = "inform: unknown system_cfg key shapes reach the ledger collapsed to <n> with one example",
		fn = function()
			local led = inform._unhandled
			led._reset("/tmp/openuf_test_unhandled_inform.json")
			local st = sample_state()
			local resp = '{"_type":"setparam","system_cfg":"guest.1.status=enabled\nguest.2.status=enabled\n'
				.. 'guest.1.token=zzz\nredirector.url=http://192.0.2.4/guest/s/default/\n'
				.. 'sshd.auth.passwd=enabled\n'
				.. 'aaa.1.wpa.psk=hunter2\nradio.1.channel=6\n"}'
			with_stderr(function() inform.handle_response(resp, st, {net = {lan_cpueth = "eth0"}}) end)
			local e = led.entry("system_cfg", "guest.<n>.status")
			assert_not_nil(e, "recorded once per key shape")
			assert_eq(e.payload.occurrences, 2, "both indices counted")
			assert_eq(e.payload.sample, "guest.1.status", "first full key kept")
			assert_eq(e.payload.value, "enabled", "with its value")
			assert_eq(led.entry("system_cfg", "guest.<n>.token").payload.value, "<redacted>", "token redacted")
			assert_nil(led.entry("system_cfg", "redirector.url"), "the guest portal reads redirector.url now")
			assert_eq(led.entry("system_cfg", "sshd.auth.passwd").payload.value,
				"enabled", "a plain unknown key keeps its value")
			assert_nil(led.entry("system_cfg", "aaa.<n>.wpa.psk"), "recognized prefixes are never recorded")
			assert_nil(led.entry("system_cfg", "radio.<n>.channel"), "nor radio.*")
			led._reset()
		end
	},
	{
		name = "inform: _tick flushes the ledger, so a new entry is on disk after the heartbeat that saw it",
		fn = function()
			with_tick_env(function()
				local led = inform._unhandled
				local FILE = "/tmp/openuf_test_unhandled_tick.json"
				os.remove(FILE)
				led._reset(FILE)
				led.load()
				local st, ctx = sample_state(), fresh_ctx()
				inform._http_post = function() return response('{"_type":"cmd","cmd":"mesh-halt"}', st) end
				with_stderr(function() inform._tick(st, nil, nil, ctx) end)
				local f = io.open(FILE, "r")
				assert_not_nil(f, "written by the tick")
				local raw = f:read("*a"); f:close()
				local doc = require("cjson").decode(raw)
				assert_not_nil(doc.entries["cmd/mesh-halt"], "with the entry")
				assert_eq(doc.entries["cmd/mesh-halt"].payload.cmd, "mesh-halt", "and its body")
				os.remove(FILE)
				led._reset()
			end)
		end
	},

	-- ── sysconf, l2guard and the 11k-scan request ─────────────────────────

	{
		name = "inform: a setparam with timezone/ntp/cron keys hands the parsed blocks to sysconf.apply",
		fn = function()
			local orig, real = inform._sysconf, dofile("openuf/sysconf.lua")
			local got
			inform._sysconf = {parse = real.parse, apply = function(p) got = p; return {} end}
			local st = sample_state()
			local resp = '{"_type":"setparam","system_cfg":"system.timezone=IST-5:30\nntpclient.status=enabled\n'
				.. 'ntpclient.1.server=0.ubnt.pool.ntp.org\ncron.status=enabled\ncron.1.status=enabled\n'
				.. 'cron.1.job.1.schedule=0 4 * * *\ncron.1.job.1.cmd=syswrapper.sh 11k-scan\n"}'
			with_stderr(function() inform.handle_response(resp, st, {net = {lan_cpueth = "eth0"}}) end)
			inform._sysconf = orig
			assert_not_nil(got, "apply called")
			assert_eq(got.timezone, "IST-5:30", "timezone parsed")
			assert_eq(got.ntp.servers[1], "0.ubnt.pool.ntp.org", "ntp parsed")
			assert_eq(got.cron.jobs[1].cmd, "syswrapper.sh 11k-scan", "cron parsed")
			-- A push without the blocks never calls apply.
			got = nil
			inform._sysconf = {parse = real.parse, apply = function(p) got = p; return {} end}
			with_stderr(function()
				inform.handle_response('{"_type":"setparam","system_cfg":"radio.1.channel=6\n"}', st, {net = {lan_cpueth = "eth0"}})
			end)
			inform._sysconf = orig
			assert_nil(got, "no blocks, no apply")
		end
	},
	{
		name = "inform: a setparam with the syslog block keeps the target in state and syncs remotelog",
		fn = function()
			local orig, real = inform._remotelog, dofile("openuf/remotelog.lua")
			local synced = {}
			inform._remotelog = {parse = real.parse, is_valid_hash_id = real.is_valid_hash_id,
				line_tag = real.line_tag,
				new_hash_id = function() return "00005e0053100001" end,
				sync = function(t, ident) synced[#synced + 1] = {t = t, ident = ident}; return "x" end}
			local st = sample_state()
			local key = string.rep("ab", 32)
			local ok, err = pcall(function()
				with_stderr(function()
					inform.handle_response('{"_type":"setparam","system_cfg":"syslog.status=enabled\\n'
						.. 'syslog.remote.status=enabled\\nsyslog.remote.encrypt=enabled\\n'
						.. 'syslog.remote.ip=192.0.2.10\\nsyslog.remote.port=5514\\n'
						.. 'syslog.remote.key=' .. key .. '\\n"}', st, {net = {lan_cpueth = "eth0"}})
				end)
				assert_eq(#synced, 1, "synced once")
				assert_eq(st.remotelog.ip, "192.0.2.10", "target kept for the next start")
				assert_eq(st.remotelog.key, key, "with its key")
				assert_eq(st.hash_id, "00005e0053100001", "an encrypted target makes the hash_id")
				assert_eq(synced[1].ident.hash_id, "00005e0053100001", "and the forwarder is told it")
				assert_eq(synced[1].ident.host, "testap", "with the hostname")
				-- Turned off on the controller: the block arrives disabled.
				with_stderr(function()
					inform.handle_response('{"_type":"setparam","system_cfg":"syslog.status=disabled\\n"}',
						st, {net = {lan_cpueth = "eth0"}})
				end)
				assert_nil(st.remotelog, "target gone from state")
				assert_nil(synced[2].t, "remotelog told to stop")
				-- A push without the block changes nothing.
				st.remotelog = {ip = "192.0.2.10", port = 514}
				with_stderr(function()
					inform.handle_response('{"_type":"setparam","system_cfg":"radio.1.channel=6\\n"}',
						st, {net = {lan_cpueth = "eth0"}})
				end)
				assert_eq(#synced, 2, "no sync")
				assert_eq(st.remotelog.ip, "192.0.2.10", "state untouched")
			end)
			inform._remotelog = orig
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: the syslog keys remotelog reads are recognised; any other syslog key stays in the ledger",
		fn = function()
			local function known(k)
				for _, pat in ipairs(inform.RECOGNIZED_SYSTEM_CFG) do
					if k:match(pat) then return true end
				end
				return false
			end
			for _, k in ipairs({"syslog.status", "syslog.remote.status", "syslog.remote.encrypt",
				"syslog.remote.ip", "syslog.remote.port", "syslog.remote.key"}) do
				assert_true(known(k), k .. " is read")
			end
			assert_false(known("syslog.file.status"), "a key nothing reads is not claimed as handled")
			assert_false(known("syslog.level"), "a key nothing reads is not claimed as handled")
		end
	},
	{
		name = "inform: forgetting the controller stops remote logging",
		fn = function()
			local orig = inform._remotelog
			local got = "unset"
			inform._remotelog = {sync = function(t) got = t end}
			local ok, err = pcall(function() with_stderr(function() inform._forget_controller({}, {}) end) end)
			inform._remotelog = orig
			if not ok then error(err, 0) end
			assert_nil(got, "sync(nil): forwarder stopped, the board's own server back")
		end
	},
	{
		name = "inform: _remotelog_resync restarts a lost forwarder once a minute, and only for an encrypted target",
		fn = function()
			local orig, o_time, o_next, o_save = inform._remotelog, inform._time, inform._remotelog_next, inform._state.save
			local real = dofile("openuf/remotelog.lua")
			local syncs, saves, now = 0, 0, 1000
			inform._remotelog = {is_valid_hash_id = real.is_valid_hash_id, line_tag = real.line_tag,
				new_hash_id = function() return "00005e0053100002" end,
				supported = function() return true end,
				sync = function() syncs = syncs + 1; return "encrypted" end}
			inform._time = function() return now end
			inform._remotelog_next = 0
			inform._state.save = function() saves = saves + 1 end
			local ok, err = pcall(function()
				local st = sample_state()
				assert_false(inform._remotelog_resync(st, {config = {}}), "no target: nothing")
				st.remotelog = {ip = "192.0.2.20", port = 514}
				assert_false(inform._remotelog_resync(st, {config = {}}), "plain target: logd keeps itself running")
				assert_eq(syncs, 0, "no sync")
				st.remotelog = {ip = "192.0.2.10", port = 5514, encrypt = true, key = string.rep("ab", 32)}
				assert_true(inform._remotelog_resync(st, {config = {}}), "encrypted: checked")
				assert_eq(syncs, 1, "synced")
				assert_eq(st.hash_id, "00005e0053100002", "hash_id made on the way")
				assert_eq(saves, 1, "and saved")
				now = now + 30
				inform._remotelog_resync(st, {config = {}})
				assert_eq(syncs, 1, "not again within the minute")
				now = now + 31
				inform._remotelog_resync(st, {config = {}})
				assert_eq(syncs, 2, "again after it")
			end)
			inform._remotelog, inform._time, inform._remotelog_next, inform._state.save = orig, o_time, o_next, o_save
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: a setparam with the ebtables block records the intent in state and reconciles l2guard on the AP VAPs",
		fn = function()
			local orig_l2, real_uci = inform._l2guard, inform._ucihelper
			local real_l2 = dofile("openuf/l2guard.lua")
			local calls = {}
			inform._l2guard = {parse = real_l2.parse, spec_from = real_l2.spec_from,
				reconcile = function(spec, names) calls[#calls + 1] = {spec = spec, names = names}; return 3 end}
			inform._ucihelper = {ap_ifnames = function() return {"phy0-ap0", "phy1-ap0"} end}
			local st = sample_state()
			local resp = '{"_type":"setparam","system_cfg":"ebtables.status=enabled\n'
				.. 'ebtables.1.cmd=-t nat -A PREROUTING --in-interface ath0 -d BGA -j DROP\n'
				.. 'ebtables.2.cmd=-t broute -A BROUTING --vlan-id 10 -p 802_1Q -j DROP\n'
				.. 'ebtables.3.cmd=-t filter -A FORWARD -j ACCEPT\n"}'
			local out = with_stderr(function() inform.handle_response(resp, st, nil) end)
			inform._l2guard, inform._ucihelper = orig_l2, real_uci
			assert_eq(#calls, 1, "reconciled once")
			assert_true(calls[1].spec.bpdu, "bpdu on")
			assert_true(calls[1].spec.tagdrop, "tagdrop on")
			assert_eq(table.concat(calls[1].names, ","), "phy0-ap0,phy1-ap0", "on the live AP VAPs")
			assert_true(st.l2guard.bpdu and st.l2guard.tagdrop, "intent persisted")
			assert_eq(st.l2guard.ifnames[2], "phy1-ap0", "names persisted for the startup rebuild")
			assert_contains(out, 'unrecognised ebtables rule shape, not applied: "-t filter -A FORWARD -j ACCEPT"', "unknown shape logged")
			-- Wireless not answering: the last known names are reused.
			inform._l2guard = {parse = real_l2.parse, spec_from = real_l2.spec_from,
				reconcile = function(spec, names) calls[#calls + 1] = {spec = spec, names = names}; return 0 end}
			inform._ucihelper = {ap_ifnames = function() return {} end}
			with_stderr(function() inform.handle_response(resp, st, nil) end)
			inform._l2guard, inform._ucihelper = orig_l2, real_uci
			assert_eq(table.concat(calls[2].names, ","), "phy0-ap0,phy1-ap0", "fell back to the recorded names")
			-- Gate off: reconcile is still called, with everything false, so the table is torn down.
			inform._l2guard = {parse = real_l2.parse, spec_from = real_l2.spec_from,
				reconcile = function(spec, names) calls[#calls + 1] = {spec = spec, names = names}; return 0 end}
			inform._ucihelper = {ap_ifnames = function() return {"phy0-ap0"} end}
			with_stderr(function()
				inform.handle_response('{"_type":"setparam","system_cfg":"ebtables.status=disabled\n"}', st, nil)
			end)
			inform._l2guard, inform._ucihelper = orig_l2, real_uci
			assert_false(calls[3].spec.bpdu or calls[3].spec.tagdrop, "torn down")
		end
	},
	{
		name = "inform: _l2guard_resync rebuilds once a minute when the VAP list changed, never on an empty answer",
		fn = function()
			local orig = {l2 = inform._l2guard, uci = inform._ucihelper, time = inform._time,
				save = inform._state.save, stderr = io.stderr}
			io.stderr = {write = function() end}
			local rebuilt, saves = {}, 0
			inform._l2guard = {reconcile = function(_, names) rebuilt[#rebuilt + 1] = table.concat(names, ",") end}
			inform._state.save = function() saves = saves + 1 end
			local live = {"phy0-ap0"}
			inform._ucihelper = {ap_ifnames = function() return live end}
			local now = 5000
			inform._time = function() return now end
			inform._l2guard_next = 0
			local st = {l2guard = {bpdu = true, tagdrop = true, ifnames = {"phy0-ap0"}}}

			local same = inform._l2guard_resync(st)
			live = {"phy0-ap0", "phy0-ap1"}
			now = now + 10
			local too_soon = inform._l2guard_resync(st)
			now = now + 60
			local changed = inform._l2guard_resync(st)
			live = {}
			now = now + 60
			local empty = inform._l2guard_resync(st)
			local off = inform._l2guard_resync({l2guard = {bpdu = false, tagdrop = false, ifnames = {}}})

			inform._l2guard, inform._ucihelper, inform._time, inform._state.save, io.stderr =
				orig.l2, orig.uci, orig.time, orig.save, orig.stderr
			inform._l2guard_next = 0

			assert_false(same, "unchanged list: nothing")
			assert_false(too_soon, "rate-limited")
			assert_true(changed, "a new VAP rebuilds")
			assert_eq(rebuilt[1], "phy0-ap0,phy0-ap1", "on the new list")
			assert_eq(table.concat(st.l2guard.ifnames, ","), "phy0-ap0,phy0-ap1", "which is recorded")
			assert_eq(saves, 1, "and saved")
			assert_false(empty, "an empty answer is 'not up', not 'no VAPs'")
			assert_eq(#rebuilt, 1, "so the table is left alone")
			assert_false(off, "nothing enforced, nothing to resync")
		end
	},
	{
		name = "inform: a factory reset, from the controller or reset-inform, forgets the controller's leftovers",
		fn = function()
			local orig = {l2 = inform._l2guard, fw = inform._firewall, sc = inform._sysconf,
				mtime = inform._state_mtime, load = inform._state.load, stderr = io.stderr}
			io.stderr = {write = function() end}
			local l2calls, crons = {}, {}
			inform._l2guard = {reconcile = function(spec, names) l2calls[#l2calls + 1] = {spec = spec, n = #names} end}
			inform._firewall = {reconcile = function() end}
			inform._sysconf = {apply_cron = function(c) crons[#crons + 1] = c end}

			-- 1. The controller's setdefault.
			inform._controller_interval = 300
			local ok, err = pcall(inform.handle_response, '{"_type":"setdefault"}',
				sample_state({adopted = true, l2guard = {bpdu = true, tagdrop = true, ifnames = {"x"}}}),
				{config = {}})
			local interval_after_setdefault = inform._controller_interval

			-- 2. An out-of-process reset-inform, seen through the state-file reload.
			inform._controller_interval = 300
			inform._state_mtime = function() return "reset" end
			inform._state.load = function() return {adopted = false} end
			local st = sample_state({adopted = true, l2guard = {bpdu = true, tagdrop = true, ifnames = {"x"}}})
			inform._reload_if_changed(st, {config = {}}, "before")
			local interval_after_reset = inform._controller_interval
			-- 3. A reload that stays adopted forgets nothing.
			inform._controller_interval = 300
			inform._state.load = function() return {adopted = true} end
			inform._reload_if_changed(sample_state({adopted = true}), {config = {}}, "before")
			local interval_kept = inform._controller_interval

			inform._l2guard, inform._firewall, inform._sysconf, inform._state_mtime,
				inform._state.load, io.stderr =
				orig.l2, orig.fw, orig.sc, orig.mtime, orig.load, orig.stderr
			inform._controller_interval = nil

			assert_true(ok, tostring(err))
			assert_eq(#l2calls, 2, "the l2guard table is torn down on both paths, and only those")
			assert_nil(l2calls[1].spec, "with nothing to enforce, which only deletes the table")
			assert_nil(l2calls[2].spec, "on the reset-inform path too")
			assert_eq(#crons, 2, "the controller's cron block is removed on both paths")
			assert_false(crons[1].enabled, "by applying an empty, disabled cron block")
			assert_nil(interval_after_setdefault, "the controller's interval is forgotten")
			assert_nil(interval_after_reset, "on both paths")
			assert_eq(interval_kept, 300, "a reload that stays adopted keeps it")
		end
	},
	{
		name = "inform: an 11k-scan request file makes the next heartbeat scan every radio and is consumed",
		fn = function()
			local FILE = "/tmp/openuf_test_scan_request"
			local o_file, o_uci, o_time = inform.SCAN_REQUEST_FILE, inform._ucihelper, inform._time
			local o_stats, o_freqs = inform._sysinfo.radio_stats, inform._sysinfo.phy_frequencies
			inform._sysinfo.radio_stats = function() return {} end
			inform._sysinfo.phy_frequencies = function() return nil end
			inform._scan_jobs = {}
			inform.SCAN_REQUEST_FILE = FILE
			local cmds = {}
			inform._ucihelper = {
				get_radio_table = function() return {{name = "radio0"}, {name = "radio1"}} end,
				get_ifname_for_radio = function(r) return r == "radio0" and "phy0-ap0" or "phy1-ap0" end,
				-- radio1's iw fails: no scan-ok on stdout.
				_popen = function(c) cmds[#cmds + 1] = c; return c:find("phy0", 1, true) and "scan-ok\n" or "" end,
			}
			inform._time = function() return 1700000000 end
			local function write_request(t) local f = io.open(FILE, "w"); f:write(tostring(t), "\n"); f:close() end
			local ok, err = pcall(function()
				-- Fresh request: scans, even on the first pass and with the interval option off.
				write_request(1700000000 - 30)
				local ctx = {}
				local out = with_stderr(function()
					assert_true(inform._maybe_scan_neighbours({config = {neighbour_scan_interval = 0}}, ctx), "queued")
					-- The sweeps run on the heartbeats that follow, one radio each.
					assert_true(inform._scan_job_tick(), "radio0")
					assert_true(inform._scan_job_tick(), "radio1")
					assert_false(inform._scan_job_tick(), "drained")
				end)
				assert_eq(#cmds, 2, "one scan per radio")
				assert_contains(cmds[1], "iw dev phy0-ap0 scan ap-force", "radio0, forced")
				assert_contains(cmds[2], "iw dev phy1-ap0 scan ap-force", "radio1, forced")
				assert_nil(io.open(FILE, "r"), "request consumed")
				assert_contains(out, "11k-scan requested", "logged")
				assert_contains(out, "11k-scan: iw refused to scan phy1-ap0", "the refused sweep is visible")
				assert_eq(inform._scan_all_radios({}), 2, "both radios queued (a refusal shows at sweep time, not here)")
				inform._scan_jobs = {}
				for _ = 3, #cmds do table.remove(cmds) end
				-- Stale request: consumed, ignored, nothing issued.
				write_request(1700000000 - 3600)
				out = with_stderr(function()
					assert_false(inform._maybe_scan_neighbours({config = {neighbour_scan_interval = 0}}, ctx), "not scanned")
				end)
				assert_eq(#cmds, 2, "no new scan")
				assert_nil(io.open(FILE, "r"), "stale request removed too")
				assert_contains(out, "stale 11k-scan request", "logged")
				-- No request, interval off: nothing.
				assert_false(inform._maybe_scan_neighbours({config = {neighbour_scan_interval = 0}}, ctx), "quiet")
			end)
			inform.SCAN_REQUEST_FILE, inform._ucihelper, inform._time = o_file, o_uci, o_time
			inform._sysinfo.radio_stats, inform._sysinfo.phy_frequencies = o_stats, o_freqs
			inform._scan_jobs = {}
			os.remove(FILE)
			if not ok then error(err, 0) end
		end
	},
	{
		-- state.save keeps state.json in the bootstrap account's group (0660)
		-- only while that account is configured; its gid comes from /etc/passwd.
		name = "inform: _sync_bootstrap_account hands state the account's group, and takes it back",
		fn = function()
			local o_run, o_read, o_gid = inform._run_cmd, inform._read_file, inform._state.share_gid
			inform._run_cmd = function() return "" end
			inform._read_file = function(path)
				if path == inform.PASSWD_FILE then
					return "root:x:0:0:root:/root:/bin/ash\nubnt:x:901:902:openUF bootstrap:/var:/opt/openuf/hook/adopt-shell.sh\n"
				end
				return nil
			end
			local ok, err = pcall(function()
				inform._sync_bootstrap_account(false, "ubnt")
				assert_eq(inform._state.share_gid, 902, "the account's primary gid")
				inform._sync_bootstrap_account(true, nil)
				assert_eq(inform._state.share_gid, false, "no account configured: owner-only again")
				inform._sync_bootstrap_account(false, "nobody-here")
				assert_eq(inform._state.share_gid, false, "an account not in /etc/passwd: owner-only")
			end)
			inform._run_cmd, inform._read_file, inform._state.share_gid = o_run, o_read, o_gid
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _sync_bootstrap_account skips passwd when /etc/shadow already shows the wanted state",
		fn = function()
			local o_run, o_read = inform._run_cmd, inform._read_file
			local calls = {}
			inform._run_cmd = function(c) calls[#calls + 1] = c; return "" end
			local shadow
			inform._read_file = function(path)
				if path == inform.SHADOW_FILE then return shadow end
				return o_read(path)
			end
			local ok, err = pcall(function()
				shadow = "root::0:0:99999:7:::\nubnt:!$1$abc$def:19000:0:99999:7:::\n"
				assert_true(inform._account_locked("ubnt"), "locked hash recognised")
				inform._sync_bootstrap_account(true, "ubnt")
				assert_eq(#calls, 0, "already locked: no passwd -l, no log noise")
				inform._sync_bootstrap_account(false, "ubnt")
				assert_eq(#calls, 1, "locked but should be open: unlocked")
				assert_contains(calls[1], "passwd -u", "unlock")
				shadow = "ubnt:$1$abc$def:19000:0:99999:7:::\n"
				assert_false(inform._account_locked("ubnt"), "open hash recognised")
				inform._sync_bootstrap_account(false, "ubnt")
				assert_eq(#calls, 1, "already open: nothing")
				inform._sync_bootstrap_account(true, "ubnt")
				assert_eq(#calls, 2, "open but should be locked: locked")
				assert_contains(calls[2], "passwd -l", "lock")
				shadow = nil
				assert_nil(inform._account_locked("ubnt"), "unknown without the file")
				inform._sync_bootstrap_account(true, "ubnt")
				assert_eq(#calls, 3, "unknown state: act as before")
				shadow = "root::0:0:99999:7:::\n"
				assert_nil(inform._account_locked("ubnt"), "unknown when the user is missing")
			end)
			inform._run_cmd, inform._read_file = o_run, o_read
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: device-level bandsteering block parses as captured (prefer_5g, equal, off)",
		fn = function()
			-- Captured on 10.4.57 2026-09-27 with wifi_caps 0xC claimed, two
			-- dual-band WLANs, and the device's Band Steering set to each mode.
			local pairs_blk = "bandsteering.1.status=enabled\n"
				.. "bandsteering.1.vap.1.devname=ath1\nbandsteering.1.vap.2.devname=ath3\n"
				.. "bandsteering.2.status=enabled\n"
				.. "bandsteering.2.vap.1.devname=ath0\nbandsteering.2.vap.2.devname=ath2\n"
			local on = inform._parse_bandsteering_system_cfg("# bandsteering\n"
				.. "bandsteering.status=enabled\nbandsteering.mode=prefer_5g\n" .. pairs_blk)
			assert_true(on.enabled, "prefer_5g is enabled")
			assert_eq(on.mode, "prefer_5g", "mode read")
			local eq = inform._parse_bandsteering_system_cfg(
				"bandsteering.status=enabled\nbandsteering.mode=equal\n" .. pairs_blk)
			assert_eq(eq.mode, "equal", "equal read")
			local off = inform._parse_bandsteering_system_cfg(
				"# bandsteering\nbandsteering.status=disabled\n")
			assert_false(off.enabled, "off is disabled")
			assert_nil(off.mode, "and carries no mode")
			assert_nil(inform._parse_bandsteering_system_cfg("wireless.1.devname=ath0\n"),
				"no block (bit not claimed) is nil, not off")
			-- A pair's own status line is not the device's.
			assert_nil(inform._parse_bandsteering_system_cfg(pairs_blk),
				"bandsteering.<n>.status is not bandsteering.status")
		end
	},
	{
		name = "inform: device Band Steering prefer_5g turns steering on; off and equal leave per-WLAN alone",
		fn = function()
			local orig_stderr = io.stderr
			local logged = {}
			io.stderr = {write = function(_, ...)
				for _, v in ipairs({...}) do logged[#logged + 1] = tostring(v) end
			end}
			inform._warned_bandsteering_mode = false
			local none = {{no2ghz_oui = false}}
			local wlan_on = {{no2ghz_oui = true}}
			local pf = "bandsteering.status=enabled\nbandsteering.mode=prefer_5g\n"
			local eq = "bandsteering.status=enabled\nbandsteering.mode=equal\n"
			local off = "bandsteering.status=disabled\n"

			assert_true(inform._steering_flags(none, pf), "device prefer_5g steers")
			assert_false(inform._steering_flags(none, off), "device off, WLANs off: none")
			assert_true(inform._steering_flags(wlan_on, off),
				"device off does not override a WLAN's own Band Steering")
			assert_false(inform._steering_flags(none, ""), "no block: per-WLAN only")
			assert_true(inform._steering_flags(wlan_on, ""), "no block, WLAN on: steers")

			assert_false(inform._steering_flags(none, eq), "equal is not faked as prefer_5g")
			assert_true(inform._steering_flags(wlan_on, eq), "equal leaves per-WLAN steering")
			local out = table.concat(logged)
			assert_true(out:find("equal", 1, true) ~= nil, "equal is reported")
			local n = #logged
			inform._steering_flags(none, eq)
			assert_eq(#logged, n, "once")

			local _, ra = inform._steering_flags({{roam_assist_enabled = true}}, pf)
			assert_true(ra, "Roaming Assistant still reported")

			io.stderr = orig_stderr
			inform._warned_bandsteering_mode = false
		end
	},
	{
		name = "inform packet: _post_notif sends the heartbeat's payload again as a notification inform, once",
		fn = function()
			local st = sample_state()
			local cjson = require("cjson")
			local o_bp, o_post, o_pending = inform.build_packet, inform.http_post, inform._pending_notif
			local posted = {}
			inform.build_packet = function(json) return json end
			inform.http_post = function(url, pkt) posted[#posted + 1] = {url = url, body = pkt}; return "ok" end
			local ok, err = pcall(function()
				inform._pending_notif = {event_string = "EVT_AP_QuickScanEvent", radio = "na", radio_name = "radio1",
					channel = 36, width = 80, center_freq = 5210, utilization = 30, interference = 15}
				local heartbeat = '{"mac":"ac:10:07:6f:c6:70","model":"U6IW","vap_table":[],"radio_table":[{"name":"radio1"}]}'
				assert_true(inform._post_notif(st, nil, heartbeat), "delivered")
				assert_eq(#posted, 1, "one POST")
				assert_eq(posted[1].url, st.inform_url, "to the inform URL")
				local sent = cjson.decode(posted[1].body)
				assert_eq(sent.inform_as_notif, true, "flagged as a notification inform")
				assert_eq(sent.notif_reason, "event", "reason: a device event (devmgr.l's enum)")
				assert_eq(sent.notif_payload.event_string, "EVT_AP_QuickScanEvent", "the handler's name in the payload")
				assert_eq(sent.notif_payload.channel, 36, "the row")
				assert_eq(sent.mac, "ac:10:07:6f:c6:70", "the heartbeat's identity fields ride along")
				assert_contains(posted[1].body, '"vap_table":[]', "empty lists stay lists")
				assert_nil(inform._pending_notif, "consumed")
				assert_eq(inform._post_notif(st, nil, heartbeat), false, "nothing pending: nothing sent")
				assert_eq(#posted, 1, "still one POST")
				-- A transport failure drops the event rather than retrying forever.
				inform.http_post = function() return nil, "connection refused" end
				inform._pending_notif = {event_string = "EVT_AP_QuickScanEvent"}
				assert_eq(inform._post_notif(st, nil, heartbeat), false, "not delivered")
				assert_nil(inform._pending_notif, "and not kept")
			end)
			inform.build_packet, inform.http_post, inform._pending_notif = o_bp, o_post, o_pending
			if not ok then error(err, 0) end
		end
	},
	{
		-- Every 10.x controller sends capability=notif,notif-assoc-stat in
		-- mgmt_cfg (captured on 10.4.57, PROTOCOL-VALIDATION.md). It is the
		-- only signal that the controller wants STA_ASSOC_TRACKER notifs.
		name = "inform: mgmt_cfg capability notif-assoc-stat is recorded and persisted",
		fn = function()
			local st = sample_state()
			inform._rrm_collector_next = 999
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"capability=notif,notif-assoc-stat\\ncfgversion=2\\n"}', st)
			assert_eq(st.notif_assoc_stat, true, "asked")
			assert_eq(inform._rrm_collector_next, 0, "the collector check is re-armed at once")
			inform._rrm_collector_next = 999
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"capability=notif,notif-assoc-stat\\ncfgversion=2\\n"}', st)
			assert_eq(inform._rrm_collector_next, 999, "but not by a setparam that changes nothing")
			inform._rrm_collector_next = 0
			assert_eq(state.FIELDS.notif_assoc_stat, "boolean", "survives a restart (setparam is not resent)")
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"capability=notif\\ncfgversion=3\\n"}', st)
			assert_eq(st.notif_assoc_stat, false, "a capability list without it turns it off")
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"capability=notif,notif-assoc-stat-v2\\ncfgversion=4\\n"}', st)
			assert_eq(st.notif_assoc_stat, false, "matched as a whole list item, not a prefix")
		end
	},
	{
		-- The controller builds mgmt_cfg whole and always appends stun_url
		-- (com.ubnt.service.config mgmt builder, 10.6).
		name = "inform: mgmt_cfg stun_url is recorded, persisted, and cleared by its absence",
		fn = function()
			local st = sample_state()
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"cfgversion=2\\nstun_url=stun://192.0.2.4:3478/\\ninform_url=http://192.0.2.4:8080/inform\\n"}', st)
			assert_eq(st.stun_url, "stun://192.0.2.4:3478/", "recorded")
			assert_eq(state.FIELDS.stun_url, "string", "survives a restart (setparam is not resent)")
			inform.handle_response('{"_type":"noop","interval":10}', st)
			assert_eq(st.stun_url, "stun://192.0.2.4:3478/", "a noop leaves it")
			inform.handle_response('{"_type":"setparam","system_cfg":"netconf.1.ip=192.0.2.3\\n"}', st)
			assert_eq(st.stun_url, "stun://192.0.2.4:3478/", "a setparam without mgmt_cfg leaves it")
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"cfgversion=3\\nstun_url=\\n"}', st)
			assert_eq(st.stun_url, nil, "empty: no STUN")
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"cfgversion=4\\nstun_url=stun://192.0.2.4:3478/\\n"}', st)
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"cfgversion=5\\n"}', st)
			assert_eq(st.stun_url, nil, "a mgmt_cfg without it: no STUN")
		end
	},
	{
		name = "inform: the STUN client runs only while managed and a server is named",
		fn = function()
			local sent, opened, closed = {}, 0, 0
			local fake = {dns = {toip = function(h) return h end}}
			fake.udp = function()
				opened = opened + 1
				return {
					setsockname = function() return 1 end,
					settimeout = function() end,
					sendto = function(_, data, ip, port) sent[#sent + 1] = ip .. ":" .. port; return #data end,
					receive = function() return nil, "timeout" end,
					close = function() closed = closed + 1 end,
				}
			end
			local rs, rt, rf = inform._socket, inform._time, inform._inform_fails
			local now = 1000
			inform._socket = function() return fake end
			inform._time = function() return now end
			inform._stun_c, inform._inform_fails = nil, 0
			local ok, err = pcall(function()
				local st = sample_state({adopted = false, stun_url = "stun://192.0.2.4:3478/"})
				inform._stun_tick(st)
				assert_eq(opened, 0, "not adopted: no socket")
				st.adopted = true
				st.stun_url = nil
				inform._stun_tick(st)
				assert_eq(opened, 0, "no stun_url: no socket")
				st.stun_url = "stun://192.0.2.4:3478/"
				inform._stun_tick(st)
				assert_eq(opened, 1, "managed with a server: opened")
				assert_eq(sent[1], "192.0.2.4:3478", "and a Binding Request sent")
				now = now + 10
				inform._stun_tick(st)
				assert_eq(#sent, 1, "not again within 30 s")
				now = now + 20
				inform._stun_tick(st)
				assert_eq(#sent, 2, "again at 30 s")
				-- Selfrun: GUEST_SELFRUN_FAILS informs unanswered.
				inform._inform_fails = inform.GUEST_SELFRUN_FAILS
				inform._stun_tick(st)
				assert_eq(closed, 1, "selfrun: closed")
				inform._inform_fails = inform.GUEST_SELFRUN_FAILS - 1
				inform._stun_tick(st)
				assert_eq(opened, 2, "managed again: reopened")
			end)
			inform._socket, inform._time, inform._inform_fails = rs, rt, rf
			inform._stun_c = nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _idle ends early on a STUN connection request, not on other packets",
		fn = function()
			local t = 0
			local queue = {}
			-- receivefrom, and from the server's own address: stun.receive
			-- ignores what anyone else sends.
			local stun_sock = {receivefrom = function()
				local p = table.remove(queue, 1)
				if p then return p, "192.0.2.4", 3478 end
				return nil, "timeout"
			end}
			local selects = {}
			local sock = {
				gettime = function() return t end,
				select = function(r, _, timeout)
					selects[#selects + 1] = #(r or {}) .. "@" .. timeout
					-- A packet arrives 2 s in.
					if #queue > 0 then t = t + 2; return {stun_sock} end
					t = t + timeout
					return {}
				end,
			}
			local wake = string.char(0x88, 0x88) .. string.rep(string.char(0), 18)
			local junk = string.char(0x01, 0x11) .. string.rep(string.char(0), 18)
			inform._guest_server = nil
			inform._stun_c = {sock = stun_sock, ip = "192.0.2.4"}
			local ok, err = pcall(function()
				queue = {wake}
				inform._idle(sock, 10)
				assert_eq(t, 2, "woke at the request")
				assert_eq(table.concat(selects, ","), "1@10", "one wait on the STUN socket")
				t, selects, queue = 0, {}, {junk}
				inform._idle(sock, 10)
				assert_eq(t, 10, "an error response does not wake it")
				assert_eq(table.concat(selects, ","), "1@10,1@8", "it keeps waiting for the rest")
			end)
			inform._stun_c = nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _das_sync listens while a WLAN is behind the dispatcher, on its port",
		fn = function()
			local opened, closed = {}, 0
			local fake = {udp = function()
				local u = {}
				function u:setsockname(_, port) opened[#opened + 1] = port return 1 end
				function u:settimeout() end
				function u:close() closed = closed + 1 end
				return u
			end}
			local ru, rs, rmd5 = inform._ucihelper, inform._socket, inform._das._md5
			local port, entries = 3799, {{nas_id = "corp", port = 3801, secret = "h",
				from = {"192.0.2.11/32 c"}}}
			inform._ucihelper = {das_plan = function() return port, entries end}
			inform._socket = function() return fake end
			inform._das._md5 = function() return string.rep("x", 16) end
			inform._das_srv = nil
			local ok, err = pcall(function()
				local log = with_stderr(inform._das_sync)
				assert_eq(table.concat(opened, ","), "3799", "listening on the pushed port")
				assert_contains(log, "listening on UDP 3799 for 1 WLAN(s)", "said")
				assert_eq(inform._das_plan[1].from[1].secret, "c", "the plan compiled")
				with_stderr(inform._das_sync)
				assert_eq(#opened, 1, "a push that changes nothing keeps the socket")
				port = 1700
				with_stderr(inform._das_sync)
				assert_eq(table.concat(opened, ","), "3799,1700", "a new port, a new socket")
				assert_eq(closed, 1, "the old one closed")
				entries = {}
				log = with_stderr(inform._das_sync)
				assert_nil(inform._das_srv, "no WLAN behind it: not listening")
				assert_contains(log, "stopped listening on UDP 1700", "said")
				entries = {{port = 3801, secret = "h", from = {}}}
				inform._das._md5 = function() return nil end
				log = with_stderr(inform._das_sync)
				assert_nil(inform._das_srv, "no MD5: not listening")
				assert_contains(log, "no MD5", "and why")
			end)
			inform._ucihelper, inform._socket, inform._das._md5 = ru, rs, rmd5
			inform._das_srv, inform._das_plan = nil, {}
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _idle serves the dispatcher and wakes for its deadline",
		fn = function()
			local t = 0
			local listen, fwd = {}, {}
			local selects, steps = {}, {}
			local sock = {
				gettime = function() return t end,
				select = function(r, _, timeout)
					selects[#selects + 1] = #r .. "@" .. timeout
					if #selects == 1 then t = t + 1 return {listen} end
					t = t + timeout
					return {}
				end,
			}
			local rd = inform._das
			inform._das = {
				sockets = function(_, list)
					list[#list + 1] = listen
					list[#list + 1] = fwd
					-- The forward is due at 4 s and gone once stepped past it.
					return list, t < 4 and 4 or nil
				end,
				step = function(_, readable, plan, nas_of, now)
					steps[#steps + 1] = (readable[listen] and "L" or "-") .. now
					assert_eq(nas_of, inform._das_nas, "BSSIDs looked up by inform")
				end,
			}
			inform._guest_server, inform._stun_c, inform._das_srv = nil, nil, {}
			local ok, err = pcall(inform._idle, sock, 10)
			inform._das, inform._das_srv = rd, nil
			if not ok then error(err, 0) end
			assert_eq(table.concat(selects, ","), "2@4,2@3,2@6", "woken by the 4 s deadline, not 10")
			assert_eq(table.concat(steps, ","), "L1,-4,-10", "every wake steps the dispatcher")
		end
	},
	{
		name = "inform: _das_nas is the pushed NAS-Identifier, else the VAP's BSSID",
		fn = function()
			local ru, rr = inform._ucihelper, inform._read_file
			inform._ucihelper = {get_ifname_for_vap = function(dev, ssid)
				return dev == "radio0" and ssid == "corp" and "phy0-ap1" or nil
			end}
			inform._read_file = function(path)
				return path == "/sys/class/net/phy0-ap1/address" and "00:00:5E:00:53:01\n" or nil
			end
			local ok, err = pcall(function()
				assert_eq(inform._das_nas({nas_id = "x"}), "x", "pushed")
				assert_eq(inform._das_nas({device = "radio0", ssid = "corp"}), "00005e005301", "BSSID")
				assert_nil(inform._das_nas({device = "radio1", ssid = "corp"}), "no netdev, no name")
			end)
			inform._ucihelper, inform._read_file = ru, rr
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: connection tracking needs the controller's ask and no conf.lua veto",
		fn = function()
			assert_false(inform._assoc_enabled({}, {config = {}}), "not asked")
			assert_true(inform._assoc_enabled({notif_assoc_stat = true}, {config = {}}), "asked, conf silent")
			assert_true(inform._assoc_enabled({notif_assoc_stat = true}, nil), "no cfg at all")
			assert_false(inform._assoc_enabled({notif_assoc_stat = true}, {config = {assoc_tracker = false}}),
				"conf.lua assoc_tracker = false wins")
		end
	},
	{
		-- The envelope proven in the lab against 10.4.57: inform_as_notif,
		-- notif_reason "event", notif_payload, beside the device identity.
		-- The controller's noop reply carries no interval and must not reach
		-- handle_response.
		name = "inform: queued notifs go out one POST each in the notif envelope",
		fn = function()
			local at = inform._assoctrack
			local o_post, o_build, o_hr = inform.http_post, inform.build_packet, inform.handle_response
			local o_queue, o_ident = at._queue, inform._notif_identity
			local bodies, hr_calls = {}, 0
			inform.build_packet = function(json) return json end
			inform.http_post = function(url, pkt) bodies[#bodies + 1] = cjson.decode(pkt); return "noop" end
			inform.handle_response = function() hr_calls = hr_calls + 1 end
			inform._notif_identity = {mac = "00:00:5e:00:53:20", model = "U6IW", version = "6.8.2.15592"}
			at._queue = {{message_type = "STA_ASSOC_TRACKER", n = 1}, {message_type = "STA_ASSOC_TRACKER", n = 2}}
			local sent = inform._send_notifs({adopted = true, inform_url = "http://x/inform"})
			local q_after = #at._queue
			inform.http_post, inform.build_packet, inform.handle_response = o_post, o_build, o_hr
			at._queue, inform._notif_identity = o_queue, o_ident
			assert_eq(sent, 2, "both sent")
			assert_eq(q_after, 0, "queue drained")
			assert_eq(#bodies, 2, "one POST per notif")
			local b = bodies[1]
			assert_eq(b.inform_as_notif, true, "inform_as_notif")
			assert_eq(b.notif_reason, "event", "notif_reason")
			assert_eq(b.notif_payload.message_type, "STA_ASSOC_TRACKER", "payload")
			assert_eq(b.notif_payload.n, 1, "in queue order")
			assert_eq(b.mac, "00:00:5e:00:53:20", "device identity")
			assert_eq(b.version, "6.8.2.15592", "firmware version")
			assert_eq(type(b.time), "number", "time")
			assert_eq(hr_calls, 0, "the noop reply never reaches handle_response")
		end
	},
	{
		name = "inform: a failed notif POST puts it and the rest back in order",
		fn = function()
			local at = inform._assoctrack
			local o_post, o_build = inform.http_post, inform.build_packet
			local o_queue, o_ident = at._queue, inform._notif_identity
			local posts = 0
			inform.build_packet = function(json) return json end
			inform.http_post = function() posts = posts + 1; if posts == 2 then return nil, "timeout" end return "noop" end
			inform._notif_identity = {mac = "00:00:5e:00:53:20"}
			at._queue = {{n = 1}, {n = 2}, {n = 3}}
			local sent = inform._send_notifs({adopted = true, inform_url = "http://x/inform"})
			local q = at._queue
			inform.http_post, inform.build_packet = o_post, o_build
			at._queue, inform._notif_identity = o_queue, o_ident
			assert_eq(sent, 1, "one got through")
			assert_eq(#q, 2, "two kept")
			assert_eq(q[1].n, 2, "the failed one first")
			assert_eq(q[2].n, 3, "then the one never tried")
		end
	},
	{
		-- The monitors are what produce the radar event, so a DFS radio has to
		-- keep them running on a site with neither 802.11k enrichment nor
		-- connection tracking -- where _rrm_tick used to return early, stop
		-- the collector and delete the event file.
		name = "inform: a DFS radio keeps the control-socket monitors alive on its own",
		fn = function()
			local o_rrm, o_at, o_dfs = inform._rrmscan, inform._assoctrack, inform._dfs_radio
			local o_next, o_time = inform._rrm_collector_next, inform._time
			local calls
			local stub = {
				drain = function() return "" end,
				collector_running = function() return false end,
				collector_stop = function() calls[#calls + 1] = "collector_stop" end,
				collector_ensure = function() calls[#calls + 1] = "collector_ensure" end,
				monitors_ensure = function() calls[#calls + 1] = "monitors_ensure" end,
				monitors_stop = function() calls[#calls + 1] = "monitors_stop" end,
				parse_dfs = function() return {} end,
			}
			inform._rrmscan = stub
			inform._assoctrack = nil	-- so _assoc_enabled is false
			-- Restored through a pcall: this test replaces _assoctrack and the
			-- collector clock, and a bare assert would leave both broken for
			-- every test after it.
			local function run(dfs, rrm_on)
				calls = {}
				inform._dfs_radio = dfs
				inform._rrm_collector_next = 0
				inform._time = function() return 1 end
				-- An explicit false: in this tree an ABSENT rrm_enrichment key
				-- means the documented default, ON (the AP2 lesson), where
				-- upstream reads absence as off.
				inform._rrm_tick({config = {rrm_enrichment = rrm_on}}, {})
				return table.concat(calls, ",")
			end
			local ok, err = pcall(function()
				assert_eq(run(true, false), "monitors_ensure",
					"DFS only: the monitors run, the subscriber does not")
				assert_eq(run(false, false), "",
					"nothing wanted: the early branch, as before")
				assert_eq(run(true, true), "collector_ensure,monitors_ensure",
					"enrichment on: both")
				assert_eq(run(false, true), "collector_ensure,monitors_ensure",
					"enrichment alone still starts both")
				-- A subscriber left over from a run with enrichment on is stopped.
				stub.collector_running = function() return true end
				assert_eq(run(true, false), "collector_stop,monitors_ensure",
					"the stale subscriber goes before the monitors are restarted")
			end)
			inform._rrmscan, inform._assoctrack = o_rrm, o_at
			inform._dfs_radio, inform._time = o_dfs, o_time
			inform._rrm_collector_next = o_next
			if not ok then error(err, 0) end
		end
	},
	{
		-- A DFS-only site has no subscriber, so nothing ever writes the event
		-- file: draining it every heartbeat was a read of the whole file plus
		-- the truncating rewrite that follows, for nothing.
		name = "inform: a quiet collector file is not drained",
		fn = function()
			local o_rrm, o_at, o_dfs = inform._rrmscan, inform._assoctrack, inform._dfs_radio
			local o_next, o_time = inform._rrm_collector_next, inform._time
			local file = os.tmpname()
			os.remove(file)	-- the DFS-only case: no collector, no file at all
			local drains = 0
			inform._rrmscan = {
				EVENT_FILE = file,
				drain = function()
					drains = drains + 1
					local h = io.open(file, "r")
					local b = h and h:read("*a") or ""
					if h then h:close() end
					local w = io.open(file, "w"); if w then w:close() end
					return b
				end,
				collector_running = function() return false end,
				collector_stop = function() end,
				monitors_ensure = function() end,
				parse_dfs = function(blob)
					return blob:find("RADAR", 1, true)
						and {{channel = 100, freq = 5500, ifname = "phy1-ap0"}} or {}
				end,
			}
			inform._assoctrack = nil
			inform._dfs_radio, inform._time = true, function() return 1 end
			inform._event_queue, inform._event_seen = {}, {}
			local o_stderr = io.stderr
			io.stderr = {write = function() end}
			local cfg = {config = {rrm_enrichment = false}}
			local ok, err = pcall(function()
				inform._rrm_collector_next = 0
				inform._rrm_tick(cfg, {})
				assert_eq(drains, 0, "no file: nothing to drain")
				local h = io.open(file, "w"); h:close()
				inform._rrm_tick(cfg, {})
				assert_eq(drains, 0, "an empty file costs an open and a seek, not a drain")
				h = io.open(file, "w")
				h:write("1299.01 phy1-ap0 DFS-RADAR-DETECTED freq=5500\n")
				h:close()
				inform._rrm_tick(cfg, {})
				assert_eq(drains, 1, "lines in it: drained")
				assert_eq(#inform._event_queue, 1, "and the radar event is queued")
				inform._rrm_tick(cfg, {})
				assert_eq(drains, 1, "the drain emptied it, so the next heartbeat is free again")
			end)
			io.stderr = o_stderr
			os.remove(file)
			inform._rrmscan, inform._assoctrack = o_rrm, o_at
			inform._dfs_radio, inform._time = o_dfs, o_time
			inform._rrm_collector_next = o_next
			inform._event_queue, inform._event_seen = {}, {}
			if not ok then error(err, 0) end
		end
	},
	{
		-- `elseif rrm.collector_running then` tested a FUNCTION value, so the
		-- branch was always taken and the pgrep inside it ran every 60 s for
		-- the lifetime of the daemon -- on every DFS-only site, to be told the
		-- same thing every time.
		name = "inform: the collector check stops once it reports there is none",
		fn = function()
			local o_rrm, o_at, o_dfs = inform._rrmscan, inform._assoctrack, inform._dfs_radio
			local o_next, o_time, o_reaped =
				inform._rrm_collector_next, inform._time, inform._collector_reaped
			local checks, stops, alive = 0, 0, true
			inform._rrmscan = {
				drain = function() return "" end,
				collector_running = function() checks = checks + 1; return alive end,
				collector_stop = function() stops = stops + 1 end,
				collector_ensure = function() end,
				harvest = function() return {}, {} end,
				hostapd_objects = function() return {} end,
				monitors_ensure = function() end,
				parse_dfs = function() return {} end,
			}
			inform._assoctrack = nil
			inform._dfs_radio = true
			local clock = 1000
			inform._time = function() return clock end
			local function minute()
				clock = clock + inform.RRM_COLLECTOR_CHECK_INTERVAL
				inform._rrm_tick({config = {rrm_enrichment = false}}, {})
			end
			local ok, err = pcall(function()
				inform._rrm_collector_next, inform._collector_reaped = 0, false
				minute()
				assert_eq(checks, 1, "the leftover subscriber is looked for")
				assert_eq(stops, 1, "and killed")
				-- A kill whose success is never read back: while it still
				-- reports alive the question is asked again.
				minute()
				assert_eq(checks, 2, "a survivor is chased")
				assert_eq(stops, 2, "and killed again")
				alive = false
				minute()
				assert_eq(checks, 3, "one more check reports it gone")
				assert_eq(stops, 2, "nothing left to kill")
				minute(); minute(); minute()
				assert_eq(checks, 3, "and that is the last pgrep this state costs")
				-- Enrichment back on starts a collector, so the answer can
				-- change again: the latch is cleared.
				inform._rrm_collector_next = 0
				inform._rrm_tick({config = {rrm_enrichment = true}}, {})
				assert_eq(checks, 3, "nothing is pgrepped while one is wanted")
				alive = true
				minute()
				assert_eq(checks, 4, "once it is unwanted again it is looked for afresh")
			end)
			inform._rrmscan, inform._assoctrack = o_rrm, o_at
			inform._dfs_radio, inform._time = o_dfs, o_time
			inform._rrm_collector_next, inform._collector_reaped = o_next, o_reaped
			if not ok then error(err, 0) end
		end
	},
	{
		-- parse_dfs walked the whole blob a second time, right after
		-- assoctrack.parse_events had walked it for the funnel -- the
		-- one-pass rule the rest of the tick follows.
		name = "inform: one walk of the collector blob finds the funnel's events and the radar",
		fn = function()
			local at = inform._assoctrack
			local STA = "00:00:5e:00:53:01"
			local blob = table.concat({
				'100.10 { "assoc": {"address":"' .. STA .. '","ifname":"phy1-ap0","signal":-61} }',
				'100.20 { "probe": {"address":"00:00:5e:00:53:09"} }',
				'100.30 phy1-ap0 DFS-RADAR-DETECTED freq=5500 ht_enabled=0 cf1=5530',
				'100.40 phy1-ap0 BEACON-RESP-RX 00:00:5e:00:53:01 1 0 0011',
			}, "\n") .. "\n"
			local evs = at.parse_events(blob)
			local kinds = {}
			for _, e in ipairs(evs) do kinds[e.ev] = (kinds[e.ev] or 0) + 1 end
			assert_eq(kinds.assoc, 1, "the association is still parsed")
			assert_eq(kinds.radar, 1, "and the radar line comes out of the same walk")
			assert_eq(kinds.probe, nil, "probes are still ignored")
			local radar
			for _, e in ipairs(evs) do if e.ev == "radar" then radar = e end end
			assert_eq(radar.ifname, "phy1-ap0", "the BSS hostapd reported it on")
			assert_eq(radar.freq, 5500, "the frequency the radar was seen on")
			assert_eq(radar.t, 100.30, "stamped with the collector's uptime")

			-- Handed those records, _dfs_poll does not walk the blob again.
			local o_rrm, o_time = inform._rrmscan, inform._time
			local walks = 0
			inform._rrmscan = setmetatable({
				parse_dfs = function(b) walks = walks + 1; return o_rrm.parse_dfs(b) end,
			}, {__index = o_rrm})
			inform._time = function() return 7000 end
			inform._event_queue, inform._event_seen = {}, {}
			local o_stderr = io.stderr
			io.stderr = {write = function() end}
			local ok, err = pcall(function()
				assert_eq(inform._dfs_poll(blob, evs), 1, "the detection is still reported")
				assert_eq(walks, 0, "off the walk parse_events already did")
				assert_eq(inform._event_queue[1].channel, "100",
					"and radar_of resolved the channel the same way")
				-- No event list (DFS only, nothing else reading the file):
				-- parse_dfs does the walk itself, as before.
				inform._event_queue, inform._event_seen = {}, {}
				assert_eq(inform._dfs_poll(blob), 1, "the standalone path still works")
				assert_eq(walks, 1, "by walking the blob")
			end)
			io.stderr = o_stderr
			inform._rrmscan, inform._time = o_rrm, o_time
			inform._event_queue, inform._event_seen = {}, {}
			at._stas, at._queue, at._here, at._roamed, at._roam_queue = {}, {}, {}, {}, {}
			if not ok then error(err, 0) end
		end
	},
	{
		-- The contract is 10.6.106's own handler (com.ubnt.service.devmgr.e.c):
		-- it needs BOTH "channel" and "freq" in the notif_payload and drops
		-- the event with "Event without handler" if either is missing, reads
		-- channel as a STRING and freq as an int, and then logs
		-- "{ap} detected radar on channel {radar_channel} ({freq} MHz)".
		-- 6.8.2's ubntbox sends the same three fields plus "vap".
		name = "inform: a DFS radar detection goes out as EVT_AP_RadarDetected",
		fn = function()
			local o_post, o_build, o_ident = inform.http_post, inform.build_packet,
				inform._notif_identity
			local bodies = {}
			inform.build_packet = function(json) return json end
			inform.http_post = function(_, pkt) bodies[#bodies + 1] = cjson.decode(pkt); return "noop" end
			inform._notif_identity = {mac = "00:00:5e:00:53:20", model = "U6IW"}
			inform._event_queue, inform._event_seen = {}, {}
			local queued = inform._dfs_poll(
				"1299.01 phy1-ap0 DFS-RADAR-DETECTED freq=5500 ht_enabled=0 "
				.. "chan_offset=0 chan_width=1 cf1=5530 cf2=0\n")
			local sent = inform._send_events({adopted = true, inform_url = "http://x/inform"})
			local q_after = #inform._event_queue
			inform.http_post, inform.build_packet = o_post, o_build
			inform._notif_identity = o_ident
			inform._event_queue, inform._event_seen = {}, {}
			assert_eq(queued, 1, "one detection queued")
			assert_eq(sent, 1, "and sent")
			assert_eq(q_after, 0, "queue drained")
			local b = bodies[1]
			assert_eq(b.inform_as_notif, true, "the notif envelope, as for a station notif")
			assert_eq(b.notif_reason, "event", "notif_reason")
			assert_eq(b.mac, "00:00:5e:00:53:20", "device identity")
			local p = b.notif_payload
			assert_eq(p.event_string, "EVT_AP_RadarDetected", "the event the controller dispatches on")
			assert_eq(p.channel, "100", "channel as a string, which is how the handler reads it")
			assert_eq(p.freq, 5500, "freq as a number")
			assert_eq(p.vap, "phy1-ap0", "the BSS, as 6.8.2 sends it")
			assert_eq(p.dedup_key, nil, "the dedup key is ours and never goes on the wire")
		end
	},
	{
		name = "inform: one radar hit on two BSSes is one event, and the queue is capped",
		fn = function()
			local o_time = inform._time
			local now = 5000
			inform._time = function() return now end
			inform._event_queue, inform._event_seen = {}, {}
			-- hostapd prints the detection on each BSS of the radio: same
			-- channel, same second, two lines.
			local two = "1299.01 phy1-ap0 DFS-RADAR-DETECTED freq=5500\n"
				.. "1299.01 phy1-ap1 DFS-RADAR-DETECTED freq=5500\n"
			assert_eq(inform._dfs_poll(two), 1, "collapsed to one")
			-- A different channel in the same second is a different radar.
			assert_eq(inform._dfs_poll("1299.02 phy1-ap0 DFS-RADAR-DETECTED freq=5260\n"),
				1, "another channel still reported")
			-- Past the window the same channel is a new detection.
			now = now + inform.EVENT_DEDUP_S + 1
			assert_eq(inform._dfs_poll(two), 1, "a later hit on the same channel is new")
			-- The cap is a queue cap, not a drop-everything: an unreachable
			-- controller must not let /tmp grow an unbounded backlog.
			inform._event_queue, inform._event_seen = {}, {}
			for i = 1, inform.MAX_EVENTS + 4 do
				inform.queue_event{event_string = "EVT_AP_RadarDetected", n = i}
			end
			assert_eq(#inform._event_queue, inform.MAX_EVENTS, "capped")
			assert_eq(inform._event_queue[1].n, 1, "the oldest is kept")
			-- An event with no event_string is not an event.
			assert_eq(inform.queue_event{channel = "100"}, false, "no event_string")
			assert_eq(inform.queue_event("EVT_AP_RadarDetected"), false, "not a table")
			inform._time = o_time
			inform._event_queue, inform._event_seen = {}, {}
		end
	},
	{
		-- Unlike the station notifs, a device event rides no capability: the
		-- controller asked for nothing, and the AP is telling it something it
		-- has no other way to learn. It does still need an adopted device
		-- with an identity to file the event under.
		name = "inform: device events need no notif-assoc-stat, but do need an adopted device",
		fn = function()
			local o_post, o_build, o_ident = inform.http_post, inform.build_packet,
				inform._notif_identity
			local posts = 0
			inform.build_packet = function(json) return json end
			inform.http_post = function() posts = posts + 1; return "noop" end
			local ev = {event_string = "EVT_AP_RadarDetected", channel = "100", freq = 5500}
			inform._notif_identity = nil
			inform._event_queue = {ev}
			assert_eq(inform._send_events({adopted = true, inform_url = "http://x/inform"}), 0,
				"no identity yet: nothing sent")
			inform._notif_identity = {mac = "00:00:5e:00:53:20"}
			assert_eq(inform._send_events({adopted = false, inform_url = "http://x/inform"}), 0,
				"not adopted: nothing sent")
			assert_eq(#inform._event_queue, 1, "and the event is still queued")
			assert_eq(inform._send_events({adopted = true, inform_url = "http://x/inform"}), 1,
				"adopted, with an identity: sent, with no capability asked for")
			-- A failed POST keeps it for the next heartbeat.
			inform.http_post = function() return nil, "timeout" end
			inform._event_queue = {ev}
			assert_eq(inform._send_events({adopted = true, inform_url = "http://x/inform"}), 0,
				"POST failed")
			assert_eq(#inform._event_queue, 1, "kept")
			inform.http_post, inform.build_packet = o_post, o_build
			inform._notif_identity = o_ident
			inform._event_queue, inform._event_seen = {}, {}
			assert_eq(posts, 1, "exactly one POST reached the controller")
		end
	},
	{
		name = "inform: http_post stops reading a response past HTTP_MAX_RESPONSE",
		fn = function()
			local o_sock, o_max, o_hp = package.loaded.socket, inform.HTTP_MAX_RESPONSE, inform._http_post
			local reads, closed = 0, false
			local tcp = {
				settimeout = function() end, connect = function() return 1 end,
				send = function() return 1 end, close = function() closed = true end,
				receive = function(_, n)
					reads = reads + 1
					if reads > 1000 then return nil, "closed", "" end  -- safety stop for the old code
					return ("x"):rep(n)
				end,
			}
			package.loaded.socket = {tcp = function() return tcp end}
			inform.HTTP_MAX_RESPONSE, inform._http_post = 16384, nil
			local ok, resp, err = pcall(inform.http_post, "http://192.0.2.10:8080/inform", "body")
			package.loaded.socket, inform.HTTP_MAX_RESPONSE, inform._http_post = o_sock, o_max, o_hp
			assert_true(ok, tostring(resp))
			assert_nil(resp, "no body for an oversized response")
			assert_contains(tostring(err), "over 16384 bytes", "said why")
			assert_true(reads <= 5, "stopped reading once over the cap")
			assert_true(closed, "and closed the socket")
		end
	},
	{
		-- A roam report spoils with delay; a funnel event does not. Roams go
		-- first, and a failed roam POST stops the funnel too (the controller
		-- is not answering).
		name = "inform: roam reports are sent before funnel notifs",
		fn = function()
			local at = inform._assoctrack
			local o_post, o_build = inform.http_post, inform.build_packet
			local o_queue, o_roams, o_ident = at._queue, at._roam_queue, inform._notif_identity
			local sent, fail_on = {}, nil
			inform.build_packet = function(json) return json end
			inform.http_post = function(_, pkt)
				local p = cjson.decode(pkt).notif_payload
				if p.n == fail_on then return nil, "timeout" end
				sent[#sent + 1] = p.n
				return "noop"
			end
			inform._notif_identity = {mac = "00:00:5e:00:53:20"}
			local ok, err = pcall(function()
				at._queue = {{n = "f1"}}
				at._roam_queue = {{n = "r1"}, {n = "r2"}}
				assert_eq(inform._send_notifs({adopted = true, inform_url = "u"}), 3, "all three")
				assert_eq(table.concat(sent, ","), "r1,r2,f1", "roams first")
				sent, fail_on = {}, "r2"
				at._queue = {{n = "f1"}}
				at._roam_queue = {{n = "r1"}, {n = "r2"}}
				assert_eq(inform._send_notifs({adopted = true, inform_url = "u"}), 1, "stopped at the failure")
				assert_eq(#at._roam_queue, 1, "the failed roam kept")
				assert_eq(at._roam_queue[1].n, "r2", "the failed roam kept")
				assert_eq(#at._queue, 1, "the funnel event not tried")
			end)
			inform.http_post, inform.build_packet = o_post, o_build
			at._queue, at._roam_queue, inform._notif_identity = o_queue, o_roams, o_ident
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _idle looks at the collector every ROAM_POLL_S while roam reports are on",
		fn = function()
			local t = 0
			local selects = {}
			local sock = {
				gettime = function() return t end,
				select = function(r, _, timeout)
					selects[#selects + 1] = timeout
					t = t + timeout
					return {}
				end,
			}
			local o_poll, polls = inform._roam_poll, 0
			inform._roam_poll = function() polls = polls + 1 end
			inform._guest_server, inform._stun_c = nil, nil
			inform._roam_fast = true
			local ok, err = pcall(inform._idle, sock, 1)
			inform._roam_fast = false
			inform._roam_poll = o_poll
			if not ok then error(err, 0) end
			assert_eq(#selects, 4, "1 s in 0.25 s steps")
			assert_eq(selects[1], inform.ROAM_POLL_S, "step")
			assert_eq(polls, 4, "a look after each")
			assert_eq(t, 1, "and still returns at the deadline")
		end
	},
	{
		-- Between heartbeats _idle drains the collector's file itself: the
		-- roam report goes out at once, the funnel's notif waits for the
		-- heartbeat, and the drained lines are kept for the beacon-report
		-- harvest the heartbeat still runs.
		name = "inform: _roam_poll sends roam reports at once and keeps the lines for the harvest",
		fn = function()
			local at = inform._assoctrack
			local STA = "00:00:5e:00:53:01"
			local file = os.tmpname()
			local lines = table.concat({
				'100.10 { "assoc": {"address":"' .. STA .. '","ifname":"phy1-ap0","signal":-61} }',
				'100.22 { "sta-authorized": {"address":"' .. STA .. '","ifname":"phy1-ap0","auth-alg":"ft"} }',
				'100.30 { "beacon-report": {"address":"' .. STA .. '"} }',
			}, "\n") .. "\n"
			local f = io.open(file, "w"); f:write(lines); f:close()
			local o = {rrm = inform._rrmscan, post = inform.http_post, build = inform.build_packet,
				ident = inform._notif_identity, map = inform._vap_by_ifname}
			local posts = {}
			inform._rrmscan = {EVENT_FILE = file, drain = function()
				local h = io.open(file, "r"); local b = h:read("*a"); h:close()
				h = io.open(file, "w"); h:close()
				return b
			end}
			inform.build_packet = function(json) return json end
			inform.http_post = function(_, pkt) posts[#posts + 1] = cjson.decode(pkt).notif_payload; return "noop" end
			inform._notif_identity = {mac = "00:00:5e:00:53:20"}
			inform._vap_by_ifname = {["phy1-ap0"] = "openuf_radio1_home"}
			inform._roam_st = {adopted = true, inform_url = "u"}
			at._stas, at._queue, at._here, at._roamed, at._roam_queue = {}, {}, {}, {}, {}
			inform._pre_blob, inform._roam_keep = nil, true
			local ok, err = pcall(function()
				inform._roam_poll()
				assert_eq(#posts, 1, "one POST")
				assert_eq(posts[1].event_type, "association", "the roam report")
				assert_eq(posts[1].auth_algo, "ft", "auth_algo")
				assert_true(at._stas[STA] ~= nil, "the funnel's attempt is open, for the heartbeat")
				assert_eq(table.concat(inform._pre_blob), lines, "lines kept for the harvest")
				inform._roam_poll()
				assert_eq(#posts, 1, "an empty file costs nothing more")
				-- A second drain is appended as its own chunk, not recopied.
				local h = io.open(file, "w"); h:write("101.00 tail0\n"); h:close()
				inform._roam_poll()
				assert_eq(#inform._pre_blob, 2, "one chunk per drain")
			end)
			-- The heartbeat folds those lines into what harvest sees.
			local harvested
			inform._rrmscan = {drain = function() return "200.0 tail\n" end,
				harvest = function(b) harvested = b; return {}, {} end,
				collector_ensure = function() end}
			local o_time = inform._time
			inform._time = function() return 1 end
			inform._rrm_collector_next = 10
			local ok2, err2 = pcall(inform._rrm_tick, {config = {rrm_enrichment = true}}, {notif_assoc_stat = true})
			inform._time = o_time
			inform._rrm_collector_next = 0
			os.remove(file)
			inform._rrmscan, inform.http_post, inform.build_packet = o.rrm, o.post, o.build
			inform._notif_identity, inform._vap_by_ifname = o.ident, o.map
			inform._roam_st, inform._roam_fast, inform._pre_blob, inform._roam_keep = nil, false, nil, false
			at._stas, at._queue, at._here, at._roamed, at._roam_queue = {}, {}, {}, {}, {}
			if not ok then error(err, 0) end
			if not ok2 then error(err2, 0) end
			assert_eq(harvested, lines .. "101.00 tail0\n200.0 tail\n", "pre-drained lines first, then the heartbeat's own")
		end
	},
	{
		-- With enrichment off nothing harvests beacon reports, so _idle's
		-- drains are ingested for the roam reports and then let go.
		name = "inform: _roam_poll keeps nothing for a harvest that will not run",
		fn = function()
			local at = inform._assoctrack
			local file = os.tmpname()
			local f = io.open(file, "w")
			f:write('100.10 { "disassoc": {"address":"00:00:5e:00:53:01","ifname":"phy1-ap0"} }\n')
			f:close()
			local o_rrm = inform._rrmscan
			inform._rrmscan = {EVENT_FILE = file, drain = function()
				local h = io.open(file, "r"); local b = h:read("*a"); h:close()
				h = io.open(file, "w"); h:close()
				return b
			end, collector_ensure = function() end}
			at._stas, at._queue, at._here, at._roamed, at._roam_queue = {}, {}, {}, {}, {}
			local o_time = inform._time
			inform._time = function() return 1 end
			inform._rrm_collector_next = 10
			local ok, err = pcall(function()
				inform._pre_blob = {"stale"}
				inform._rrm_tick({config = {rrm_enrichment = false}}, {notif_assoc_stat = true})
				assert_true(inform._roam_fast, "connection tracking still polls")
				assert_eq(inform._pre_blob, nil, "a kept chunk list is dropped once enrichment is off")
				f = io.open(file, "w"); f:write("101.00 x\n"); f:close()
				inform._roam_poll()
				assert_eq(inform._pre_blob, nil, "and nothing new is kept")
			end)
			inform._time = o_time
			inform._rrm_collector_next = 0
			os.remove(file)
			inform._rrmscan = o_rrm
			inform._roam_st, inform._roam_fast, inform._pre_blob, inform._roam_keep = nil, false, nil, false
			at._stas, at._queue, at._here, at._roamed, at._roam_queue = {}, {}, {}, {}, {}
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: nothing is sent before adoption",
		fn = function()
			local at = inform._assoctrack
			local o_post, o_queue, o_ident = inform.http_post, at._queue, inform._notif_identity
			local posts = 0
			inform.http_post = function() posts = posts + 1; return "noop" end
			inform._notif_identity = {mac = "00:00:5e:00:53:20"}
			at._queue = {{n = 1}}
			inform._send_notifs({adopted = false, inform_url = "http://x/inform"})
			local left = #at._queue
			inform.http_post, at._queue, inform._notif_identity = o_post, o_queue, o_ident
			assert_eq(posts, 0, "no POST")
			assert_eq(left, 1, "kept for later")
		end
	},
	{
		-- With rrm_enrichment off, the collector used to be stopped. It is
		-- now also connection tracking's source, so it must keep running --
		-- with the table installed BEFORE the collector whose auth hook
		-- writes into it -- while beacon-report harvesting stays off.
		name = "inform: connection tracking keeps the collector alive with rrm_enrichment off",
		fn = function()
			local o_rrm, o_at, o_time = inform._rrmscan, inform._assoctrack, inform._time
			local calls, ensure_opts = {}, nil
			local at = setmetatable({
				ensure_table = function() calls[#calls + 1] = "table"; return true end,
				teardown = function() calls[#calls + 1] = "teardown" end,
			}, {__index = o_at})
			inform._assoctrack = at
			inform._rrmscan = {
				collector_running = function() return true end,
				collector_stop    = function() calls[#calls + 1] = "stop" end,
				collector_ensure  = function(opts) calls[#calls + 1] = "collector"; ensure_opts = opts end,
				drain             = function() return "" end,
				harvest           = function() calls[#calls + 1] = "harvest"; return {}, {} end,
			}
			inform._time = function() return 5000 end
			inform._rrm_collector_next = 0
			inform._assoc_installed = false
			local st = {notif_assoc_stat = true}
			inform._rrm_tick({config = {rrm_enrichment = false}}, st)
			local seq = table.concat(calls, ",")

			-- Then the controller stops asking: table and hook go away.
			calls = {}
			inform._rrm_collector_next = 0
			inform._rrm_tick({config = {rrm_enrichment = false}}, {})
			local seq2 = table.concat(calls, ",")

			inform._rrmscan, inform._assoctrack, inform._time = o_rrm, o_at, o_time
			inform._rrm_collector_next = 0
			inform._assoc_installed = false
			assert_eq(seq, "table,collector", "table first, then the collector; no stop, no harvest")
			assert_true(ensure_opts and type(ensure_opts.on_auth) == "string"
				and ensure_opts.on_auth:find("destroy element", 1, true) ~= nil,
				"the collector carries the auth hook")
			assert_eq(seq2, "stop,teardown", "neither consumer wants it: collector stopped, table removed")
		end
	},
	{
		-- Notifs ride on the heartbeat: after a state inform succeeded, and
		-- only when the controller asked for them.
		name = "inform: a heartbeat sends queued notifs after the state inform, when asked",
		fn = function()
			local orig = {
				build_json = inform.build_json, build_packet = inform.build_packet,
				http_post = inform.http_post, parse_packet = inform.parse_packet,
				handle_response = inform.handle_response, send = inform._send_notifs,
				reload = inform._reload_if_changed, rrm = inform._rrm_tick,
			}
			local order = {}
			inform._reload_if_changed = function(_, _, last) return last end
			inform._rrm_tick = function() return false end
			inform.build_json = function() return "{}" end
			inform.build_packet = function() return "pkt" end
			inform.http_post = function() order[#order + 1] = "state"; return "body" end
			inform.parse_packet = function() return '{"_type":"noop"}' end
			inform.handle_response = function() return false end
			inform._send_notifs = function() order[#order + 1] = "notifs"; return 0 end

			local ctx = {interval = 10, backoff = 10}
			inform._tick({inform_url = "u", notif_assoc_stat = true}, {config = {}}, nil, ctx)
			local asked = table.concat(order, ",")
			order = {}
			inform._tick({inform_url = "u"}, {config = {}}, nil, ctx)
			local not_asked = table.concat(order, ",")

			inform.build_json, inform.build_packet, inform.http_post,
				inform.parse_packet, inform.handle_response, inform._send_notifs,
				inform._reload_if_changed, inform._rrm_tick =
				orig.build_json, orig.build_packet, orig.http_post, orig.parse_packet,
				orig.handle_response, orig.send, orig.reload, orig.rrm
			assert_eq(asked, "state,notifs", "state inform first, then the notifs")
			assert_eq(not_asked, "state", "nothing when the controller did not ask")
		end
	},
	{
		name = "inform: each cycle collects the heartbeat's garbage before it waits",
		fn = function()
			local orig = {tick = inform._tick, idle = inform._idle, gc = inform._collectgarbage}
			local seq = {}
			local wait = 10
			inform._tick = function() seq[#seq + 1] = "tick"; return wait end
			inform._collectgarbage = function(opt) seq[#seq + 1] = "gc " .. tostring(opt) end
			inform._idle = function(_, w) seq[#seq + 1] = "idle " .. w end
			inform._cycle({}, nil, nil, {}, {})
			wait = 0
			inform._cycle({}, nil, nil, {}, {})
			inform._tick, inform._idle, inform._collectgarbage = orig.tick, orig.idle, orig.gc
			assert_eq(table.concat(seq, ", "),
				"tick, gc collect, idle 10, tick, gc collect",
				"a full collection after every tick, before the wait; none when there is no wait")
			assert_true(inform._collectgarbage == collectgarbage, "the real collector by default")
		end
	},
	{
		name = "inform packet: a WiFi Blackout Schedule is parsed, stored on the wifi-iface and removed when off",
		fn = function()
			-- The lab push (10.4.57, fw_caps 0x1110, 2026-10-10): blackout 22:00
			-- for 540 min Mon-Fri, 13:00 for 60 and 15:30 for 30 on Saturday.
			-- Clearing schedule_with_duration left schedule_enabled=disabled
			-- and no schedule_* key.
			local ucihelper, db = new_apply_env()
			local base = "aaa.1.ssid=net\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "wireless.1.ssid=net\nwireless.1.parent=radio0\n"
			local on_blob = base .. "wireless.1.schedule_enabled=enabled\n"
				.. "wireless.1.schedule_sun.0=0000-2359\n"
				.. "wireless.1.schedule_mon.0=0000-2200\nwireless.1.schedule_mon.1=0000-2200\n"
				.. "wireless.1.schedule_tue.0=0700-2200\nwireless.1.schedule_tue.1=0700-2200\n"
				.. "wireless.1.schedule_wed.0=0700-2200\nwireless.1.schedule_wed.1=0700-2200\n"
				.. "wireless.1.schedule_thu.0=0700-2200\nwireless.1.schedule_thu.1=0700-2200\n"
				.. "wireless.1.schedule_fri.0=0700-2200\nwireless.1.schedule_fri.1=0700-2200\n"
				.. "wireless.1.schedule_sat.0=0700-1300\nwireless.1.schedule_sat.1=1400-1530\n"
				.. "wireless.1.schedule_sat.2=1600-2359\n"
			local off_blob = base .. "wireless.1.schedule_enabled=disabled\n"
			local function iface()
				for _, sec in pairs(db.wireless or {}) do
					if sec[".type"] == "wifi-iface" and sec.ssid == "net" then return sec end
				end
			end

			local rt, vt = inform._parse_wifi_system_cfg(on_blob)
			assert_eq(#vt[1].schedule_lines, 14, "seven days, fourteen lines")
			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			assert_eq(iface().openuf_schedule, "0=00:00-23:59 1=00:00-22:00 1=00:00-22:00 "
				.. "2=07:00-22:00 2=07:00-22:00 3=07:00-22:00 3=07:00-22:00 4=07:00-22:00 "
				.. "4=07:00-22:00 5=07:00-22:00 5=07:00-22:00 6=07:00-13:00 6=14:00-15:30 "
				.. "6=16:00-23:59", "push 1: stored")

			rt, vt = inform._parse_wifi_system_cfg(off_blob)
			assert_eq(vt[1].schedule_lines, false, "push 2: no schedule")
			ucihelper.apply_config({radio_table = rt, vap_table = vt}, nil)
			assert_nil(iface().openuf_schedule, "push 2: removed")
		end
	},
	{
		name = "inform packet: _sched_resync follows the schedule once the clock is trusted, with a ledger",
		fn = function()
			local ws = inform._wlansched
			local orig = {uci = inform._ucihelper, time = inform._time, save = inform._state.save,
				ct = inform._clock_trusted, exec = ws._exec, read = ws._read_file, popen = ws._popen}
			ws._popen = function() return "OK\n" end
			local links = {["phy0-ap1"] = true}
			ws._read_file = function(p)
				local n = p:match("^/sys/class/net/(.-)/flags$")
				if links[n] == nil then return nil end
				return links[n] and "0x1003\n" or "0x1002\n"
			end
			ws._exec = function(c)
				local n, how = c:match("^ip link set dev (%S+) (%a+)")
				links[n] = (how == "up")
				return 0
			end
			local lines = {"0=00:00-23:59", "1=00:00-22:00", "2=07:00-22:00", "3=07:00-22:00",
				"4=07:00-22:00", "5=07:00-22:00", "6=07:00-23:59"}
			local vaps = {{ifnames = {"phy0-ap1"}, lines = lines}}
			inform._ucihelper = {schedule_vaps = function() return vaps end}
			local trusted = false
			inform._clock_trusted = function() return trusted end
			local saves = 0
			inform._state.save = function() saves = saves + 1 end
			-- 2026-10-12 is a Monday; os.time and os.date both use local time.
			local now
			inform._time = function() return now end
			local mon_2300 = os.time({year = 2026, month = 10, day = 12, hour = 23, min = 0})
			local tue_0700 = os.time({year = 2026, month = 10, day = 13, hour = 7, min = 0})
			local ok, err = pcall(function()
				local st = {}
				now = mon_2300
				local log = with_stderr(function() assert_false(inform._sched_resync(st), "clock unknown") end)
				assert_true(links["phy0-ap1"], "unknown clock: left up")
				assert_eq(log, "", "quiet")
				trusted = true
				-- Monday 06:00 is inside Monday's 00:00-22:00 but outside
				-- Tuesday's 07:00-22:00: pins the weekday (os.date's wday is 1-based).
				now = os.time({year = 2026, month = 10, day = 12, hour = 6, min = 0})
				assert_false(inform._sched_resync(st), "Monday 06:00: on-time, nothing to do")
				assert_true(links["phy0-ap1"], "still up")
				now = mon_2300
				log = with_stderr(function() assert_true(inform._sched_resync(st), "changed") end)
				assert_false(links["phy0-ap1"], "Monday 23:00: down")
				assert_eq(table.concat(st.sched_vaps_down, " "), "phy0-ap1", "ledger")
				assert_eq(saves, 1, "saved")
				assert_true(log:find("down: phy0-ap1", 1, true) ~= nil, "said so")
				assert_false(inform._sched_resync(st), "again: nothing")
				assert_eq(saves, 1, "nothing saved")
				now = tue_0700
				log = with_stderr(function() assert_true(inform._sched_resync(st), "changed") end)
				assert_true(links["phy0-ap1"], "Tuesday 07:00: up")
				assert_nil(st.sched_vaps_down, "ledger cleared")
				assert_eq(saves, 2, "saved")
				assert_true(log:find("up: phy0-ap1", 1, true) ~= nil, "said so")

				-- selfrun_guest_mode=off holds it too: the schedule's end leaves it down.
				now = mon_2300
				with_stderr(function() inform._sched_resync(st) end)
				st.guest_vaps_down = {"phy0-ap1"}
				now = tue_0700
				with_stderr(function() inform._sched_resync(st) end)
				assert_false(links["phy0-ap1"], "selfrun still holds it")
				assert_nil(st.sched_vaps_down, "but the schedule no longer does")
				st.guest_vaps_down = nil

				-- The schedule removed while it held a WLAN down: brought back up.
				now = mon_2300
				links["phy0-ap1"] = true
				with_stderr(function() inform._sched_resync(st) end)
				assert_false(links["phy0-ap1"], "down")
				vaps = {}
				with_stderr(function() inform._sched_resync(st) end)
				assert_true(links["phy0-ap1"], "no schedule any more: up")
				assert_nil(st.sched_vaps_down, "ledger cleared")
				local n = saves
				assert_false(inform._sched_resync(st), "no schedule, no ledger: nothing")
				assert_eq(saves, n, "nothing saved")
			end)
			inform._ucihelper, inform._time, inform._state.save, inform._clock_trusted =
				orig.uci, orig.time, orig.save, orig.ct
			ws._exec, ws._read_file, ws._popen = orig.exec, orig.read, orig.popen
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: the clock is trusted once the controller's time agrees, via a /var/run mark",
		fn = function()
			local orig = {time = inform._time, read = inform._read_file, touch = inform._touch}
			local files = {}
			inform._read_file = function(p) return files[p] end
			inform._touch = function(p) files[p] = "" end
			inform._time = function() return 1791664111 end
			inform._clock_ok = false
			local ok, err = pcall(function()
				assert_false(inform._clock_trusted(), "no mark yet")
				inform._note_server_time({server_time_in_utc = "1791660000000"})
				assert_false(inform._clock_trusted(), "68 minutes apart: not trusted")
				inform._note_server_time({})
				assert_false(inform._clock_trusted(), "no server time: not trusted")
				inform._note_server_time({server_time_in_utc = "1791664106669"})
				assert_true(inform._clock_trusted(), "5 s apart: trusted")
				assert_eq(files[inform.CLOCK_OK_FILE], "", "marked")
				-- A restart of openUF (not a reboot) finds the mark.
				inform._clock_ok = false
				assert_true(inform._clock_trusted(), "after a restart")
				files = {}
				inform._clock_ok = false
				assert_false(inform._clock_trusted(), "after a reboot: unknown again")
			end)
			inform._time, inform._read_file, inform._touch = orig.time, orig.read, orig.touch
			inform._clock_ok = false
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a clock that keeps disagreeing restarts the NTP client, a bounded number of times",
		fn = function()
			local orig = {time = inform._time, read = inform._read_file, touch = inform._touch,
				run = inform._sysinfo._run_cmd}
			local files, cmds = {}, {}
			inform._read_file = function(p) return files[p] end
			inform._touch = function(p) files[p] = "" end
			inform._sysinfo._run_cmd = function(c) cmds[#cmds + 1] = c; return true end
			-- AP2, 2026-12-31: 544227 s behind the controller.
			inform._time = function() return 1798000000 - 544227 end
			inform._clock_ok, inform._clock_bad, inform._clock_kicks = false, 0, 0
			local wrong = {server_time_in_utc = "1798000000000"}
			local ok, err = pcall(function()
				for _ = 1, inform.CLOCK_KICK_AFTER - 1 do inform._note_server_time(wrong) end
				assert_eq(#cmds, 0, "not on the first disagreements: NTP may be about to set it")
				inform._note_server_time(wrong)
				assert_eq(#cmds, 1, "restarted")
				assert_eq(cmds[1], inform.CLOCK_KICK_CMD, "the sysntpd restart, only where it is enabled")
				assert_true(cmds[1]:find("sysntpd enabled", 1, true) ~= nil, "a disabled client is not started")
				assert_false(inform._clock_trusted(), "the controller's time is not taken as the clock")
				-- Still wrong: again after CLOCK_KICK_EVERY answers, then never more than MAX.
				for _ = 1, inform.CLOCK_KICK_EVERY * (inform.CLOCK_KICK_MAX + 2) do
					inform._note_server_time(wrong)
				end
				assert_eq(#cmds, inform.CLOCK_KICK_MAX, "bounded")
				-- The clock comes right: trusted, and nothing more is run.
				inform._time = function() return 1798000003 end
				inform._note_server_time(wrong)
				assert_true(inform._clock_trusted(), "agrees now")
				inform._note_server_time(wrong)
				assert_eq(#cmds, inform.CLOCK_KICK_MAX, "no restart once trusted")
			end)
			inform._time, inform._read_file, inform._touch = orig.time, orig.read, orig.touch
			inform._sysinfo._run_cmd = orig.run
			inform._clock_ok, inform._clock_bad, inform._clock_kicks = false, 0, 0
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: handle_response notes the controller's clock",
		fn = function()
			local orig = inform._note_server_time
			local seen
			inform._note_server_time = function(resp) seen = resp.server_time_in_utc end
			local ok, err = pcall(function()
				inform.handle_response('{"_type":"noop","interval":10,"server_time_in_utc":"1791664106669"}',
					sample_state(), nil)
			end)
			inform._note_server_time = orig
			if not ok then error(err, 0) end
			assert_eq(seen, "1791664106669", "passed on")
		end
	},
	{
		name = "inform packet: every heartbeat runs the schedule check",
		fn = function()
			local orig = {sr = inform._sched_resync, rl = inform._reload_if_changed, rrm = inform._rrm_tick,
				bj = inform.build_json}
			local ran = 0
			inform._sched_resync = function() ran = ran + 1 end
			inform._reload_if_changed = function(_, _, last) return last end
			inform._rrm_tick = function() return false end
			inform.build_json = function() error("stop here") end
			local ok, err = pcall(function()
				with_stderr(function() inform._tick({}, nil, nil, {interval = 10}) end)
			end)
			inform._sched_resync, inform._reload_if_changed, inform._rrm_tick, inform.build_json =
				orig.sr, orig.rl, orig.rrm, orig.bj
			if not ok then error(err, 0) end
			assert_eq(ran, 1, "before build_json")
		end
	},
	{
		name = "inform packet: every heartbeat applies the speed limits after build_json, not without it",
		fn = function()
			local orig = {sh = inform._shaper_resync, rl = inform._reload_if_changed, rrm = inform._rrm_tick,
				bj = inform.build_json, bp = inform.build_packet}
			local order = {}
			inform._shaper_resync = function() order[#order + 1] = "shaper" end
			inform._reload_if_changed = function(_, _, last) return last end
			inform._rrm_tick = function() return false end
			inform.build_json = function() order[#order + 1] = "build_json"; return "{}" end
			inform.build_packet = function() error("stop here") end
			local ok, err = pcall(function()
				with_stderr(function() inform._tick({}, nil, nil, {interval = 10}) end)
				assert_eq(table.concat(order, ","), "build_json,shaper", "on the stations it just listed")
				order = {}
				inform.build_json = function() error("no payload") end
				with_stderr(function() inform._tick({}, nil, nil, {interval = 10}) end)
				assert_eq(#order, 0, "no fresh listing: nothing applied")
			end)
			inform._shaper_resync, inform._reload_if_changed, inform._rrm_tick, inform.build_json,
				inform.build_packet = orig.sh, orig.rl, orig.rrm, orig.bj, orig.bp
			if not ok then error(err, 0) end
		end
	},
	{
		-- The controller sends rate-update for any client with a WiFi Speed
		-- Limit profile of its own, not only portal guests: each time it
		-- connects, roams or reconnects (the qos_policy_applied latch) and
		-- when the profile changes. update_sta_qosrate takes it for any
		-- associated station, and -1 lifts that station's cap.
		name = "inform packet: rate-update keeps a per-client limit for any associated client",
		fn = function()
			local save, saves = inform._state.save, 0
			inform._state.save = function() saves = saves + 1 end
			local real_sh, synced = inform._shaper, {}
			inform._shaper = {sync = function(d) synced[#synced + 1] = d end}
			local ok, err = pcall(function()
				local st = sample_state({})
				inform._shape_obs = {complete = true,
					by_ifname = {wlan0 = {down = 5000, macs = {"de:ad:be:ef:00:02"}}},
					where = {["de:ad:be:ef:00:02"] = "wlan0"}, conn = {["de:ad:be:ef:00:02"] = 30}}
				local function upd(mac, ul, dl)
					inform.handle_response(cjson.encode({_type = "cmd", cmd = "rate-update", mac = mac,
						ul_max = ul, ul_min = 64, dl_max = dl, dl_min = 64}), st)
				end
				upd("DE:AD:BE:EF:00:02", 2048, 4096)
				assert_eq(st.sta_rates["de:ad:be:ef:00:02"].up, 2048, "upload kbps")
				assert_eq(st.sta_rates["de:ad:be:ef:00:02"].down, 4096, "download kbps")
				assert_eq(saves, 1, "persisted")
				assert_eq(#synced, 1, "applied at once")
				assert_eq(synced[1].wlan0.down.stas["de:ad:be:ef:00:02"], 4096, "replacing the WLAN's 5000")
				upd("de:ad:be:ef:00:02", 2048, 4096)
				assert_eq(saves, 1, "a repeat changes nothing")
				assert_eq(#synced, 1, "and applies nothing")
				upd("de:ad:be:ef:00:02", -1, 4096)
				assert_eq(st.sta_rates["de:ad:be:ef:00:02"].up, -1, "-1 is kept: it lifts the cap")
				upd("de:ad:be:ef:00:02", nil, 0)
				assert_eq(st.sta_rates["de:ad:be:ef:00:02"].down, -1, "missing or 0 is -1 too")
				assert_eq(synced[#synced].wlan0.down.stas["de:ad:be:ef:00:02"], 0, "uncapped under the WLAN limit")
				local before = saves
				upd("de:ad:be:ef:00:03", 2048, 4096)
				assert_nil(st.sta_rates["de:ad:be:ef:00:03"], "not associated here: ignored, as the firmware does")
				assert_eq(saves, before, "not even stored")
				upd("x;reboot", 1, 1)
				assert_nil(st.sta_rates["x;reboot"])
				inform._shape_obs = nil
				upd("de:ad:be:ef:00:04", 512, 512)
				assert_eq(st.sta_rates["de:ad:be:ef:00:04"].down, 512, "before the first heartbeat: kept")
			end)
			inform._state.save, inform._shaper, inform._shape_obs = save, real_sh, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: _shaper_resync shapes each listed client at its WLAN's limit or its own",
		fn = function()
			local save = inform._state.save
			inform._state.save = function() end
			local real_sh, got = inform._shaper, nil
			inform._shaper = {sync = function(d) got = d end}
			local ok, err = pcall(function()
				local A, B, C = "de:ad:be:ef:00:0a", "de:ad:be:ef:00:0b", "de:ad:be:ef:00:0c"
				local st = sample_state({sta_rates = {[B] = {up = 300, down = -1}, [C] = {up = -1, down = 200}}})
				inform._sta_conn = {}
				inform._shape_obs = {complete = true,
					by_ifname = {
						wlan0 = {down = 5000, up = 1000, macs = {A, B}},
						wlan1 = {macs = {C}},
						wlan2 = {macs = {"de:ad:be:ef:00:0d"}},
					},
					where = {[A] = "wlan0", [B] = "wlan0", [C] = "wlan1", ["de:ad:be:ef:00:0d"] = "wlan2"},
					conn = {[A] = 10, [B] = 10, [C] = 10}}
				assert_true(inform._shaper_resync(st))
				assert_eq(got.wlan0.down.default, 5000, "the WLAN's limit for new clients")
				assert_eq(got.wlan0.down.stas[A], 5000, "A at the WLAN's limit, in its own class")
				assert_eq(got.wlan0.up.stas[A], 1000)
				assert_eq(got.wlan0.down.stas[B], 0, "B's own -1: uncapped")
				assert_eq(got.wlan0.up.stas[B], 300, "B's own upload limit")
				assert_eq(got.wlan1.down.stas[C], 200, "a client's download limit alone, on an unlimited WLAN")
				assert_nil(got.wlan1.down.default)
				assert_nil(got.wlan2, "no limit anywhere: not shaped")
			end)
			inform._state.save, inform._shaper, inform._shape_obs = save, real_sh, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a client's own limit lasts one association",
		fn = function()
			local save, saves = inform._state.save, 0
			inform._state.save = function() saves = saves + 1 end
			local real_sh = inform._shaper
			inform._shaper = {sync = function() end}
			local ok, err = pcall(function()
				local A, B = "de:ad:be:ef:00:0a", "de:ad:be:ef:00:0b"
				local st = sample_state({sta_rates = {[A] = {up = 300, down = 300}, [B] = {up = 1, down = 1}}})
				inform._sta_conn = {}
				local function obs(complete, conn)
					local where, macs = {}, {}
					for m in pairs(conn) do where[m] = "wlan0"; macs[#macs + 1] = m end
					inform._shape_obs = {complete = complete, by_ifname = {wlan0 = {macs = macs}},
						where = where, conn = conn}
				end
				obs(true, {[A] = 100, [B] = 100})
				inform._shaper_resync(st)
				assert_true(st.sta_rates[A] and st.sta_rates[B], "both still connected")
				assert_eq(saves, 0, "nothing changed")
				obs(true, {[A] = 110})
				inform._shaper_resync(st)
				assert_nil(st.sta_rates[B], "B left: its limit goes")
				assert_eq(saves, 1, "persisted")
				obs(false, {})
				inform._shaper_resync(st)
				assert_true(st.sta_rates[A] ~= nil, "a listing that failed proves nothing: A's kept")
				obs(true, {[A] = 5})
				inform._shaper_resync(st)
				assert_nil(st.sta_rates, "A's connected time dropped: a new association, the limit goes")
			end)
			inform._state.save, inform._shaper, inform._shape_obs = save, real_sh, nil
			inform._sta_conn = {}
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: build_json hands each netdev's stations and limits to the shaper",
		fn = function()
			local orig_si, orig_uci = inform._sysinfo, inform._ucihelper
			local ok, err = pcall(function()
				inform._sysinfo = setmetatable({sta_table = function(ifname)
					if ifname == "wlan0" then return {{mac = "DE:AD:BE:EF:00:0A", connected_sec = 42}} end
					if ifname == "wlan0.10" then return {{mac = "de:ad:be:ef:00:0b", connected_sec = 7}} end
					error("iw failed")
				end}, {__index = orig_si})
				inform._ucihelper = setmetatable({
					get_vap_table = function()
						return {
							{name = "a", essid = "corp", radio_name = "radio0", radio = "ng", usage = "user",
							 ratelimit_down = 5000, ratelimit_up = 1000},
							{name = "b", essid = "iot", radio_name = "radio0", radio = "ng", usage = "user"},
						}
					end,
					get_ifnames_for_vap = function(_, essid)
						if essid == "corp" then return {"wlan0", "wlan0.10"} end
						return {"wlan1"}
					end,
				}, {__index = orig_uci})
				local out = cjson.decode(inform.build_json(sample_state({adopted = true}), {}, nil))
				local o = inform._shape_obs
				assert_eq(o.by_ifname.wlan0.down, 5000, "the WLAN's limits on each of its netdevs")
				assert_eq(o.by_ifname["wlan0.10"].up, 1000, "a VLAN netdev's too")
				assert_eq(o.by_ifname.wlan0.macs[1], "de:ad:be:ef:00:0a", "lower-cased")
				assert_eq(o.where["de:ad:be:ef:00:0b"], "wlan0.10", "shaped where it is listed")
				assert_eq(o.conn["de:ad:be:ef:00:0a"], 42)
				assert_false(o.complete, "wlan1's listing failed")
				for _, v in ipairs(out.vap_table or {}) do
					assert_nil(v.ratelimit_down, "internal: never sent")
					assert_nil(v.ratelimit_up)
				end
			end)
			inform._sysinfo, inform._ucihelper, inform._shape_obs = orig_si, orig_uci, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: Forget puts UCI back the way it was before the controller's push",
		fn = function()
			-- UniFi firmware answers setdefault with a factory reset (no SSID,
			-- no VLAN); openUF undoes its own writes instead of rebooting.
			local ucihelper, db = new_apply_env()
			local c = ucihelper._uci.cursor()
			c:set("wireless", "radio0", "channel", "6")
			-- The user's own SSID, which use_only_unifi_wlan switches off.
			c:set("wireless", "default_radio0", "wifi-iface")
			c:set("wireless", "default_radio0", "device", "radio0")
			c:set("wireless", "default_radio0", "ssid", "Mine")
			-- A hand-tuned rate on a radio openUF never rate-managed.
			c:set("wireless", "radio1", "basic_rate", {"6000"})
			c:set("network", "lan", "interface")
			c:set("network", "lan", "device", "br-lan")
			local function dump(t)
				local out = {}
				for cfgname, secs in pairs(t) do
					for name, sec in pairs(secs) do
						for k, v in pairs(sec) do
							if type(v) == "table" then v = table.concat(v, ",") end
							out[#out + 1] = cfgname .. "." .. name .. "." .. k .. "=" .. tostring(v)
						end
					end
				end
				table.sort(out)
				return table.concat(out, "\n")
			end
			local before = dump(db)

			local cmds = {}
			ucihelper._run_cmd = function(cmd) cmds[#cmds + 1] = cmd; return true end
			local rt, vt = inform._parse_wifi_system_cfg(
				"radio.1.phyname=radio0\nradio.1.channel=6\n"
				.. "stamgr.1.status=true\nstamgr.1.radio=ng\n"
				.. "stamgr.1.minrssi.status=true\nstamgr.1.minrssi.rssi=15\n"
				.. "stamgr.1.loadbalance.status=true\nstamgr.1.loadbalance.maxsta=3\n"
				.. "aaa.1.ssid=IoT\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.1.br.devname=br0.20\n"
				.. "wireless.1.ssid=IoT\nwireless.1.parent=radio0\n"
				.. "wireless.1.minrate_data=12000\nwireless.1.minrate_cck_rates.status=false\n")
			ucihelper.apply_config({radio_table = rt, vap_table = vt},
				{net = {lan_cpueth = "eth0"}, config = {use_only_unifi_wlan = true}})
			assert_eq(db.wireless.default_radio0.disabled, "1", "push: the user's SSID is off")
			assert_eq(db.wireless.radio0.openuf_rates, "1", "push: rates managed")
			assert_eq(db.wireless.radio0.loadbalance_maxsta, "3", "push: load balance cap")
			assert_not_nil(db.network.openuf_vlan20, "push: the VLAN 20 network")

			cmds = {}
			ucihelper.forget()
			-- set_wlan_exclusive leaves its stamp at "0", which is how it
			-- marks a section it switched back on.
			assert_eq(db.wireless.default_radio0.disabled, "0", "the user's SSID is back on")
			db.wireless.default_radio0.disabled = nil
			db.wireless.default_radio0.openuf_autodisabled = nil
			assert_eq(dump(db), before, "every other write is undone, hand-made options kept")
			assert_eq(table.concat(cmds, "|"),
				"/etc/init.d/network reload 2>/dev/null|wifi reload", "network, then wireless")
		end
	},
	{
		name = "inform: Forget tears down per-port VLANs, steering and the LED from the pre-reset state",
		fn = function()
			local orig = {sv = inform._switchvlan, us = inform._usteer, uh = inform._ucihelper,
				led = inform._led, fw = inform._firewall, mtime = inform._state_mtime,
				load = inform._state.load, stderr = io.stderr}
			io.stderr = {write = function() end}
			local restored, steer, forgot, leds = {}, {}, 0, {}
			inform._switchvlan = {restore = function(st) restored[#restored + 1] = st.dsa_brlan_ports end}
			inform._usteer = {set_enabled = function(on, _, ra) steer[#steer + 1] = tostring(on) .. tostring(ra) end}
			inform._ucihelper = {forget = function() forgot = forgot + 1 end}
			inform._led = {set_enabled = function(_, on) leds[#leds + 1] = on end}
			inform._firewall = {reconcile = function() end}
			local ledger = {lan = "lan1 lan2"}
			local ok, err = pcall(inform.handle_response, '{"_type":"setdefault"}',
				sample_state({adopted = true, dsa_brlan_ports = ledger, led_enabled = false}),
				{config = {}})
			inform._state_mtime = function() return "reset" end
			inform._state.load = function() return {adopted = false} end
			local ok2, err2 = pcall(inform._reload_if_changed,
				sample_state({adopted = true, dsa_brlan_ports = ledger, led_enabled = true}),
				{config = {}}, "before")
			inform._switchvlan, inform._usteer, inform._ucihelper, inform._led, inform._firewall,
				inform._state_mtime, inform._state.load, io.stderr =
				orig.sv, orig.us, orig.uh, orig.led, orig.fw, orig.mtime, orig.load, orig.stderr
			inform._controller_interval = nil
			assert_true(ok, tostring(err))
			assert_true(ok2, tostring(err2))
			assert_eq(#restored, 2, "per-port VLAN restored on both paths")
			assert_eq(restored[1], ledger, "from the ledger the reset cleared (setdefault)")
			assert_eq(restored[2], ledger, "and on reset-inform")
			assert_eq(table.concat(steer, ","), "falsefalse,falsefalse", "band steering and roaming assistant off")
			assert_eq(forgot, 2, "the WLANs are torn down on both paths")
			assert_eq(#leds, 1, "only the LED the controller switched off comes back on")
			assert_true(leds[1], "on")
		end
	},
	{
		name = "inform: an 11k-scan request with two due times fires each once when it falls due",
		fn = function()
			local FILE = "/tmp/openuf_test_scan_request2"
			local orig = {file = inform.SCAN_REQUEST_FILE, time = inform._time,
				scan = inform._scan_all_radios, stderr = io.stderr}
			io.stderr = {write = function() end}
			local scans = 0
			inform._scan_all_radios = function() scans = scans + 1; return 2 end
			inform.SCAN_REQUEST_FILE = FILE
			local now = 1000000
			inform._time = function() return now end
			local function request(...)
				local f = io.open(FILE, "w"); f:write(table.concat({...}, "\n"), "\n"); f:close()
			end
			local function left()
				local f = io.open(FILE, "r")
				if not f then return nil end
				local b = f:read("*a"); f:close(); return b
			end

			-- Due at +100 s and +2000 s.
			os.remove(FILE)
			request(now + 100, now + 2000)
			local early = inform._maybe_scan_neighbours({}, {last_scan = 0})
			local early_left = left()
			now = now + 100
			local first = inform._maybe_scan_neighbours({}, {last_scan = 0})
			local first_left = left()
			now = now + 10
			local between = inform._maybe_scan_neighbours({}, {last_scan = 0})
			now = now + 1890 + 5
			local second = inform._maybe_scan_neighbours({}, {last_scan = 0})
			local second_gone = left() == nil
			local scans_two = scans

			-- Both overdue on one heartbeat (a long blocking cycle): one scan.
			scans = 0
			request(now - 30, now - 5)
			local both = inform._maybe_scan_neighbours({}, {last_scan = 0})
			local both_gone = left() == nil
			local scans_both = scans

			-- One stale, one pending: the stale one is dropped, the other kept.
			scans = 0
			request(now - 3600, now + 50)
			local mixed = inform._maybe_scan_neighbours({}, {last_scan = 0})
			local mixed_left = left()

			-- Beyond the window (clock stepped back): dropped, not kept for hours.
			request(now + 7200)
			local ahead = inform._maybe_scan_neighbours({}, {last_scan = 0})
			local ahead_gone = left() == nil

			os.remove(FILE)
			inform.SCAN_REQUEST_FILE, inform._time, inform._scan_all_radios, io.stderr =
				orig.file, orig.time, orig.scan, orig.stderr

			assert_false(early, "nothing before the first due time")
			assert_eq(early_left, (1000000 + 100) .. "\n" .. (1000000 + 2000) .. "\n",
				"and the file is left untouched")
			assert_true(first, "the first due time scans")
			assert_eq(first_left, (1000000 + 2000) .. "\n", "and only the second is kept")
			assert_false(between, "nothing between the two")
			assert_true(second, "the second due time scans")
			assert_true(second_gone, "then the request is gone")
			assert_eq(scans_two, 2, "two scans in all")
			assert_true(both, "two overdue times scan")
			assert_eq(scans_both, 1, "once")
			assert_true(both_gone, "and both are consumed")
			assert_false(mixed, "a stale time does not scan")
			assert_eq(mixed_left, tostring(now + 50) .. "\n", "the pending one survives")
			assert_false(ahead, "a time beyond the window does not scan")
			assert_true(ahead_gone, "and is dropped")
		end
	},
	{
		name = "inform: with no rrm_request_interval set, beacon requests go out every ten minutes",
		fn = function()
			-- Ten minutes, by decision: the Environment view follows the air
			-- as closely as a client can tell us. (Upstream went hourly because
			-- hostapd logs every report as ~15 hex lines; the log cost is
			-- accepted here and rrm_request_interval is the knob.)
			local orig_rrm, orig_sysinfo, orig_time =
				inform._rrmscan, inform._sysinfo, inform._time
			local asked, t = 0, 1000
			inform._time = function() return t end
			inform._rrmscan = {
				collector_ensure = function() end,
				harvest          = function() return {}, {aa = true} end,
				hostapd_objects  = function() return {"hostapd.wlan0"} end,
				capable_stations = function() return {"aa:bb:cc:dd:ee:01"} end,
				request          = function() asked = asked + 1 end,
			}
			inform._sysinfo = setmetatable({
				radio_caps = function() return {channel = 36} end,
			}, {__index = orig_sysinfo})

			local cfg = {config = {rrm_enrichment = true}}
			inform._rrm_asked = {}
			inform._rrm_next_request = 0
			inform._rrm_rr = 0

			inform._rrm_tick(cfg)
			t = 1000 + 300;  inform._rrm_tick(cfg)
			t = 1000 + 599;  inform._rrm_tick(cfg)
			local before_ten = asked
			t = 1000 + 600;  inform._rrm_tick(cfg)

			inform._rrmscan, inform._sysinfo, inform._time = orig_rrm, orig_sysinfo, orig_time
			inform._rrm_asked = {}
			inform._rrm_next_request = 0

			assert_eq(before_ten, 1, "one request in the first ten minutes")
			assert_eq(asked, 2, "the next one ten minutes later")
		end
	},
	{
		name = "inform: a tick's resyncs and payload share one netifd answer",
		fn = function()
			-- Once a minute the l2guard and usteer resyncs each asked netifd
			-- for the VAP list, and the payload asked again: three
			-- `ubus call network.wireless status` on the same tick.
			local u = dofile("openuf/ucihelper.lua")
			local orig = {
				ucihelper = inform._ucihelper,
				build_json = inform.build_json, build_packet = inform.build_packet,
				http_post = inform.http_post, parse_packet = inform.parse_packet,
				reload = inform._reload_if_changed, rrm = inform._rrm_tick,
				l2guard = inform._l2guard, usteer = inform._usteer, popen = u._popen,
				l2_next = inform._l2guard_next, us_next = inform._usteer_filter_next,
				us_built = inform._usteer_filter_built,
			}
			local asks = 0
			u._popen = function(cmd)
				if cmd:find("network.wireless status", 1, true) then
					asks = asks + 1
					return '{"radio0":{"interfaces":[{"ifname":"phy0-ap0","config":{"ssid":"a"}}]}}'
				end
				return ""
			end
			inform._ucihelper = u
			local in_payload
			inform._reload_if_changed = function(_, _, last) return last end
			inform._rrm_tick = function() return false end
			inform.build_json = function()
				in_payload = u.get_ifname_for_radio("radio0")
				return "{}"
			end
			inform.build_packet = function() return "pkt" end
			inform.http_post = function() return "body" end
			inform.parse_packet = function() return '{"_type":"noop"}' end
			inform._l2guard = {reconcile = function() end}
			inform._usteer = {reconcile_filter = function() end, filter_wanted = function() return true end}
			local st = {inform_url = "http://unifi:8080/inform",
				l2guard = {bpdu = true, ifnames = {"phy0-ap0"}}}
			local ctx = {interval = 10, backoff = 10}
			local ok, err = pcall(function()
				inform._l2guard_next, inform._usteer_filter_next = 0, 0
				inform._usteer_filter_built = nil
				inform._tick(st, nil, nil, ctx)
				assert_eq(in_payload, "phy0-ap0", "the payload resolved its VAP")
				assert_eq(inform._usteer_filter_built, "phy0-ap0", "the usteer resync ran")
				assert_eq(asks, 1, "one ubus call for the resyncs and the payload")
				assert_false(u._ws_pass, "the pass ends with the payload")

				inform._tick(st, nil, nil, ctx)
				assert_eq(asks, 2, "the next tick asks again")

				-- A pass a throw left open holds the last cycle's answer.
				u.begin_pass()
				u.get_ifname_for_radio("radio0")
				asks = 0
				inform._tick(st, nil, nil, ctx)
				assert_eq(asks, 1, "a tick never joins a pass left open")
			end)
			inform.build_json, inform.build_packet, inform.http_post, inform.parse_packet =
				orig.build_json, orig.build_packet, orig.http_post, orig.parse_packet
			inform._reload_if_changed, inform._rrm_tick = orig.reload, orig.rrm
			inform._l2guard, inform._usteer, u._popen = orig.l2guard, orig.usteer, orig.popen
			inform._l2guard_next, inform._usteer_filter_next = orig.l2_next, orig.us_next
			inform._usteer_filter_built = orig.us_built
			inform._ucihelper = orig.ucihelper
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _mesh_uplink_phys keeps the socket the wire left from while the mesh station is the uplink",
		fn = function()
			local cfg = {vlan = {cpu_lan = 0, cpu_wan = 6, ports = {lan1 = 3, lan2 = 5}}}
			local air = {backhaul_mode = "wireless", backhaul_wired_phys = 3}
			assert_eq(inform._mesh_uplink_phys(air, cfg, 0), 3, "gateway on the CPU port while wireless: the remembered socket")
			assert_eq(inform._mesh_uplink_phys(air, cfg, 6), 3, "either CPU port")
			assert_nil(inform._mesh_uplink_phys(air, cfg, nil),
				"nothing learnt: today's answer (hold the trunk, refuse every port), never a guess")
			assert_eq(inform._mesh_uplink_phys(air, cfg, 5), 5, "a socket seen: the cable is back, live answer")
			assert_eq(inform._mesh_uplink_phys({backhaul_mode = "wired", backhaul_wired_phys = 3}, cfg, 0), 0,
				"wired: always the live answer")
			assert_nil(inform._mesh_uplink_phys({backhaul_mode = "wireless"}, cfg, nil), "nothing remembered: live")
			assert_eq(inform._mesh_uplink_phys({}, cfg, 0), 0, "no mesh: unchanged, CPU port and all")
		end
	},
	{
		name = "inform: a swconfig push with a mesh and a tagged SSID carries the VLAN over the hop; no mesh takes it back; DSA never",
		fn = function()
			local st = sample_state()
			local real_mv = dofile("openuf/meshvlan.lua")
			local orig = {uci = inform._ucihelper, sw = inform._switchvlan, mv = inform._meshvlan,
				lb = inform._backhaul.lan_bridge, usteer = inform._usteer.set_enabled, stderr = io.stderr,
				ss = inform._sysinfo.switch_status, up = inform._sysinfo.uplink_phys_port}
			io.stderr = {write = function() end}
			local calls = {}
			inform._meshvlan = {record = real_mv.record,
				reconcile = function(rec, prev) calls[#calls + 1] = {rec = rec, prev = prev}; return true end,
				resync = function() return true end}
			inform._ucihelper = {apply_config = function() end}
			inform._switchvlan = {apply = function() end, restore = function() end}
			inform._backhaul.lan_bridge = function() return "br-lan" end
			inform._usteer.set_enabled = function() end
			inform._sysinfo.switch_status = function() return {ports = {}, arl = {}} end
			inform._sysinfo.uplink_phys_port = function() return nil end
			local cfg = {net = {lan_cpueth = "eth0", lan_vlanid = 1, ports = {{idx = 1, swport = "lan1"}}},
				vlan = {device = "switch0", cpu_lan = 0, cpu_wan = 0, ports = {lan1 = 3}}}
			local wifi = "aaa.1.ssid=iot\naaa.1.wpa=2\naaa.1.wpa.key.1.mgmt=WPA-PSK\naaa.1.wpa.psk=basepass123\n"
				.. "aaa.1.br.devname=br0.20\n"
				.. "wireless.1.ssid=iot\nwireless.1.parent=radio0\nwireless.1.mode=master\nwireless.1.usage=user\n"
				.. "aaa.3.ssid=vwire-5f3369181f7fbab5\naaa.3.wpa=2\naaa.3.wpa.key.1.mgmt=WPA-PSK\n"
				.. "aaa.3.wpa.psk=backhaulsecret\naaa.3.hide_ssid=true\n"
				.. "wireless.3.ssid=vwire-5f3369181f7fbab5\nwireless.3.parent=radio0\n"
				.. "wireless.3.mode=master\nwireless.3.usage=downlink\nwireless.3.wds=enabled\n"
			local mesh_on = "mesh.status=enabled\nmesh.version=3\nmesh.essid=vwire-5f3369181f7fbab5\n"
				.. "mesh.psk=0123456789abcdef0123456789abcdef\n"
			local function push(sys, c)
				inform.handle_response(('{"_type":"setparam","system_cfg":"%s"}'):format(sys:gsub("\n", "\\n")),
					st, c or cfg)
			end
			local ok, err = pcall(function()
				push(wifi .. mesh_on)
				assert_eq(#calls, 1, "reconciled once")
				assert_eq(calls[1].rec.bridge, "br-lan", "on the LAN bridge")
				assert_eq(table.concat(calls[1].rec.vids, ","), "20", "the tagged SSID's VLAN")
				assert_nil(calls[1].prev, "nothing before")
				assert_eq(st.meshvlan, calls[1].rec, "recorded for the startup rebuild")
				push("netconf.1.ip=172.19.0.2\n")
				assert_eq(#calls, 1, "a push without the WiFi config leaves it alone")
				push(wifi .. "mesh.status=disabled\n")
				assert_eq(#calls, 2, "mesh off: reconciled again")
				assert_nil(calls[2].rec, "nothing wanted")
				assert_eq(calls[2].prev.vids[1], 20, "the ports of the previous record go")
				assert_nil(st.meshvlan, "and the record")
				push(wifi .. "mesh.status=disabled\n")
				assert_eq(#calls, 2, "nothing before, nothing now: not even a reconcile")
				push(wifi .. mesh_on, {net = {lan_cpueth = "br-lan", uplink_detect = "fdb"}})
				assert_eq(#calls, 2, "a DSA board's VLAN bridges have the port by design")
				assert_nil(st.meshvlan, "no record there")
			end)
			inform._ucihelper, inform._switchvlan, inform._meshvlan = orig.uci, orig.sw, orig.mv
			inform._backhaul.lan_bridge, inform._usteer.set_enabled, io.stderr = orig.lb, orig.usteer, orig.stderr
			inform._sysinfo.switch_status, inform._sysinfo.uplink_phys_port = orig.ss, orig.up
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: _meshvlan_resync keeps a swconfig record alive and tears it down once the profile is not swconfig",
		fn = function()
			local orig = {mv = inform._meshvlan, save = inform._state.save}
			local seen = {}
			inform._meshvlan = {resync = function(rec) seen[#seen + 1] = "resync"; return true end,
				reconcile = function(rec, prev) seen[#seen + 1] = rec == nil and prev and "teardown" or "?"; return true end}
			inform._state.save = function() seen[#seen + 1] = "save" end
			local rec = {bridge = "br-lan", vids = {20}}
			local st = {meshvlan = rec}
			local ok, err = pcall(function()
				assert_true(inform._meshvlan_resync(st, {vlan = {ports = {lan1 = 3}}}), "swconfig: resync")
				assert_false(inform._meshvlan_resync(st, {net = {lan_cpueth = "br-lan"}}), "DSA now")
				assert_eq(table.concat(seen, ","), "resync,teardown,save", "torn down and the record dropped")
				assert_nil(st.meshvlan, "gone")
				assert_false(inform._meshvlan_resync({}, {vlan = {ports = {}}}), "no record: nothing")
			end)
			inform._meshvlan, inform._state.save = orig.mv, orig.save
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: forgetting the controller takes the mesh VLAN ports down first",
		fn = function()
			local orig = inform._meshvlan
			local got
			inform._meshvlan = {reconcile = function(rec, prev) got = {rec = rec, prev = prev}; return true end}
			local ok, err = pcall(inform._forget_controller, {meshvlan = {bridge = "br-lan", vids = {20}}}, {})
			inform._meshvlan = orig
			if not ok then error(err, 0) end
			assert_not_nil(got, "reconciled")
			assert_nil(got.rec, "to nothing")
			assert_eq(got.prev.vids[1], 20, "from the record the reset cleared")
		end
	},
	{
		name = "inform: _refresh_net_info reports an address that arrived after startup, and keeps it through a miss",
		fn = function()
			-- Both lab APs sat at 0.0.0.0 in the controller after a fresh
			-- install (2026-10-26): the service starts while udhcpc is still
			-- asking, the startup read finds nothing, and nothing asked again.
			local answers, o_ann = {}, inform._announce
			inform._announce = {get_ip = function(iface)
				answers.iface = iface
				return answers.ip
			end}
			local st = sample_state(); st.ip = nil   -- a nil override is invisible to pairs()
			local cfg = {net = {lan_cpueth = "br-lan"}}
			local out = with_stderr(function() inform._refresh_net_info(st, cfg) end)
			assert_nil(st.ip, "no lease yet: still unknown")
			assert_eq(answers.iface, "br-lan", "asked for lan_cpueth's address")
			assert_eq(out, "", "nothing to log while nothing changed")

			answers.ip = {192, 0, 2, 7}
			out = with_stderr(function() inform._refresh_net_info(st, cfg) end)
			assert_eq(st.ip, "192.0.2.7", "the lease that arrived after startup is picked up")
			assert_contains(out, "address is now 192.0.2.7 (was none)", "and logged once")

			answers.ip = nil
			out = with_stderr(function() inform._refresh_net_info(st, cfg) end)
			assert_eq(st.ip, "192.0.2.7", "a miss (a renew in progress) keeps the last address")
			assert_eq(out, "", "silently")

			answers.ip = {192, 0, 2, 8}
			out = with_stderr(function() inform._refresh_net_info(st, cfg) end)
			assert_eq(st.ip, "192.0.2.8", "a lease that moved the address follows it")
			assert_contains(out, "(was 192.0.2.7)", "naming the old one")
			inform._announce = o_ann
		end
	},
	{
		name = "inform: _tick re-reads the address before it builds the payload",
		fn = function()
			with_tick_env(function()
				inform._announce = {get_ip = function() return {192, 0, 2, 9} end}
				local seen
				inform.build_json = function(st) seen = st.ip; return '{"_type":"state"}' end
				inform._http_post = function() return nil, "unreachable" end
				local st = sample_state(); st.ip = nil
				with_stderr(function() inform._tick(st, {net = {lan_cpueth = "br-lan"}}, nil, fresh_ctx()) end)
				assert_eq(seen, "192.0.2.9", "build_json saw the address read this cycle, not the startup one")
			end)
		end
	},
	{
		name = "net push: IP Settings, DNS order and the controller's hostname out of one blob",
		fn = function()
			local net = inform._parse_net_system_cfg(table.concat({
				"netconf.1.ip=192.0.2.7",
				"netconf.1.netmask=255.255.255.0",
				"route.1.gateway=192.0.2.1",
				"dhcpc.1.status=disabled",
				-- Deliberately out of wire order: resolv.conf's order is the
				-- resolver's preference order, so the index decides, not the
				-- line position.
				"resolv.nameserver.2.ip=192.0.2.3",
				"resolv.nameserver.1.ip=192.0.2.2",
				"resolv.nameserver.3.ip=",
				"resolv.host.1.name=U6IW",
			}, "\n"))
			assert_eq(net.ip, "192.0.2.7", "static address")
			assert_eq(net.netmask, "255.255.255.0", "netmask")
			assert_eq(net.gateway, "192.0.2.1", "gateway")
			assert_false(net.dhcp, "dhcpc.1.status=disabled is NOT DHCP")
			assert_eq(net.device_name, "U6IW", "controller-assigned hostname")
			assert_eq(table.concat(net.dns, ","), "192.0.2.2,192.0.2.3",
				"sorted by wire index, the empty one dropped")
		end
	},
	{
		name = "net push: a DHCP push and a blob with none of these keys",
		fn = function()
			local dh = inform._parse_net_system_cfg("dhcpc.1.status=enabled\nnetconf.1.ip=192.0.2.7")
			assert_true(dh.dhcp, "enabled means DHCP")
			local empty = inform._parse_net_system_cfg("wireless.1.ssid=x")
			assert_nil(empty.ip, "no address pushed")
			assert_false(empty.dhcp, "absent dhcpc.1.status is not DHCP")
			assert_eq(#empty.dns, 0, "no nameservers")
			-- Called on every system_cfg, including the degenerate ones.
			assert_eq(#inform._parse_net_system_cfg(nil).dns, 0, "nil blob is a table, not an error")
		end
	},
	{
		name = "cfg-coverage: a replay sorts a push into consumed / inert / ignored",
		fn = function()
			local report = cfgcov.analyse(table.concat({
				"# no wlan provisioned as no radio found",
				"radio.1.phyname=wifi0",
				"radio.1.channel=36",
				"",
				"wireless.1.devname=ath0",
				"wireless.1.parent=wifi0",
				"wireless.1.ssid=openuf-test",
				"wireless.1.status=enabled",
				-- Claimed by `^wireless%.%d+%.` yet read by nothing: the
				-- MAC-filter decoy from PROTOCOL-VALIDATION.md.
				"wireless.1.mac_acl.policy=deny",
				"unifi.version=10.6.106",
				"",
			}, "\n"), real_parsers(), inform.RECOGNIZED_SYSTEM_CFG)

			local function bucket(key)
				for _, name in ipairs({"consumed", "inert", "ignored"}) do
					for _, row in ipairs(report[name]) do
						if row.key == key then return name end
					end
				end
				return "(absent)"
			end
			assert_eq(bucket("wireless.1.ssid"), "consumed", "the SSID reaches a VAP")
			assert_eq(bucket("radio.1.channel"), "consumed", "the channel reaches a radio")
			assert_eq(bucket("wireless.1.mac_acl.policy"), "inert",
				"recognized by prefix, read by nothing")
			assert_eq(bucket("unifi.version"), "ignored", "neither claimed nor read")
			assert_eq(report.lines, 8, "key=value lines")
			-- The comment and the interior blank. The trailing newline's empty
			-- element is dropped rather than counted.
			assert_eq(report.blanks, 2, "the comment and the blank line")
		end
	},
	{
		name = "cfg-coverage: mutating the value catches a key a fallback hides from deletion",
		fn = function()
			-- radio.<n>.countrycode falls back to the unindexed
			-- radio.countrycode, so DELETING either leaves the regdomain
			-- unchanged and a deletion-only sweep reports both as unread.
			-- Modelled here as a parser with exactly that fallback, so the
			-- probe design is pinned rather than one controller's capture.
			local parsers = {{"fallback", function(blob)
				return blob:match("\na%.1%.k=([%w_]+)") or blob:match("\na%.k=([%w_]+)")
			end}}
			local blob = "\na.1.k=203\na.k=203"
			local report = cfgcov.analyse(blob, parsers, {})
			local verdict = {}
			for _, name in ipairs({"consumed", "inert", "ignored"}) do
				for _, row in ipairs(report[name]) do verdict[row.key] = name end
			end
			assert_eq(verdict["a.1.k"], "consumed", "the indexed key is read, fallback or not")
			-- The unindexed one genuinely cannot be observed while the indexed
			-- one shadows it -- the honest verdict, and why the sweep needs two
			-- captures across a toggle rather than one.
			assert_eq(verdict["a.k"], "ignored", "shadowed: no probe can move the output")
		end
	},
	{
		name = "cfg-coverage: a report never prints a pushed secret",
		fn = function()
			local parsers = {{"none", function() return nil end}}
			local report = cfgcov.analyse(table.concat({
				"aaa.1.wpa.psk=letmeinnow",
				"aaa.1.radius.auth.1.secret=letmeinnow",
				"aaa.1.iapp_key=letmeinnow",
				"authkey=letmeinnow",
				"aaa.1.ssid=openuf-test",
			}, "\n"), parsers, {})
			local out = cfgcov.format(report, {values = true})
			assert_nil(out:find("letmeinnow", 1, true), "no secret in the report")
			assert_true(out:find("openuf%-test") ~= nil, "a non-secret value still prints")
			assert_true(out:find("<redacted>") ~= nil, "and says it was redacted")
		end
	},
	{
		name = "inform packet: dfs-reset only moves a 5 GHz radio that is off its pinned channel",
		fn = function()
			local orig = {
				uci = inform._ucihelper, si = inform._sysinfo,
				run = inform._run_cmd, read = inform._read_file,
				time = inform._time, stderr = io.stderr,
			}
			local said, cmds, request = "", {}, nil
			io.stderr = {write = function(_, s) said = said .. s end}
			-- The AX3000T's own layout: 2.4 on radio0, the DFS 5 GHz on radio1.
			local live, width, nol = 36, 80, nil
			inform._ucihelper = {
				get_radio_table = function()
					return {
						{name = "radio0", radio = "ng", channel = 11},
						{name = "radio1", radio = "na", channel = 100},
					}
				end,
				get_ifname_for_radio = function(r)
					return r == "radio0" and "phy0-ap0" or "phy1-ap0"
				end,
			}
			inform._sysinfo = {
				radio_caps = function(ifname)
					if ifname == "phy1-ap0" then return {channel = live, width = width} end
					-- The 2.4 radio is deliberately off ITS pinned channel
					-- too (1, configured 11): the only thing keeping it out
					-- of this job is the band gate.
					return {channel = 1, width = 20}
				end,
				phy_channels = function()
					return "\t* 5500 MHz [100] \n\t  Radar detection\n\t  DFS state: "
						.. (nol and "unavailable (for 1766 sec)" or "available (for 86400 sec)")
						.. "\n"
				end,
			}
			inform._run_cmd = function(c) cmds[#cmds + 1] = c; return "OK\n" end
			inform._read_file = function(p)
				if p == inform.DFS_RESET_REQUEST_FILE then return request end
				return nil
			end
			inform._time = function() return 1000000 end

			local ok, err = pcall(function()
				-- No request: nothing is read, nothing runs.
				assert_eq(inform._maybe_service_dfs_reset({}), 0, "no request, no work")
				assert_eq(#cmds, 0, "and no command")

				-- Off its channel, the channel is free: one CSA, on the 5 GHz
				-- radio only. The 2.4 radio is never even looked at -- no band
				-- but 5 GHz has DFS.
				request = "1000000\n"
				assert_eq(inform._maybe_service_dfs_reset({}), 1, "one radio moved")
				assert_eq(#cmds, 1, "one command")
				assert_contains(cmds[1], "hostapd_cli -i phy1-ap0 chan_switch 5 "
					.. "5500 sec_channel_offset=1 center_freq1=5530 bandwidth=80 vht",
					"a CSA back to the configured channel, at the live width")
				assert_contains(said, "switching back from channel 36 to the configured 100",
					"and says what it did")
				assert_eq(said:find("phy0%-ap0"), nil,
					"the 2.4 radio is off its channel too and is still not touched")

				-- Already there: the firmware's own first check, and the state
				-- openUF is in on every night but the one after a radar hit.
				cmds, live = {}, 100
				request = "1000000\n"
				assert_eq(inform._maybe_service_dfs_reset({}), 0, "nothing to do")
				assert_eq(#cmds, 0, "no switch when the channel already agrees")

				-- Still on the non-occupancy list: wait, do not ask hostapd.
				-- This is the case that makes the NOL read worth doing --
				-- the kernel would refuse and the AP would have announced a
				-- switch it cannot complete.
				cmds, live, nol, said = {}, 36, true, ""
				request = "1000000\n"
				assert_eq(inform._maybe_service_dfs_reset({}), 0, "left alone")
				assert_eq(#cmds, 0, "no switch attempted")
				assert_contains(said, "still on the non-occupancy list",
					"and the reason is named")
				assert_contains(said, "another 1766 s", "with the time left")

				-- hostapd refusing is reported, not swallowed.
				cmds, nol, said = {}, nil, ""
				inform._run_cmd = function(c) cmds[#cmds + 1] = c; return "FAIL\n" end
				request = "1000000\n"
				assert_eq(inform._maybe_service_dfs_reset({}), 0, "not counted as moved")
				assert_contains(said, "hostapd refused the switch", "and is logged")
				inform._run_cmd = function(c) cmds[#cmds + 1] = c; return "OK\n" end

				-- A stale request (the daemon was down when crond fired) is
				-- dropped rather than acted on hours later.
				cmds, said = {}, ""
				request = tostring(1000000 - inform.DFS_RESET_MAX_AGE - 1) .. "\n"
				assert_eq(inform._maybe_service_dfs_reset({}), 0, "stale, ignored")
				assert_eq(#cmds, 0, "no switch")
				assert_contains(said, "stale dfs-reset request", "and says so")

				-- An unpinned radio is left to the driver: "auto" is the
				-- controller's intent, not a channel to return to. Silently:
				-- every site that lets the controller pick a channel is in
				-- this case, and it is not a problem to report.
				cmds, said = {}, ""
				inform._ucihelper.get_radio_table = function()
					return {{name = "radio1", radio = "na", channel = "auto"}}
				end
				request = "1000000\n"
				assert_eq(inform._maybe_service_dfs_reset({}), 0, "auto is not pinned")
				assert_eq(#cmds, 0, "no switch")
				assert_eq(said, "", "and nothing logged")
				-- Asserted on the reason, not just the silence: "auto" has to
				-- be refused before anything reads the radio, or the live
				-- channel gets compared against nothing.
				local _, why = inform._dfs_reset_radio({channel = "auto"}, "phy1-ap0")
				assert_eq(why, "channel is not pinned", "and refused up front")

				-- A radio the controller turned off is not woken up.
				cmds, said = {}, ""
				inform._ucihelper.get_radio_table = function()
					return {{name = "radio1", radio = "na", channel = 100, disabled = true}}
				end
				request = "1000000\n"
				assert_eq(inform._maybe_service_dfs_reset({}), 0, "a disabled radio is skipped")
				assert_eq(#cmds, 0, "no switch")
			end)
			inform._ucihelper, inform._sysinfo = orig.uci, orig.si
			inform._run_cmd, inform._read_file = orig.run, orig.read
			inform._time, io.stderr = orig.time, orig.stderr
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: authorize-guest refills the nft set only while the portal is built",
		fn = function()
			local real = inform._guestportal
			local filled
			inform._guestportal = {set_authorized = function(macs) filled = macs end}
			local save = inform._state.save
			inform._state.save = function() end
			local ok, err = pcall(function()
				local st = sample_state({guest_authorized = {["de:ad:be:ef:00:02"] = 1}})
				inform._guest_built = nil
				inform.handle_response('{"_type":"cmd","cmd":"authorize-guest","mac":"de:ad:be:ef:00:03"}', st)
				assert_eq(filled, nil, "no portal: the ledger only")
				inform._guest_built = "phy0-ap1=x"
				inform.handle_response('{"_type":"cmd","cmd":"authorize-guest","mac":"de:ad:be:ef:00:04"}', st)
				assert_eq(table.concat(filled, ","), "de:ad:be:ef:00:02,de:ad:be:ef:00:03,de:ad:be:ef:00:04",
					"the whole ledger, sorted")
				inform.handle_response('{"_type":"cmd","cmd":"unauthorize-guest","mac":"de:ad:be:ef:00:02"}', st)
				assert_eq(table.concat(filled, ","), "de:ad:be:ef:00:03,de:ad:be:ef:00:04", "and on unauthorize")
			end)
			inform._guestportal, inform._state.save, inform._guest_built = real, save, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: l2guard leaves the guest rules to guestportal",
		fn = function()
			local real = inform._l2guard
			inform._l2guard = {
				parse = function() return {unknown = {
					"-t nat -A PREROUTING --in-interface ath0 -j GUESTIN", "-t nat -A X -j NEWTHING"}} end,
				spec_from = function() return {} end, reconcile = function() return 0 end,
			}
			local log
			local ok, err = pcall(function()
				log = with_stderr(function() inform._l2guard_apply_push("x", sample_state()) end)
			end)
			inform._l2guard = real
			if not ok then error(err, 0) end
			assert_eq(log:find("GUESTIN", 1, true), nil, "the guest hook is not reported")
			assert_true(log:find("NEWTHING", 1, true) ~= nil, "a real unknown still is")
		end
	},
	{
		name = "inform packet: _guest_resync rebuilds only when the guest netdevs changed",
		fn = function()
			local real, rt = inform._guestportal, inform._time
			local built = 0
			inform._guestportal = {
				bridge_mac = function() return "02:00:00:00:00:aa" end,
				garden_ips = real.garden_ips,
				reconcile = function() built = built + 1; return 1 end,
				listen = function() return {close = function() end} end, PORT = 1,
				SPEC_VERSION = real.SPEC_VERSION,
			}
			local live = {}
			inform._ucihelper = {wlanconf_ifnames = function() return live end}
			local now = 1000
			inform._time = function() return now end
			local ok, err = pcall(function()
				local st = sample_state({guest_portal = {v = 2, enabled = true, portal = true, chains = {}, url = "http://192.0.2.2/"},
					guest_token = "00"})
				inform._guest_enforce(st)          -- startup: wireless not up yet
				assert_eq(built, 1, "built once (with nothing to hook)")
				inform._guest_next = 0
				assert_false(inform._guest_resync(st), "still nothing live: no rebuild")
				live = {{ifname = "phy0-ap1", ssid = "g"}}
				assert_false(inform._guest_resync(st), "not before the interval")
				now = now + inform.GUEST_RESYNC_INTERVAL
				with_stderr(function() assert_true(inform._guest_resync(st), "the VAP came up: rebuilt") end)
				assert_eq(built, 2, "rebuilt once")
				now = now + inform.GUEST_RESYNC_INTERVAL
				assert_false(inform._guest_resync(st), "unchanged: left alone")
				assert_false(inform._guest_resync(sample_state()), "portal off: nothing to do")
			end)
			inform._guestportal, inform._time, inform._ucihelper = real, rt, nil
			inform._guest_server, inform._guest_built, inform._guest_ctx, inform._guest_next = nil, nil, nil, 0
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: _idle sleeps plainly, or answers guests until the deadline",
		fn = function()
			local t = 0
			local selects = {}
			local sock = {
				gettime = function() return t end,
				select = function(r, _, timeout)
					selects[#selects + 1] = (r and "R" or "-") .. timeout
					-- Two guests arrive a second apart, then nobody.
					if r and #selects <= 2 then t = t + 1; return {r[1]} end
					t = t + timeout
					return {}
				end,
			}
			inform._guest_server = nil
			inform._idle(sock, 10)
			assert_eq(table.concat(selects, ","), "-10", "no portal: one plain sleep")
			local real = inform._guestportal
			local served = 0
			inform._guestportal = {serve_one = function(server, ctx)
				assert_eq(type(ctx.arp), "function", "the answer can look the guest up")
				served = served + 1
				return true
			end}
			inform._guest_server = {}
			inform._guest_ctx = {url = "http://192.0.2.2/", ap = "00:00:5e:00:53:02", vaps = {}}
			selects, t = {}, 0
			local ok, err = pcall(inform._idle, sock, 10)
			inform._guestportal = real
			if not ok then
				inform._guest_server, inform._guest_ctx = nil, nil
				error(err, 0)
			end
			assert_eq(served, 2, "two guests answered")
			assert_eq(table.concat(selects, ","), "R10,R9,R8", "waits only for what is left")
			-- Readable with nothing to accept: rest out the wait, do not spin.
			inform._guestportal = {serve_one = function() return false end}
			selects, t = {}, 0
			ok, err = pcall(inform._idle, sock, 10)
			inform._guestportal = real
			inform._guest_server, inform._guest_ctx = nil, nil
			if not ok then error(err, 0) end
			assert_eq(table.concat(selects, ","), "R10,-9", "one try, then a plain sleep")
		end
	},
	{
		name = "inform packet: forgetting the controller tears the guest portal down",
		fn = function()
			local real = inform._guestportal
			local torn, closed = false, false
			inform._guestportal = {reconcile = function(spec) torn = (spec == nil) end}
			inform._guest_server = {close = function() closed = true end}
			inform._guest_built = "x"
			local ok, err = pcall(inform._forget_controller)
			inform._guestportal = real
			local left = inform._guest_server
			inform._guest_server, inform._guest_built = nil, nil
			if not ok then error(err, 0) end
			assert_true(torn, "tables deleted")
			assert_true(closed and left == nil, "listener closed")
		end
	},
	{
		name = "inform packet: unauthorize-guest disconnects the guest after closing the portal on it",
		fn = function()
			local real_fw, real_gp, real_time = inform._firewall, inform._guestportal, inform._time
			local save = inform._state.save
			local order, kicks = {}, {}
			local now = 1000
			inform._time = function() return now end
			inform._state.save = function() end
			inform._firewall = {reconcile = function() end, hostapd_sockets = function() return "" end, deny_sync = function() return false end,
				deauth = function(mac, ifnames)
					kicks[#kicks + 1] = {mac = mac, ifnames = ifnames}; order[#order + 1] = "deauth"
				end}
			inform._guestportal = {set_authorized = function() order[#order + 1] = "nft" end}
			inform._ucihelper = bss_mock()
			inform._guest_kicked = {}
			local ok, err = pcall(function()
				local st = sample_state({guest_authorized = {["de:ad:be:ef:00:02"] = 1}})
				inform._guest_built = "phy0-ap1=x"
				local function cmd(c, mac)
					return inform.handle_response(cjson.encode({_type = "cmd", cmd = c, mac = mac}), st)
				end
				assert_true(cmd("unauthorize-guest", "DE:AD:BE:EF:00:02"), "re-inform")
				assert_eq(#kicks, 1, "one deauth")
				assert_eq(kicks[1].mac, "de:ad:be:ef:00:02", "of that guest, lowercased")
				assert_eq(table.concat(kicks[1].ifnames, ","), "phy0-ap0,phy0-ap1,phy1-ap0",
					"on every BSS: the firmware kicks on every user and guest VAP")
				assert_eq(table.concat(order, ","), "nft,deauth",
					"out of the authorized set first, so it reconnects to the portal")
				cmd("authorize-guest", "de:ad:be:ef:00:03")
				cmd("unauthorize-guest", "x;reboot")
				cmd("unauthorize-guest", nil)
				assert_eq(#kicks, 1, "authorize-guest and a malformed mac kick nobody")
				-- A MAC openUF had no record of is still kicked: the controller
				-- only asks when the station reports authorized.
				cmd("unauthorize-guest", "de:ad:be:ef:00:09")
				assert_eq(#kicks, 2, "kicked without a ledger entry, as the firmware does")
				now = now + inform.GUEST_KICK_HOLD - 1
				cmd("unauthorize-guest", "de:ad:be:ef:00:02")
				assert_eq(#kicks, 2, "a repeat inside the hold is not kicked again")
				now = now + 1
				cmd("unauthorize-guest", "de:ad:be:ef:00:02")
				assert_eq(#kicks, 3, "after the hold it is")
				now = 10
				cmd("unauthorize-guest", "de:ad:be:ef:00:02")
				assert_eq(#kicks, 4, "a clock step backwards does not hold it forever")
				inform._guest_built = nil
				cmd("unauthorize-guest", "de:ad:be:ef:00:05")
				assert_eq(#kicks, 5, "no portal built: still kicked")
			end)
			inform._firewall, inform._guestportal, inform._time = real_fw, real_gp, real_time
			inform._state.save, inform._ucihelper, inform._guest_built = save, nil, nil
			inform._guest_kicked = {}
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: selfrun_guest_mode is kept from mgmt_cfg",
		fn = function()
			local save = inform._state.save
			inform._state.save = function() end
			local ok, err = pcall(function()
				local st = sample_state()
				inform.handle_response(cjson.encode({_type = "setparam",
					mgmt_cfg = "capability=notif\nselfrun_guest_mode=pass\ncfgversion=abc\n"}), st)
				assert_eq(st.guest_selfrun, "pass", "pass")
				inform.handle_response(cjson.encode({_type = "setparam",
					mgmt_cfg = "selfrun_guest_mode=off\n"}), st)
				assert_eq(st.guest_selfrun, "off", "off")
				inform.handle_response(cjson.encode({_type = "setparam",
					mgmt_cfg = "selfrun_guest_mode=weird\n"}), st)
				assert_eq(st.guest_selfrun, "pass", "like the firmware, only off is off")
				inform.handle_response(cjson.encode({_type = "setparam",
					mgmt_cfg = "selfrun_guest_mode=off\n"}), st)
				inform.handle_response(cjson.encode({_type = "setparam", mgmt_cfg = "cfgversion=x\n"}), st)
				assert_eq(st.guest_selfrun, "off", "absent: unchanged")
			end)
			inform._state.save = save
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: selfrun starts after 3 unanswered informs; pass opens the portal, off takes the guest WLANs down",
		fn = function()
			local orig = {
				build_json = inform.build_json, build_packet = inform.build_packet,
				http_post = inform.http_post, parse_packet = inform.parse_packet,
				handle_response = inform.handle_response,
				reload = inform._reload_if_changed, rrm = inform._rrm_tick,
				stderr = io.stderr, gp = inform._guestportal, vaps = inform._guest_vaps,
				save = inform._state.save, ws = inform._wlansched,
			}
			local logged = {}
			io.stderr = {write = function(_, s) logged[#logged + 1] = s end}
			inform._reload_if_changed = function(_, _, last) return last end
			inform._rrm_tick = function() return false end
			inform.build_json = function() return "{}" end
			inform.build_packet = function() return "pkt" end
			inform.parse_packet = function() return '{"_type":"noop"}' end
			inform.handle_response = function() return false end
			local saves = 0
			inform._state.save = function() saves = saves + 1 end
			local calls, links = {}, {}
			inform._guestportal = {set_selfrun = function(pass) calls[#calls + 1] = pass end}
			local link = {["phy0-ap1"] = true, ["phy1-ap1"] = true}
			inform._wlansched = setmetatable({
				set_bss = function(n, up)
					links[#links + 1] = (up and "up " or "down ") .. n
					link[n] = up
					return true
				end,
				is_up = function(n) return link[n] end,
			}, {__index = orig.ws})
			inform._guest_vaps = function() return {{ifname = "phy0-ap1"}, {ifname = "phy1-ap1"}} end
			inform._inform_fails, inform._guest_selfrun_on, inform._guest_built = 0, false, "phy0-ap1=x"
			local ok, err = pcall(function()
				local ctx = {interval = 10, backoff = 10}
				local st = {inform_url = "http://unifi:8080/inform", guest_portal = {v = 2, enabled = true, portal = true, chains = {}}}
				local function tick(up)
					inform.http_post = up and function() return "body" end
						or function() return nil, "connection refused" end
					inform._tick(st, nil, nil, ctx)
				end
				-- never told: pass
				tick(true); tick(false); tick(false)
				assert_eq(#calls, 0, "two failures: the portal holds")
				tick(false)
				assert_eq(calls[1], true, "the third: guests let through")
				tick(false)
				assert_eq(#calls, 1, "once")
				assert_eq(#links, 0, "pass leaves the WLANs up")
				tick(true)
				assert_eq(calls[2], false, "the first answer closes it again")
				tick(false); tick(false); tick(true); tick(false); tick(false)
				assert_eq(#calls, 2, "the count restarts at each answer")
				tick(true)

				st.guest_selfrun = "off"
				tick(false); tick(false)
				assert_eq(#links, 0, "off: nothing before the third failure")
				tick(false)
				assert_eq(table.concat(links, ", "), "down phy0-ap1, down phy1-ap1", "off: the guest WLANs go down")
				assert_eq(#calls, 2, "off never opens the portal")
				assert_eq(table.concat(st.guest_vaps_down, " "), "phy0-ap1 phy1-ap1", "kept for a restart")
				local saved = saves
				assert_true(saved > 0, "the ledger is saved")
				tick(false); tick(false)
				assert_eq(#links, 2, "once")
				-- a daemon restart while down: module state is fresh, the ledger is not
				inform._inform_fails, inform._guest_selfrun_on = 0, false
				tick(false)
				assert_eq(#links, 2, "still no controller after the restart: they stay down")
				tick(true)
				assert_eq(links[3] .. ", " .. links[4], "up phy0-ap1, up phy1-ap1", "the answer brings them back up")
				assert_nil(st.guest_vaps_down, "ledger cleared")
				assert_eq(#calls, 2, "and the portal was never opened")

				st.guest_selfrun = "pass"
				st.guest_portal = nil
				tick(false); tick(false); tick(false)
				assert_eq(#calls, 2, "no portal: nothing to open")
				tick(true)
				st.guest_portal = {v = 2, enabled = true, portal = false, chains = {}}
				tick(false); tick(false); tick(false)
				assert_eq(#calls, 2, "guest rules without the portal: nobody waits on a login, nothing to open")
				st.guest_selfrun = "off"
				tick(false)
				assert_eq(#links, 4, "nor are the guest WLANs taken down")
				st.guest_selfrun = "pass"
				st.guest_portal = nil
				tick(false)
				st.guest_portal = {v = 2, enabled = true, portal = true, chains = {}}
				inform._guest_built = nil
				tick(false)
				assert_eq(#calls, 2, "no tables yet: remembered, not applied")
				assert_true(inform._guest_selfrun_on, "for the next reconcile")
				local all = table.concat(logged)
				assert_true(all:find("letting guests through", 1, true) ~= nil, "said: pass")
				assert_true(all:find("guest WLANs down (phy0-ap1 phy1-ap1)", 1, true) ~= nil, "said: off")
				assert_true(all:find("guest WLANs back up", 1, true) ~= nil, "said: back up")
			end)
			io.stderr = orig.stderr
			inform.build_json, inform.build_packet, inform.http_post,
				inform.parse_packet, inform.handle_response,
				inform._reload_if_changed, inform._rrm_tick, inform._guestportal =
				orig.build_json, orig.build_packet, orig.http_post,
				orig.parse_packet, orig.handle_response, orig.reload, orig.rrm, orig.gp
			inform._guest_vaps, inform._state.save, inform._wlansched = orig.vaps, orig.save, orig.ws
			inform._inform_fails, inform._guest_selfrun_on, inform._guest_built = 0, false, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: the walled garden is resolved on the push and every ten minutes after",
		fn = function()
			local real, rt, save = inform._guestportal, inform._time, inform._state.save
			local orig_resolve = real._resolve
			local built, saved, passed = 0, 0, nil
			local answers = {["a.example"] = {"198.51.100.20"}}
			-- resolve_garden is the real one, so the resolver seam is replaced on
			-- the real module: that is what its closure reaches.
			real._resolve = function(n) return answers[n] or {} end
			inform._guestportal = {
				bridge_mac = function() return "02:00:00:00:00:aa" end,
				garden_ips = real.garden_ips, resolve_garden = real.resolve_garden,
				reconcile = function(_, _, _, _, garden)
					built = built + 1
					passed = garden
					return 1
				end,
				listen = function() return {close = function() end} end, PORT = 1,
				SPEC_VERSION = real.SPEC_VERSION,
			}
			inform._state.save = function() saved = saved + 1 end
			inform._ucihelper = {wlanconf_ifnames = function() return {} end}
			local now = 1000
			inform._time = function() return now end
			local ok, err = pcall(function()
				local st = sample_state({guest_token = "00", guest_portal = {v = 2, enabled = true, portal = true, chains = {},
					url = "http://192.0.2.2/", wg_allowed = {"a.example"}, wg_restricted = {}}})
				inform._guest_wg_next = 0
				assert_true(inform._guest_wg_resolve(st), "first resolve: an address appeared")
				assert_eq(table.concat(st.guest_wg_ips.allowed["a.example"], ","), "198.51.100.20",
					"kept in state, so a reboot rebuilds without waiting on DNS")
				assert_eq(saved, 1, "written once")
				inform._guest_enforce(st)
				assert_eq(table.concat(passed.allowed, ","), "198.51.100.20",
					"and handed to reconcile as addresses")
				built, saved = 0, 0
				assert_false(inform._guest_wg_resync(st), "not before the interval")
				assert_eq(built, 0, "no rebuild")
				answers["a.example"] = {"198.51.100.22"}
				now = now + inform.GUEST_WG_INTERVAL
				with_stderr(function()
					assert_true(inform._guest_wg_resync(st), "the record moved: re-resolved and rebuilt")
				end)
				assert_eq(built, 1, "rebuilt once")
				assert_eq(table.concat(passed.allowed, ","), "198.51.100.22", "with the new address")
				now = now + inform.GUEST_WG_INTERVAL
				assert_false(inform._guest_wg_resync(st), "an unchanged answer rebuilds nothing")
				assert_eq(built, 1, "still one rebuild")
				-- A garden that empties takes its addresses with it.
				st.guest_portal.wg_allowed = {}
				inform._guest_wg_next = 0
				assert_true(inform._guest_wg_resolve(st), "the garden emptied")
				assert_nil(st.guest_wg_ips, "and state no longer carries addresses")
				assert_false(inform._guest_wg_resync(st), "nothing to refresh")
				assert_false(inform._guest_wg_resync(sample_state()), "portal off: nothing to do")
				-- A portal with no garden at all: the fields are absent, not
				-- empty, which is the case the guard is measured in (it used
				-- to allocate an empty table per field per heartbeat to take
				-- a length of). Still nothing resolved and nothing rebuilt.
				built = 0
				inform._guest_wg_next = 0
				assert_false(inform._guest_wg_resync(sample_state({guest_token = "00",
					guest_portal = {v = 2, enabled = true, portal = true, chains = {}, url = "http://192.0.2.2/"}})),
					"no garden: no refresh")
				assert_eq(built, 0, "and no rebuild")
			end)
			inform._guestportal, inform._time, inform._state.save = real, rt, save
			real._resolve = orig_resolve
			inform._ucihelper = nil
			inform._guest_server, inform._guest_built, inform._guest_ctx = nil, nil, nil
			inform._guest_wg_next, inform._guest_wg_sig = 0, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a push does not re-ask DNS for a garden whose names did not move",
		fn = function()
			local real, rt, save = inform._guestportal, inform._time, inform._state.save
			local orig_resolve = real._resolve
			local asked = 0
			real._resolve = function() asked = asked + 1; return {"198.51.100.20"} end
			inform._guestportal = {
				garden_ips = real.garden_ips, resolve_garden = real.resolve_garden,
			}
			inform._state.save = function() end
			local now = 1000
			inform._time = function() return now end
			local ok, err = pcall(function()
				local spec = {enabled = true, url = "http://192.0.2.2/",
					wg_allowed = {"a.example"}, wg_restricted = {}}
				local st = sample_state({guest_token = "00", guest_portal = spec})
				inform._guest_wg_next, inform._guest_wg_sig = 0, nil
				inform._guest_wg_resolve(st)
				assert_eq(asked, 2, "the first push resolves: one name, asked twice")
				-- The controller repeats the whole garden on every push, and
				-- each name costs two blocking nslookups.
				inform._guest_wg_resolve(st)
				inform._guest_wg_resolve(st)
				assert_eq(asked, 2, "two more pushes with the same names ask nothing")
				spec.wg_allowed = {"a.example", "b.example"}
				inform._guest_wg_resolve(st)
				assert_eq(asked, 6, "a changed name list resolves both names")
				spec.wg_allowed = {"b.example", "a.example"}
				inform._guest_wg_resolve(st)
				assert_eq(asked, 10, "so does a reordering: that is the order they are asked in")
				now = now + inform.GUEST_WG_INTERVAL
				inform._guest_wg_resolve(st)
				assert_eq(asked, 14, "and the ten-minute window reopens it")
			end)
			inform._guestportal, inform._time, inform._state.save = real, rt, save
			real._resolve = orig_resolve
			inform._guest_wg_next, inform._guest_wg_sig = 0, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a garden pass that runs out of time is retried in two minutes",
		fn = function()
			local real, rt, save = inform._guestportal, inform._time, inform._state.save
			local orig_resolve, orig_now = real._resolve, real._now
			local clock, asked = 0, 0
			real._now = function() return clock end
			real._resolve = function()
				asked = asked + 1
				clock = clock + 5
				return {"198.51.100.20"}
			end
			inform._guestportal = {
				garden_ips = real.garden_ips, resolve_garden = real.resolve_garden,
			}
			inform._state.save = function() end
			local now = 1000
			inform._time = function() return now end
			local ok, err = pcall(function()
				local st = sample_state({guest_token = "00", guest_portal = {v = 2, enabled = true, portal = true, chains = {},
					url = "http://192.0.2.2/", wg_allowed = {"a.example", "b.example"},
					wg_restricted = {}}})
				inform._guest_wg_next, inform._guest_wg_sig = 0, nil
				with_stderr(function() inform._guest_wg_resolve(st) end)
				assert_eq(asked, 1, "the budget is spent inside the first name")
				assert_eq(inform._guest_wg_next, now + inform.GUEST_WG_RETRY,
					"so the heartbeat comes back in two minutes, not ten")
				asked, clock = 0, 0
				inform._guest_wg_resolve(st)
				assert_eq(asked, 0, "a push inside the retry window asks nothing")
				now = now + inform.GUEST_WG_RETRY
				with_stderr(function() inform._guest_wg_resolve(st) end)
				assert_true(asked > 0, "the retry window reopens it")
			end)
			inform._guestportal, inform._time, inform._state.save = real, rt, save
			real._resolve, real._now = orig_resolve, orig_now
			inform._guest_wg_next, inform._guest_wg_sig = 0, nil
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: selfrun's return leaves a WLAN its blackout schedule holds down",
		fn = function()
			local orig = {ws = inform._wlansched, save = inform._state.save}
			local ups = {}
			inform._wlansched = setmetatable({
				set_bss = function(n, up) if up then ups[#ups + 1] = n end return true end,
				is_up = function() return false end,
			}, {__index = orig.ws})
			inform._state.save = function() end
			inform._inform_fails, inform._guest_selfrun_on = 0, false
			local ok, err = pcall(function()
				local st = {guest_portal = {v = 2, enabled = true, portal = true, chains = {}}, guest_selfrun = "off",
					guest_vaps_down = {"phy0-ap1", "phy1-ap1"}, sched_vaps_down = {"phy1-ap1"}}
				with_stderr(function() inform._guest_selfrun(st, true) end)
				assert_eq(table.concat(ups, " "), "phy0-ap1", "only the one the schedule does not hold")
				assert_nil(st.guest_vaps_down, "selfrun's ledger cleared")
				assert_eq(table.concat(st.sched_vaps_down, " "), "phy1-ap1", "the schedule's kept")
			end)
			inform._wlansched, inform._state.save = orig.ws, orig.save
			inform._inform_fails, inform._guest_selfrun_on = 0, false
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: selfrun's return retries a guest WLAN whose beacon did not restart",
		fn = function()
			local orig = {ws = inform._wlansched, save = inform._state.save}
			local link = {["phy0-ap1"] = false, ["phy1-ap1"] = false, ["phy0-ap2"] = true}
			local beacon_ok, tried = {["phy0-ap1"] = true, ["phy1-ap1"] = false}, {}
			inform._wlansched = setmetatable({
				set_bss = function(n, up)
					tried[#tried + 1] = n
					if up and beacon_ok[n] then link[n] = true return true end
					return false
				end,
				is_up = function(n) return link[n] end,
			}, {__index = orig.ws})
			local saves = 0
			inform._state.save = function() saves = saves + 1 end
			inform._inform_fails, inform._guest_selfrun_on = 0, false
			local ok, err = pcall(function()
				local st = {guest_portal = {v = 2, enabled = true, portal = true, chains = {}}, guest_selfrun = "off",
					guest_vaps_down = {"phy0-ap1", "phy1-ap1", "phy0-ap2", "gone0"}}
				local log = with_stderr(function() assert_true(inform._guest_selfrun(st, true), "changed") end)
				assert_eq(table.concat(tried, " "), "phy0-ap1 phy1-ap1", "only the ones still down")
				assert_eq(table.concat(st.guest_vaps_down, " "), "phy1-ap1", "the failure stays in the ledger")
				assert_eq(saves, 1, "saved")
				assert_true(log:find("back up (phy0-ap1)", 1, true) ~= nil, "said what came up")
				assert_true(log:find("on the air (phy1-ap1)", 1, true) ~= nil, "said what did not")
				tried = {}
				log = with_stderr(function() inform._guest_selfrun(st, true) end)
				assert_eq(table.concat(tried, " "), "phy1-ap1", "retried")
				assert_nil(log:find("on the air", 1, true), "said once, not on every retry")
				tried, beacon_ok["phy1-ap1"] = {}, true
				with_stderr(function() inform._guest_selfrun(st, true) end)
				assert_eq(table.concat(tried, " "), "phy1-ap1", "the next answer retries it")
				assert_nil(st.guest_vaps_down, "then the ledger is gone")
				tried = {}
				with_stderr(function() inform._guest_selfrun(st, true) end)
				assert_eq(#tried, 0, "and nothing more is done")
			end)
			inform._wlansched, inform._state.save = orig.ws, orig.save
			inform._inform_fails, inform._guest_selfrun_on = 0, false
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: a reboot saves state and the ledger first, and a failed reboot does not exit",
		fn = function()
			local o_reboot, o_exit, o_save, o_flush = inform._reboot, inform._exit,
				inform._state.save, inform._unhandled.flush
			local order, exited, rc = {}, nil, 1
			inform._reboot = function() order[#order + 1] = "reboot"; return rc end
			inform._exit = function(c) exited = c end
			inform._state.save = function() order[#order + 1] = "save" end
			inform._unhandled.flush = function(force) order[#order + 1] = "flush:" .. tostring(force) end
			-- Never the real thing, whatever the code under test calls.
			local o_osx, o_ose = os.execute, os.exit
			os.execute = function(c) order[#order + 1] = "os:" .. tostring(c); return 1 end
			os.exit = function() error("os.exit called") end
			local res, out, order1
			local ok, err = pcall(function()
				out = with_stderr(function()
					res = inform.handle_response('{"_type":"reboot"}', sample_state())
				end)
				order1 = table.concat(order, ",")
				rc, order = 0, {}
				with_stderr(function() inform.handle_response('{"_type":"reboot"}', sample_state()) end)
			end)
			os.execute, os.exit = o_osx, o_ose
			inform._reboot, inform._exit, inform._state.save, inform._unhandled.flush =
				o_reboot, o_exit, o_save, o_flush
			if not ok then error(err, 0) end
			assert_eq(order1, "save,flush:true,reboot", "state and ledger written before the reboot")
			assert_false(res, "a failed reboot carries on")
			assert_contains(out, "reboot failed", "and says so")
			assert_eq(exited, 0, "an accepted reboot exits")
		end
	},
	{
		name = "inform: block-sta in upper case is lifted by unblock-sta in lower case",
		fn = function()
			local st = sample_state({blocked_stas = {}})
			local o_fw = inform._firewall
			inform._firewall = { reconcile = function() end, deauth = function() end,
				hostapd_sockets = function() return "" end, deny_sync = function() return true end }
			inform.handle_response('{"_type":"cmd","cmd":"block-sta","mac":"00:00:5E:00:53:0A"}', st)
			assert_eq(table.concat(st.blocked_stas, ","), "00:00:5e:00:53:0a", "stored lower case")
			inform.handle_response('{"_type":"cmd","cmd":"block-sta","mac":"00:00:5e:00:53:0a"}', st)
			assert_eq(#st.blocked_stas, 1, "same MAC in the other case is not added twice")
			inform.handle_response('{"_type":"cmd","cmd":"unblock-sta","mac":"00:00:5e:00:53:0a"}', st)
			inform._firewall = o_fw
			inform._deny_pending = false
			assert_eq(#st.blocked_stas, 0, "the unblock lifts it")
		end
	},
	{
		name = "inform packet: forgetting the controller lifts its client blocks, rate limits and SSID holds",
		fn = function()
			local real_fw, real_sh = inform._firewall, inform._shaper
			local blocked, shaped = "untouched", "untouched"
			inform._firewall = {reconcile = function(l) blocked = l end}
			inform._shaper = {sync = function(d) shaped = d end}
			inform._guest_selfrun_on = true
			inform._inform_fails = 99
			local ok, err = pcall(inform._forget_controller,
				{blocked_stas = {"00:00:5e:00:53:01"}, sta_rates = {}}, {})
			inform._firewall, inform._shaper = real_fw, real_sh
			local selfrun = inform._guest_selfrun_on
			inform._guest_selfrun_on, inform._inform_fails = false, 0
			if not ok then error(err, 0) end
			assert_eq(type(blocked), "table", "the blocklist rebuilt")
			assert_nil(next(blocked), "and empty")
			assert_eq(type(shaped), "table", "tc synced")
			assert_nil(next(shaped), "to nothing")
			assert_false(selfrun, "guest selfrun hold released")
		end
	},
	{
		-- A static-IP push from any test must never reach the host's network.
		name = "test hygiene: netconfig never runs a real command in this file",
		fn = function()
			assert_true(inform._netconfig._exec ~= os.execute, "netconfig._exec is stubbed")
			local ran = {}
			local orig_exec = os.execute
			os.execute = function(cmd) ran[#ran + 1] = cmd; return 0 end
			local ok, err = pcall(inform.handle_response,
				'{"_type":"setparam","system_cfg":"netconf.1.ip=198.51.100.2\\n"}',
				sample_state(), {net = {lan_cpueth = "eth0"}})
			os.execute = orig_exec
			if not ok then error(err, 0) end
			for _, c in ipairs(ran) do
				assert_nil(c:find("ip addr", 1, true), "no ip addr on the host: " .. c)
				assert_nil(c:find("ip route", 1, true), "no ip route on the host: " .. c)
			end
		end
	},
	{
		name = "inform: a management address change arms a rollback; the next reply confirms it",
		fn = function()
			local o_snap = inform._netconfig.snapshot
			local ok, err = pcall(with_tick_env, function()
				local snap = {addrs = {"192.0.2.10/24"}, gw = "192.0.2.1", dns = {}}
				inform._netconfig.snapshot = function(iface)
					assert_eq(iface, "eth0", "snapshot of the management port")
					return snap
				end
				inform._time = function() return 5000 end
				-- The DHCP revert re-reads the port through announce.
				inform._announce.get_mac = function() return {2, 0, 0, 0, 0, 1} end
				local st, cfg = sample_state(), {net = {lan_cpueth = "eth0"}}
				inform._state.save(st)  -- no record left on disk by an earlier test
				local push = '{"_type":"setparam","system_cfg":"netconf.1.ip=198.51.100.50\\n'
					.. 'netconf.1.netmask=255.255.255.0\\nroute.1.gateway=198.51.100.1\\n"}'
				-- The record is on disk before the first command of the change.
				local o_exec, on_disk = inform._netconfig._exec, nil
				inform._netconfig._exec = function()
					if on_disk == nil then on_disk = inform._state.load().ip_rollback ~= nil end
					return true
				end
				inform.handle_response(push, st, cfg)
				inform._netconfig._exec = o_exec
				assert_eq(on_disk, true, "saved before the change")
				local rb = st.ip_rollback
				assert_true(type(rb) == "table", "armed")
				assert_eq(rb.snap, snap, "with what was on the port")
				assert_eq(rb.mode, nil, "and the old mode (never pushed)")
				assert_eq(rb.at, 5000, "and when")
				assert_eq(inform._state.load().ip_rollback.snap.addrs[1], "192.0.2.10/24",
					"saved before the change, so a reboot keeps it")
				-- The same push again (steady state) does not re-arm.
				st.ip_rollback = nil
				inform.handle_response(push, st, cfg)
				assert_eq(st.ip_rollback, nil, "unchanged push: no arm")
				-- A new gateway is a change.
				inform.handle_response(push:gsub("198%.51%.100%.1\\n", "198.51.100.2\\n"), st, cfg)
				assert_eq(st.ip_rollback.ip, "198.51.100.50", "old static recorded")
				assert_eq(st.ip_rollback.mode, "static", "old mode recorded")
				-- Back to DHCP from our static is a change; DHCP on DHCP is not.
				st.ip_rollback = nil
				local dhcp = '{"_type":"setparam","system_cfg":"netconf.1.ip=198.51.100.50\\n'
					.. 'dhcpc.1.status=enabled\\n"}'
				inform.handle_response(dhcp, st, cfg)
				assert_eq(st.ip_rollback.mode, "static", "dhcp revert armed")
				st.ip_rollback = nil
				inform.handle_response(dhcp, st, cfg)
				assert_eq(st.ip_rollback, nil, "dhcp on dhcp: no arm")
				-- Any reply from the controller confirms, an HTTP error too.
				st.ip_rollback = {at = 5000, snap = snap}
				inform._http_post = function() return response('{"_type":"noop"}', st) end
				with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				assert_eq(st.ip_rollback, nil, "confirmed by a reply")
				assert_eq(inform._state.load().ip_rollback, nil, "and saved")
				st.ip_rollback = {at = 5000, snap = snap}
				inform._http_post = function() return nil, "HTTP 404" end
				with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				assert_eq(st.ip_rollback, nil, "an HTTP error is a reply too")
				st.ip_rollback = {at = 5000, snap = snap}
				inform._http_post = function() return nil, "HTTP nil" end
				with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				assert_eq(st.ip_rollback.fails, 1, "an empty answer is not a reply")
				-- The reply that carries the change does not confirm it.
				st = sample_state()
				inform._http_post = function() return response(push, st) end
				with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				assert_eq(st.static_ip, "198.51.100.50", "push applied by the tick")
				assert_true(type(st.ip_rollback) == "table", "still waiting for the next reply")
				-- A restart starts the window again.
				st.ip_rollback.fails, st.ip_rollback.at = 2, 1
				inform._time = function() return 7000 end
				inform._ip_rollback_boot(st)
				assert_eq(st.ip_rollback.fails, 0, "boot resets the count")
				assert_eq(st.ip_rollback.at, 7000, "and the clock")
			end)
			inform._netconfig.snapshot = o_snap
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: no reply 3 times and 90 s after an address change puts the old one back",
		fn = function()
			local o_restore = inform._netconfig.restore
			local ok, err = pcall(with_tick_env, function()
				local restored
				inform._netconfig.restore = function(iface, s) restored = {iface, s} return true end
				local now = 1000
				inform._time = function() return now end
				local snap = {addrs = {"192.0.2.10/24"}, gw = "192.0.2.1", dns = {"192.0.2.53"}}
				local cfg = {net = {lan_cpueth = "eth0"}}
				local st = sample_state({ip_mode = "static", static_ip = "198.51.100.50",
					static_netmask = "255.255.255.0", static_gateway = "198.51.100.1",
					ip_rollback = {mode = "static", ip = "192.0.2.10", mask = "255.255.255.0",
						gw = "192.0.2.1", dns = {"192.0.2.53"}, at = 990, snap = snap}})
				inform._http_post = function() return nil, "connection refused" end
				for _ = 1, 3 do
					now = now + 10
					with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				end
				assert_eq(restored, nil, "3 failures inside 90 s: not yet")
				now = 1080
				local out = with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				assert_true(restored ~= nil, "rolled back")
				assert_eq(restored[1], "eth0", "on the management port")
				assert_eq(restored[2], snap, "to what was there")
				assert_eq(st.ip_rollback, nil, "record spent")
				assert_eq(st.ip_mode, "static", "old mode back")
				assert_eq(st.static_ip, "192.0.2.10", "old address back")
				assert_eq(st.static_gateway, "192.0.2.1", "old gateway back")
				assert_eq(st.static_dns[1], "192.0.2.53", "old DNS back")
				assert_eq(st.ip, "192.0.2.10", "reported address follows")
				assert_contains(out, "old management address put back", "logged")
				local saved = inform._state.load()
				assert_eq(saved.static_ip, "192.0.2.10", "saved, so a reboot reapplies the old one")
				assert_eq(saved.ip_rollback, nil, "record gone from disk")
				-- Clock went back (reboot, no RTC): failures alone decide.
				restored = nil
				st.ip_rollback = {mode = nil, at = 999999, snap = snap}
				st.ip_mode, st.static_ip = "static", "198.51.100.50"
				for _ = 1, 3 do
					with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				end
				assert_true(restored ~= nil, "rolled back after a clock jump")
				assert_eq(st.ip_mode, nil, "never-pushed mode back")
				assert_eq(st.static_ip, nil, "no static address left")
				-- A malformed record is dropped, not acted on.
				restored = nil
				st.ip_rollback = {at = 0, snap = "x"}
				for _ = 1, 3 do
					with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				end
				assert_eq(restored, nil, "malformed: no restore")
				assert_eq(st.ip_rollback, nil, "and dropped")
				-- restore refuses the snapshot: the port is untouched, so is st.
				inform._netconfig.restore = function() return false end
				st.ip_rollback = {mode = "dhcp", at = 0, snap = {addrs = {"bad"}}}
				st.ip_mode, st.static_ip = "static", "198.51.100.50"
				local out2 = ""
				for _ = 1, 3 do
					out2 = out2 .. with_stderr(function() inform._tick(st, cfg, nil, fresh_ctx()) end)
				end
				assert_contains(out2, "record unusable", "logged")
				assert_eq(st.ip_rollback, nil, "record dropped")
				assert_eq(st.static_ip, "198.51.100.50", "st still matches the port")
			end)
			inform._netconfig.restore = o_restore
			if not ok then error(err, 0) end
		end
	},
	{
		-- netconfig writes the UCI interface lan_name.
		name = "inform packet: IP Settings pass lan_name to netconfig",
		fn = function()
			local nc = inform._netconfig
			local o = {nc.snapshot, nc.apply_static, nc.apply_dhcp, nc.restore}
			local ok, err = pcall(with_tick_env, function()
				local got = {}
				nc.snapshot = function(...) got.snapshot = {...} return {addrs = {}, dns = {}} end
				nc.apply_static = function(...) got.static = {...} return true end
				nc.apply_dhcp = function(...) got.dhcp = {...} return true end
				nc.restore = function(...) got.restore = {...} return true end
				inform._time = function() return 1000 end
				inform._announce.get_mac = function() return {2, 0, 0, 0, 0, 1} end
				local cfg = {net = {lan_cpueth = "eth0", lan_name = "lan"}}
				local st = sample_state()
				inform.handle_response('{"_type":"setparam","system_cfg":"netconf.1.ip=198.51.100.50\\n'
					.. 'netconf.1.netmask=255.255.255.0\\n"}', st, cfg)
				assert_eq(got.snapshot[1], "eth0", "snapshot: port")
				assert_eq(got.snapshot[2], "lan", "snapshot: uci interface")
				assert_eq(got.static[6], "lan", "apply_static: uci interface")
				inform.handle_response('{"_type":"setparam","system_cfg":"netconf.1.ip=198.51.100.50\\n'
					.. 'dhcpc.1.status=enabled\\n"}', st, cfg)
				assert_eq(got.dhcp[1], "eth0", "apply_dhcp: port")
				assert_eq(got.dhcp[2], "lan", "apply_dhcp: uci interface")
				got.static = nil
				inform._reapply_static_ip(sample_state({ip_mode = "static",
					static_ip = "198.51.100.50"}), cfg)
				assert_eq(got.static[6], "lan", "reapply: uci interface")
				st.ip_rollback = {at = 0, snap = {addrs = {}}}
				for _ = 1, 3 do
					with_stderr(function() inform._ip_rollback_check(st, cfg, false) end)
				end
				assert_eq(got.restore[1], "eth0", "restore: port")
				assert_eq(got.restore[3], "lan", "restore: uci interface")
			end)
			nc.snapshot, nc.apply_static, nc.apply_dhcp, nc.restore = o[1], o[2], o[3], o[4]
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a static IP netconfig could not apply is not recorded",
		fn = function()
			local nc = inform._netconfig
			local o = {nc.snapshot, nc.apply_static}
			local ok, err = pcall(with_tick_env, function()
				nc.snapshot = function() return {addrs = {}, dns = {}} end
				-- e.g. the UCI commit failed (overlay full): nothing changed
				nc.apply_static = function() return false end
				inform._time = function() return 1000 end
				inform._announce.get_mac = function() return {2, 0, 0, 0, 0, 1} end
				local st = sample_state({ip_mode = "dhcp", ip = "192.0.2.10"})
				with_stderr(function()
					inform.handle_response('{"_type":"setparam","system_cfg":"netconf.1.ip=198.51.100.50\n'
						.. 'netconf.1.netmask=255.255.255.0\nresolv.nameserver.1.ip=198.51.100.1\n"}',
						st, {net = {lan_cpueth = "eth0", lan_name = "lan"}})
				end)
				assert_eq(st.ip_mode, "dhcp", "ip_mode")
				assert_eq(st.static_ip, nil, "static_ip")
				assert_eq(st.static_dns, nil, "static_dns")
				assert_eq(st.ip, "192.0.2.10", "ip")
			end)
			nc.snapshot, nc.apply_static = o[1], o[2]
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform packet: a native zlib result over HTTP_MAX_RESPONSE is refused, not parsed",
		fn = function()
			-- A host with a Lua zlib binding decompresses natively; that output
			-- gets the same bound as the pure-Lua inflater's, and an oversized
			-- one raises rather than falling back to inflate the bomb again.
			local o_zlib = package.loaded.zlib
			local out = string.rep("x", 2000)
			package.loaded.zlib = { decompress = function() return out end }
			local ok, err = pcall(function()
				local fresh = dofile("openuf/inform.lua")
				fresh._crypto = inform._crypto
				fresh.HTTP_MAX_RESPONSE = 1999
				local st = sample_state()
				local ct = crypto.aes_cbc_encrypt(st.authkey, FIXED_IV, "anything")
				local function u32(n)
					return string.char(math.floor(n/16777216)%256, math.floor(n/65536)%256,
						math.floor(n/256)%256, n%256)
				end
				local pkt = MAGIC .. u32(1) .. "\170\187\204\221\238\255"
					.. string.char(0, 3) .. FIXED_IV .. u32(1) .. u32(#ct) .. ct
				local ok1, err1 = pcall(fresh.parse_packet, pkt, st)
				fresh.HTTP_MAX_RESPONSE = 2000
				return { ok1, err1, fresh.parse_packet(pkt, st) }
			end)
			package.loaded.zlib = o_zlib
			if not ok then error(err, 0) end
			assert_false(err[1], "one byte over the bound raises")
			assert_true(tostring(err[2]):find("over 1999 bytes", 1, true) ~= nil, "and says why")
			assert_eq(err[3], out, "at the bound the payload is kept")
		end
	},
	{
		name = "inform packet: a setparam inform_url that is not http(s) is refused and logged",
		fn = function()
			-- Taken, it would end the inform loop for good: the working URL is
			-- gone and nothing can post to the new one.
			local st = sample_state()
			local orig_url = st.inform_url
			for _, bad in ipairs({"ftp://192.0.2.4/inform", "192.0.2.4:8080/inform",
			                      "http://", "stun://192.0.2.4:3478/"}) do
				local out = with_stderr(function()
					inform.handle_response('{"_type":"setparam","mgmt_cfg":"inform_url='
						.. bad .. '\\n"}', st)
				end)
				assert_eq(st.inform_url, orig_url, bad .. " leaves the URL alone")
				assert_true(out:find("is not an http(s) URL", 1, true) ~= nil, bad .. " is logged")
			end
			inform.handle_response('{"_type":"setparam","mgmt_cfg":"inform_url=https://192.0.2.4:8443/inform\\n"}', st)
			assert_eq(st.inform_url, "https://192.0.2.4:8443/inform", "https is taken")
		end
	},
	{
		name = "inform packet: a revert to DHCP netconfig could not apply keeps the static record",
		fn = function()
			local nc = inform._netconfig
			local o = {nc.snapshot, nc.apply_dhcp}
			local ok, err = pcall(with_tick_env, function()
				nc.snapshot = function() return {addrs = {}, dns = {}} end
				-- e.g. the UCI commit failed (overlay full): UCI still says static
				nc.apply_dhcp = function() return false end
				inform._time = function() return 1000 end
				inform._announce.get_mac = function() return {2, 0, 0, 0, 0, 1} end
				local st = sample_state({ip_mode = "static", ip = "198.51.100.50",
					static_ip = "198.51.100.50", static_netmask = "255.255.255.0",
					static_gateway = "198.51.100.1"})
				local out = with_stderr(function()
					inform.handle_response('{"_type":"setparam","system_cfg":"netconf.1.ip=0.0.0.0\n'
						.. 'dhcpc.1.status=enabled\ndhcpc.1.devname=br0\n"}',
						st, {net = {lan_cpueth = "eth0", lan_name = "lan"}})
				end)
				assert_eq(st.ip_mode, "static", "ip_mode")
				assert_eq(st.static_ip, "198.51.100.50", "static_ip")
				assert_true(tostring(out):find("revert to DHCP not applied", 1, true) ~= nil, "logged")
			end)
			nc.snapshot, nc.apply_dhcp = o[1], o[2]
			if not ok then error(err, 0) end
		end
	},
	{
		-- U6-LR 6.7.54 unifi_util_funcs.sh sanitize_cfg, run on every config
		-- before ubntbox reads it: `echo ${HOST} | sed 's/[^a-zA-Z0-9_. -]//g'`,
		-- blank -> UBNT.
		name = "net push: resolv.host.1.name is cleaned as the firmware cleans it",
		fn = function()
			local function name(v)
				return inform._parse_net_system_cfg("resolv.host.1.name=" .. v).device_name
			end
			assert_eq(name("Living Room_AP-2.1"), "Living Room_AP-2.1", "allowed characters kept")
			assert_eq(name("Caf\195\169 #1"), "Caf 1", "anything else dropped, byte by byte")
			assert_eq(name("  a \t  b  "), "a b", "whitespace runs collapse and the ends are trimmed")
			assert_eq(name("a ! b"), "a  b", "collapsed before the strip, as echo runs first")
			assert_eq(name("a\rb"), "ab", "only IFS whitespace splits; a CR is stripped")
			assert_eq(name("!!!"), "UBNT", "nothing left: the firmware's default")
			assert_eq(name(""), "UBNT", "present but blank: the default too")
			assert_nil(inform._parse_net_system_cfg("wireless.1.ssid=x").device_name,
				"absent: no name")
		end
	},
	{
		name = "inform packet: guest rules are enforced portal or not; the answer runs only with the portal",
		fn = function()
			local real = inform._guestportal
			local calls = {reconcile = {}, listen = 0, closed = 0}
			inform._guestportal = {
				parse = real.parse, is_guest_rule = real.is_guest_rule, PORT = real.PORT,
				SPEC_VERSION = real.SPEC_VERSION,
				garden_ips = real.garden_ips, resolve_garden = real.resolve_garden,
				bridge_mac = function(ifname) return ifname == "phy0-ap1" and "02:00:00:00:00:aa" or nil end,
				reconcile = function(spec, vaps, macs, selfrun)
					calls.reconcile[#calls.reconcile + 1] = {spec = spec, vaps = vaps, macs = macs,
						selfrun = selfrun}
					return 1
				end,
				listen = function()
					calls.listen = calls.listen + 1
					return {close = function() calls.closed = calls.closed + 1 end}
				end,
			}
			local asked_ids
			inform._ucihelper = {wlanconf_ifnames = function(ids)
				asked_ids = ids
				return {{ifname = "phy0-ap1", ssid = "g"}, {ifname = "phy1-ap1", ssid = "g"}}
			end}
			local save = inform._state.save
			inform._state.save = function() end
			-- The controller's two shapes, cut down: with the portal on GUESTIN
			-- drops by default and REDIRECT_HTTP exists; with it off neither.
			-- "none": no guest WLAN, so no guest rules at all.
			local function push(st, portal)
				local sys = "aaa.1.id=w1\nwireless.1.ssid=g\nwireless.1.parent=wifi0\n"
					.. "wireless.1.is_guest=" .. (portal == "none" and "false" or "true") .. "\n"
					.. "redirector.status=" .. (portal == "enabled" and "enabled" or "disabled") .. "\n"
				if portal == "enabled" then
					sys = sys .. "redirector.url=http://192.0.2.2:8880/guest/s/default/\n"
						.. "ebtables.5.cmd=-t nat -N GUESTIN -P DROP\n"
						.. "ebtables.6.cmd=-t nat -N REDIRECT_HTTP\n"
				elseif portal == "disabled" then
					sys = sys .. "ebtables.5.cmd=-t nat -N GUESTIN -P ACCEPT\n"
				end
				if portal ~= "none" then
					sys = sys .. "ebtables.7.cmd=-t nat -A PREROUTING --in-interface ath0 -j GUESTIN\n"
						.. "ebtables.8.cmd=-t nat -A GUESTIN -p 0x86dd -j DROP\n"
				end
				inform.handle_response(cjson.encode({_type = "setparam", system_cfg = sys}),
					st, {net = {lan_cpueth = "eth0"}})
			end
			local ok, err = pcall(function()
				local st = sample_state({guest_authorized = {["de:ad:be:ef:00:02"] = 1}})
				push(st, "enabled")
				assert_true(st.guest_portal and st.guest_portal.enabled, "the guest rules kept")
				assert_true(st.guest_portal.portal, "with the portal on")
				assert_eq(table.concat(st.guest_portal.wlans, ","), "w1", "and the WLANs they hold")
				assert_eq(st.guest_portal.unknown, nil, "the report is not persisted")
				assert_true(type(st.guest_token) == "string" and st.guest_token:match("^%x+$") ~= nil
					and #st.guest_token == 32, "a guest_token to report")
				assert_true(asked_ids.w1, "the guest WLAN's netdevs were asked for")
				local r = calls.reconcile[1]
				assert_eq(#r.vaps, 2, "both guest netdevs")
				assert_eq(r.vaps[1].bridge_mac, "02:00:00:00:00:aa", "with their bridge MAC")
				assert_eq(table.concat(r.macs, ","), "de:ad:be:ef:00:02", "and the ledger")
				assert_false(r.selfrun, "the controller is there: no selfrun")
				inform._guest_selfrun_on = true
				inform._guest_enforce(st)
				inform._guest_selfrun_on = false
				assert_true(calls.reconcile[2].selfrun, "a rebuild while in selfrun keeps guests let through")
				table.remove(calls.reconcile, 2)
				assert_eq(calls.listen, 1, "listening")
				assert_eq(inform._guest_ctx.url, "http://192.0.2.2:8880/guest/s/default/", "the answer's target")
				local token = st.guest_token
				push(st, "enabled")
				assert_eq(calls.listen, 1, "a second push does not listen again")
				assert_eq(st.guest_token, token, "nor change the token")
				push(st, "disabled")
				assert_true(st.guest_portal and st.guest_portal.enabled, "portal off: the restrictions stay")
				assert_false(st.guest_portal.portal, "without the portal")
				local off = calls.reconcile[3].spec
				assert_true(off and off.enabled, "and are rebuilt")
				assert_eq(off.chains[1].policy, "accept", "from this push's rules")
				assert_true(asked_ids.w1, "on the guest WLAN, whose stations need no authorization now")
				assert_eq(st.guest_wlans.w1, nil, "(st.guest_wlans is the portal's)")
				assert_eq(calls.closed, 1, "listener closed")
				assert_eq(inform._guest_server, nil, "and forgotten")
				assert_eq(inform._guest_ctx, nil, "no answer to give")
				assert_not_nil(inform._guest_built, "the rules are built")
				push(st, "none")
				assert_eq(st.guest_portal, nil, "no guest WLAN: nothing")
				assert_eq(calls.reconcile[4].spec, nil, "tables torn down")
				assert_eq(inform._guest_built, nil, "nothing built")
				-- What an older openUF stored: the facts, no rules.
				local old = sample_state({adopted = true, cfgversion = "a1b2",
					guest_portal = {enabled = true, url = "http://192.0.2.2:8880/guest/s/default/"}})
				local err = with_stderr(function()
					assert_eq(inform._guest_enforce(old), 0, "nothing built from it")
				end)
				assert_eq(#calls.reconcile, 4, "and the kernel's rules left as they are")
				assert_eq(old.cfgversion, "", "the controller asked to push again")
				assert_true(err:find("push again", 1, true) ~= nil, "said")
			end)
			inform._guestportal, inform._ucihelper, inform._state.save = real, nil, save
			inform._guest_server, inform._guest_built, inform._guest_ctx = nil, nil, nil
			if not ok then error(err, 0) end
		end
	},
}
