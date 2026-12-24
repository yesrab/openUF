-- setup.sh's MT7531 detection: the bridge_vlan_ports default.
--
-- The gate rewrites the management bridge's shape, so auto-enabling it
-- on the wrong board is exactly the class of mistake this suite exists
-- to catch, and NOT enabling it on an MT7531 ships per-port VLAN that
-- blackholes unicast. The shipped detect_mt7531() block is extracted
-- from setup.sh and run for real (docs/agents/installers.md's
-- technique), against a fake device-tree root, so the test exercises
-- the code that runs on the device rather than a copy that can drift.

local function read(path)
	local f = assert(io.open(path, "r"))
	local s = f:read("*a")
	f:close()
	return s
end

local function extract_fn()
	local setup = read("setup.sh")
	local start = setup:find("\ndetect_mt7531() {", 1, true)
	assert_not_nil(start, "setup.sh defines detect_mt7531")
	local rest = setup:sub(start + 1)
	local stop = rest:find("\n}\n", 1, true)
	assert_not_nil(stop, "detect_mt7531 body is extractable")
	return rest:sub(1, stop + 2)
end

-- Run detect_mt7531 <dt-root> <board>; returns its stdout, trimmed.
local function detect(dt_root, board)
	local script = extract_fn()
		.. string.format("detect_mt7531 %q %q\n", dt_root, board)
	local tmp = os.tmpname()
	local f = assert(io.open(tmp, "w"))
	f:write(script)
	f:close()
	local h = io.popen("sh " .. tmp .. " 2>/dev/null")
	local out = h:read("*a") or ""
	h:close()
	os.remove(tmp)
	return (out:gsub("%s+$", ""))
end

local function fake_dt(compatible)
	local root = os.tmpname() .. "-dt"
	os.execute("mkdir -p " .. root .. "/switch")
	if compatible then
		local f = assert(io.open(root .. "/switch/compatible", "w"))
		f:write(compatible .. "\0")
		f:close()
	end
	return root
end

return {
	{
		name = "setup: MT7531 detected by board name, no device tree needed",
		fn = function()
			assert_eq(detect("", "buffalo,wsr-3200ax4s"),
				"board buffalo,wsr-3200ax4s", "the verified Buffalo")
			assert_eq(detect("", "jiorouter,ax6000-jidu6101"),
				"board jiorouter,ax6000-jidu6101", "JioRouter MT7531")
			assert_eq(detect("", "jiorouter,ax6000-jidu6j01"),
				"board jiorouter,ax6000-jidu6j01", "JioRouter family MT7531")
		end
	},
	{
		name = "setup: MT7531 detected from the device tree on an unknown board",
		fn = function()
			local dt = fake_dt("mediatek,mt7531")
			assert_eq(detect(dt, "vendor,some-new-board"), "device tree",
				"a new mt7531 board needs no list edit")
			os.execute("rm -rf " .. dt)
		end
	},
	{
		name = "setup: no signal, no auto-enable (mt7530 and friends stay off)",
		fn = function()
			local dt = fake_dt("mediatek,mt7530")
			assert_eq(detect(dt, "xiaomi,mi-router-ax3000t"), "",
				"mt7530 runs the verified socket-move; gate stays off")
			os.execute("rm -rf " .. dt)
			assert_eq(detect("", ""), "", "nothing known, nothing guessed")
			assert_eq(detect("/nonexistent", "tplink,archer-c5-v1"), "",
				"swconfig board, no device tree: off")
			-- The Qualcomm JioRouter family is NOT mt7531.
			assert_eq(detect("", "jiorouter,ax6000-jidu6j11"), "",
				"IPQ9554 JioRouter must not auto-enable")
		end
	},
	{
		name = "setup: bridge-vlan-ports option, summary and both write paths exist",
		fn = function()
			local setup = read("setup.sh")
			for _, needle in ipairs({
				"--bridge-vlan-ports) OPT_BVLAN=1",
				"--no-bridge-vlan-ports) OPT_BVLAN=0",
				"conf_set bridge_vlan_ports true",
				"conf_set bridge_vlan_ports false",
				'uci set "openuf.main.bridge_vlan_ports=$BVLAN"',
				"dev.conf.switch_chip",
			}) do
				assert_not_nil(setup:find(needle, 1, true),
					"setup.sh carries: " .. needle)
			end
		end
	},
}
