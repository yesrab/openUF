-- Tests for openuf/state.lua (state persistence).
-- Run from project root: lua tests/run_tests.lua

local state = dofile("openuf/state.lua")
local TMP = "/tmp/openuf_test_state.json"
local DEFKEY = state.DEFAULT_KEY

-- Helper: redirect state file to temp path for isolation
local function with_tmp(fn)
	state._state_file = TMP
	os.remove(TMP)
	local ok, err = pcall(fn)
	os.remove(TMP)
	state._state_file = "/etc/openuf/state.json"  -- restore
	if not ok then error(err, 2) end
end

return {
	{
		name = "state: load from missing file returns defaults",
		fn = function()
			with_tmp(function()
				local st = state.load()
				assert_eq(st.authkey,    DEFKEY,                      "authkey default")
				assert_eq(st.adopted,    false,                       "adopted default")
				assert_eq(st.cfgversion, "",                          "cfgversion default")
				assert_eq(st.inform_url, "http://unifi:8080/inform",  "inform_url default")
			end)
		end
	},
	{
		name = "state: save + load round-trip preserves all fields",
		fn = function()
			with_tmp(function()
				local saved = {
					authkey    = "aabbccddeeff00112233445566778899",
					adopted    = true,
					cfgversion = "abc123",
					inform_url = "http://10.0.0.1:8080/inform",
				}
				state.save(saved)
				local loaded = state.load()
				assert_eq(loaded.authkey,    saved.authkey,    "authkey round-trip")
				assert_eq(loaded.adopted,    saved.adopted,    "adopted round-trip")
				assert_eq(loaded.cfgversion, saved.cfgversion, "cfgversion round-trip")
				assert_eq(loaded.inform_url, saved.inform_url, "inform_url round-trip")
			end)
		end
	},
	{
		name = "state: load resets authkey to default when adopted=false",
		fn = function()
			with_tmp(function()
				-- Save a state that claims not-adopted but has a custom key
				state.save({
					authkey    = "deadbeefdeadbeefdeadbeefdeadbeef",
					adopted    = false,
					cfgversion = "",
					inform_url = "http://unifi:8080/inform",
				})
				local loaded = state.load()
				assert_eq(loaded.authkey, DEFKEY, "authkey reset to default when not adopted")
				assert_eq(loaded.adopted, false,  "adopted still false")
			end)
		end
	},
	{
		name = "state: load preserves custom authkey when adopted=true",
		fn = function()
			with_tmp(function()
				local custom = "aabbccddeeff00112233445566778899"
				state.save({
					authkey    = custom,
					adopted    = true,
					cfgversion = "v1",
					inform_url = "http://unifi:8080/inform",
				})
				local loaded = state.load()
				assert_eq(loaded.authkey, custom, "custom authkey preserved when adopted")
				assert_eq(loaded.adopted, true,   "adopted preserved")
			end)
		end
	},
	{
		name = "state: load refuses an authkey that is not 32 hex digits, and says so",
		fn = function()
			with_tmp(function()
				for _, bad in ipairs({"aabbcc", "zzbbccddeeff00112233445566778899",
				                      "aabbccddeeff00112233445566778899aa"}) do
					state.save({authkey = bad, adopted = true, cfgversion = "v1",
						inform_url = "http://unifi:8080/inform"})
					local real, buf = io.stderr, {}
					io.stderr = {write = function(_, s) buf[#buf + 1] = s end}
					local ok, loaded = pcall(state.load)
					io.stderr = real
					assert_true(ok, tostring(loaded))
					assert_eq(loaded.authkey, state.DEFAULT_KEY, "default key instead of " .. bad)
					assert_true(table.concat(buf):find("not 32 hex", 1, true) ~= nil, "logged for " .. bad)
				end
			end)
		end
	},
	{
		name = "state: reset sets adopted=false and clears authkey",
		fn = function()
			with_tmp(function()
				-- First save a custom adopted state
				state.save({
					authkey = "aabbccddeeff00112233445566778899",
					adopted = true,
					cfgversion = "v5",
					inform_url = "http://controller/inform",
				})
				-- Now reset
				local st = state.reset()
				assert_eq(st.authkey,    DEFKEY,                     "authkey reset")
				assert_eq(st.adopted,    false,                      "adopted reset")
				assert_eq(st.cfgversion, "",                         "cfgversion reset")
				assert_eq(st.inform_url, "http://unifi:8080/inform", "inform_url reset")
				-- Verify the file was also written
				local loaded = state.load()
				assert_eq(loaded.authkey, DEFKEY, "persisted authkey after reset")
			end)
		end
	},
	{
		name = "state: use_gcm field defaults to false and round-trips",
		fn = function()
			with_tmp(function()
				local st = state.load()
				assert_false(st.use_gcm, "use_gcm defaults to false")
				st.use_gcm = true
				st.adopted = true  -- need adopted=true to keep custom authkey
				state.save(st)
				local loaded = state.load()
				assert_true(loaded.use_gcm, "use_gcm round-trips as true")
				-- reset() must also clear use_gcm
				local fresh = state.reset()
				assert_false(fresh.use_gcm, "use_gcm cleared by reset")
			end)
		end
	},
	{
		name = "state: load from malformed JSON returns defaults",
		fn = function()
			with_tmp(function()
				local f = io.open(TMP, "w")
				f:write("this is not json {{{")
				f:close()
				-- The warning this emits is tested on its own below; keep
				-- the suite's output clean here.
				local real = io.stderr
				io.stderr = {write = function() end}
				local ok, st = pcall(state.load)
				io.stderr = real
				assert_true(ok, "load survives garbage")
				assert_eq(st.authkey, DEFKEY, "defaults on bad JSON")
				assert_eq(st.adopted, false,  "defaults on bad JSON")
			end)
		end
	},
	{
		name = "state: sched_vaps_down (the WiFi Blackout Schedule's ledger) round-trips",
		fn = function()
			with_tmp(function()
				local st = state.load()
				st.adopted = true
				st.sched_vaps_down = {"phy0-ap1", "phy1-ap1"}
				state.save(st)
				local loaded = state.load()
				assert_eq(table.concat(loaded.sched_vaps_down or {}, " "), "phy0-ap1 phy1-ap1",
					"kept for a restart")
			end)
		end
	},
	{
		name = "state: sta_rates (per-client WiFi Speed Limits) round-trips",
		fn = function()
			with_tmp(function()
				local st = state.load()
				st.adopted = true
				st.sta_rates = {["de:ad:be:ef:00:02"] = {up = 2048, down = -1}}
				state.save(st)
				local loaded = state.load()
				local r = (loaded.sta_rates or {})["de:ad:be:ef:00:02"] or {}
				assert_eq(r.up, 2048, "kept for a restart")
				assert_eq(r.down, -1, "-1 too: it lifts the WLAN's cap")
			end)
		end
	},
	{
		name = "state: blocked_stas and upgrade_requested_* round-trip type-checked",
		fn = function()
			-- These load() type-checks existed but were never exercised: a
			-- valid table/string round-trips, a wrong-typed value on disk
			-- falls back to the default instead of poisoning the state.
			with_tmp(function()
				local st = state.load()
				st.adopted = true
				st.blocked_stas = {"aa:bb:cc:dd:ee:ff"}
				st.upgrade_requested_version = "6.8.2"
				st.upgrade_requested_url = "http://x/fw.bin"
				st.fw_version = "8.8.14.20179"
				state.save(st)
				local loaded = state.load()
				assert_eq(loaded.blocked_stas[1], "aa:bb:cc:dd:ee:ff", "block list round-trips")
				assert_eq(loaded.upgrade_requested_version, "6.8.2", "version round-trips")
				assert_eq(loaded.upgrade_requested_url, "http://x/fw.bin", "url round-trips")
				assert_eq(loaded.fw_version, "8.8.14.20179", "fw_version round-trips")

				local f = io.open(TMP, "w")
				f:write('{"adopted":false,"blocked_stas":"not-a-table",'
					.. '"upgrade_requested_version":42,"fw_version":7}')
				f:close()
				local bad = state.load()
				assert_eq(type(bad.blocked_stas), "table", "wrong-typed block list -> default table")
				assert_eq(#bad.blocked_stas, 0, "default block list is empty")
				assert_eq(bad.upgrade_requested_version, "", "wrong-typed version -> default")
				assert_eq(bad.fw_version, "", "wrong-typed fw_version -> default (the identity's version is reported)")
			end)
		end
	},
	{
		name = "state: every field save() writes comes back from load()",
		fn = function()
			-- save() has always serialized the whole table while load() read
			-- back eight named fields, so everything else was written on
			-- every heartbeat and dropped on every start. The identity MAC
			-- (the previous-run comparison the HTTP 400 warning needs), the
			-- switch reversibility ledger, the IP Settings mode and the
			-- Locate/LED state all live here -- and USAGE.md has documented
			-- swvlan_backup and ip_mode as persisted all along.
			with_tmp(function()
				local st = state.load()
				st.adopted       = true
				st.mac           = "00:00:5e:00:53:1a"
				st.ip_mode       = "static"
				st.static_ip     = "10.0.0.20"
				st.static_dns    = {"10.0.0.1", "10.0.0.2"}
				st.swvlan_backup = {["1"] = "0t 1 2 3 4"}
				st.locating      = true
				st.led_enabled   = false
				st.atf_enabled   = false
				state.save(st)
				local loaded = state.load()
				assert_eq(loaded.mac, "00:00:5e:00:53:1a", "identity MAC round-trips")
				assert_eq(loaded.ip_mode, "static", "ip_mode round-trips")
				assert_eq(loaded.static_ip, "10.0.0.20", "static_ip round-trips")
				assert_eq(loaded.static_dns[2], "10.0.0.2", "static_dns list round-trips")
				assert_eq(loaded.swvlan_backup["1"], "0t 1 2 3 4", "switch ledger round-trips")
				assert_eq(loaded.locating, true, "locating round-trips")
				assert_eq(loaded.led_enabled, false, "an explicit false round-trips")
				assert_eq(loaded.atf_enabled, false, "a pushed Airtime Fairness off round-trips as false, not nil")
			end)
		end
	},
	{
		name = "state: a wrong-typed persisted field is dropped, whether or not it has a default",
		fn = function()
			-- state.json is edited by operators and written by syswrapper. A
			-- `locating: "no"` read as truthy would make the next start tear
			-- down a Locate that never happened; a `dsa_brlan_ports: "lan1"`
			-- would make restore() iterate a string.
			with_tmp(function()
				local f = io.open(TMP, "w")
				f:write('{"adopted":true,"authkey":"aabbccddeeff00112233445566778899",'
					.. '"locating":"no","dsa_brlan_ports":"lan1","led_enabled":true,'
					.. '"mac":42,"some_future_field":"kept"}')
				f:close()
				local st = state.load()
				assert_nil(st.locating, "wrong-typed locating is absent, not truthy")
				assert_nil(st.dsa_brlan_ports, "wrong-typed ledger is absent")
				assert_nil(st.mac, "wrong-typed mac is absent")
				assert_eq(st.led_enabled, true, "a well-typed neighbour survives")
				assert_eq(st.some_future_field, "kept", "an unknown field still passes through")
			end)
		end
	},
	{
		name = "state: a JSON null on disk is dropped rather than carried as a userdata",
		fn = function()
			with_tmp(function()
				local f = io.open(TMP, "w")
				f:write('{"adopted":true,"authkey":"aabbccddeeff00112233445566778899",'
					.. '"ip_mode":null,"static_ip":"10.0.0.20"}')
				f:close()
				local st = state.load()
				assert_nil(st.ip_mode, "null -> absent, not cjson.null")
				assert_eq(st.static_ip, "10.0.0.20", "the string next to it survives")
			end)
		end
	},
	{
		name = "state: save writes through a temp file and leaves none behind",
		fn = function()
			-- A truncated state.json is read as "defaults", i.e. unadopted with
			-- the well-known key -- so the write must be all-or-nothing. The
			-- temp file is a sibling (same filesystem, so rename is atomic)
			-- and must be gone once save() returns.
			with_tmp(function()
				state.save({adopted = true, authkey = "aabbccddeeff00112233445566778899",
					cfgversion = "", inform_url = "http://x/inform"})
				assert_nil(io.open(state._tmp_path(), "r"), "no temp file left behind")
				local f = io.open(TMP, "r")
				assert_not_nil(f, "state file written")
				local raw = f:read("*a"); f:close()
				assert_contains(raw, '"adopted":true', "with the new contents")
				-- and a second save replaces, not appends
				state.save({adopted = false, authkey = "x", cfgversion = "", inform_url = "u"})
				f = io.open(TMP, "r"); raw = f:read("*a"); f:close()
				assert_eq(select(2, raw:gsub("adopted", "")), 1, "exactly one document in the file")
			end)
		end
	},
	{
		name = "state: an unreadable non-empty file warns; an empty one is silent",
		fn = function()
			-- Defaults are still the right answer, but from the controller's
			-- side a device that lost its state looks factory-reset, so the
			-- log has to say why. An empty file is the normal pre-adoption
			-- state install.sh --bootstrap-adopt leaves behind and must not
			-- warn on every start.
			local function capture(fn)
				local buf, real = {}, io.stderr
				io.stderr = {write = function(_, s) buf[#buf + 1] = s end}
				local ok, err = pcall(fn)
				io.stderr = real
				if not ok then error(err, 0) end
				return table.concat(buf)
			end
			with_tmp(function()
				local f = io.open(TMP, "w"); f:write("garbage {{"); f:close()
				local out = capture(function() state.load() end)
				assert_contains(out, "not valid JSON", "corrupt file is named")
				assert_contains(out, "unadopted", "and the consequence spelled out")
				f = io.open(TMP, "w"); f:write(""); f:close()
				assert_eq(capture(function() state.load() end), "", "empty file: no warning")
			end)
		end
	},

	{
		-- conf.lua's inform_url was documented as the first-boot URL and read
		-- by nothing -- defaults() carried its own hardcoded copy, so editing
		-- conf.lua moved no traffic, while install.sh parsed that key to
		-- decide whether an https:// controller needed luasec.
		name = "state: DEFAULT_INFORM_URL supplies the first-boot URL and yields to state.json",
		fn = function()
			local orig_default = state.DEFAULT_INFORM_URL
			with_tmp(function()
				local path = TMP
				state.DEFAULT_INFORM_URL = "https://unifi.example.com:8443/inform"

				-- No file at all: the conf.lua-supplied default is what a fresh
				-- device informs to.
				os.remove(path)
				assert_eq(state.load().inform_url,
					"https://unifi.example.com:8443/inform",
					"first boot uses the configured URL")

				-- A file with no inform_url is the same case.
				local f = io.open(path, "w")
				f:write('{"adopted":false}')
				f:close()
				assert_eq(state.load().inform_url,
					"https://unifi.example.com:8443/inform",
					"a state file without a URL still falls back to it")

				-- An adopted device keeps whatever the controller assigned:
				-- the default must never override a stored URL.
				f = io.open(path, "w")
				f:write('{"adopted":true,"authkey":"'
					.. string.rep("a", 32) .. '","inform_url":"http://10.0.0.5:8080/inform"}')
				f:close()
				assert_eq(state.load().inform_url, "http://10.0.0.5:8080/inform",
					"a controller-assigned URL wins over the default")
			end)
			state.DEFAULT_INFORM_URL = orig_default
		end
	},
	{
		name = "state: a block list saved as an object loads back as a list",
		fn = function()
			-- The lab image's cjson keeps decoded {} tagged as an object, so
			-- {} + one append was saved as {"1":mac}. Loaded raw, that is a
			-- string key ipairs never sees: nft came up empty after a restart.
			with_tmp(function()
				local f = io.open(TMP, "w")
				f:write('{"adopted":true,"blocked_stas":{"2":"aa:bb:cc:dd:ee:02",'
					.. '"1":"aa:bb:cc:dd:ee:01","x":"junk","3":7}}')
				f:close()
				local st = state.load()
				local got = {}
				for _, m in ipairs(st.blocked_stas) do got[#got + 1] = m end
				assert_eq(table.concat(got, ","), "aa:bb:cc:dd:ee:01,aa:bb:cc:dd:ee:02",
					"numbered entries come back in order; junk dropped")
				st.blocked_stas[#st.blocked_stas + 1] = "aa:bb:cc:dd:ee:03"
				state.save(st)
				f = io.open(TMP, "r")
				local raw = f:read("*a")
				f:close()
				assert_true(raw:find('"blocked_stas":["aa:bb:cc:dd:ee:01","aa:bb:cc:dd:ee:02","aa:bb:cc:dd:ee:03"]', 1, true) ~= nil,
					"saved back as a JSON array")
			end)
		end
	},
	{
		-- state.json holds the authkey. A save makes a new file (temp +
		-- rename), which took the daemon's umask: 0644, world-readable.
		name = "state: a saved state.json is 0600",
		fn = function()
			with_tmp(function()
				state.share_gid = nil
				state.save({adopted = true, authkey = "aabbccddeeff00112233445566778899",
					cfgversion = "", inform_url = "http://x/inform"})
				-- ls -l, not stat -c (GNU only); sub(1, 10) drops macOS's @ or +.
				local h = io.popen("ls -l '" .. TMP .. "'")
				local mode = (h:read("*l") or ""):sub(1, 10); h:close()
				assert_eq(mode, "-rw-------", "owner only")
			end)
		end
	},
	{
		-- The SSH bootstrap account reads and writes state.json through its
		-- group (openuf-bootstrap.sh: root:<gid> 0660). A save must keep that.
		name = "state: with a bootstrap group the file is 0660 in that group, before the rename",
		fn = function()
			with_tmp(function()
				local o_exec, cmds = state._execute, {}
				local sizes = {}
				state._execute = function(c)
					cmds[#cmds + 1] = c
					local h = io.open(state._tmp_path()); sizes[#sizes + 1] = h and #h:read("*a") or -1
					if h then h:close() end
					return 0
				end
				state.share_gid = 900
				local ok, err = pcall(state.save, {adopted = false, authkey = "aabbccddeeff00112233445566778899",
					cfgversion = "", inform_url = "http://x/inform"})
				state._execute, state.share_gid = o_exec, nil
				if not ok then error(err, 0) end
				assert_eq(#cmds, 1, "one command")
				assert_eq(sizes[1], 0, "set on the empty temp file, before the authkey is written")
				local q = "'" .. state._tmp_path() .. "'"
				assert_eq(cmds[1], "chgrp 900 " .. q .. " && chmod 660 " .. q .. " || chmod 600 " .. q,
					"on the temp file, and owner-only when the group is gone")
			end)
		end
	},
	{
		-- syswrapper set-inform / reset-inform run as root with no share_gid.
		-- A 0600 file there locked the bootstrap account out until the daemon
		-- next saved, and the account's set-adopt then read defaults().
		name = "state: a save that does not know the group keeps the account's group of the file in place",
		fn = function()
			with_tmp(function()
				local o_exec, o_popen, cmds, lines = state._execute, state._popen, {}, {}
				state._execute = function(c) cmds[#cmds + 1] = c; return 0 end
				local listing
				state._popen = function(c)
					lines[#lines + 1] = c
					return {read = function() return listing end, close = function() end}
				end
				local q = "'" .. state._tmp_path() .. "'"
				local st = {adopted = false, authkey = "aabbccddeeff00112233445566778899",
					cfgversion = "", inform_url = "http://x/inform"}
				local ok, err = pcall(function()
					state.share_gid = nil
					listing = "-rw-rw----    1 0        902            10 Jan  1 00:00 " .. TMP
					state.save(st)
					assert_eq(lines[1], "ls -ln '" .. TMP .. "' 2>/dev/null", "looks at state.json")
					assert_eq(cmds[1], "chgrp 902 " .. q .. " && chmod 660 " .. q .. " || chmod 600 " .. q,
						"the account can still read and write it")
					listing = "-rw-------    1 0        902            10 Jan  1 00:00 " .. TMP
					state.save(st)
					assert_eq(cmds[2], "chmod 600 " .. q, "not group-readable before: owner-only")
					listing = "-rw-r--r--    1 0        0              10 Jan  1 00:00 " .. TMP
					state.save(st)
					assert_eq(cmds[3], "chmod 600 " .. q, "an old root:root 0644 file: owner-only")
					listing = nil
					state.save(st)
					assert_eq(cmds[4], "chmod 600 " .. q, "no file yet: owner-only")
					state.share_gid = false
					listing = "-rw-rw----    1 0        902            10 Jan  1 00:00 " .. TMP
					state.save(st)
					assert_eq(#lines, 4, "false (no account) does not look")
					assert_eq(cmds[5], "chmod 600 " .. q, "no account: owner-only again")
				end)
				state._execute, state._popen, state.share_gid = o_exec, o_popen, nil
				if not ok then error(err, 0) end
			end)
		end
	},
}
