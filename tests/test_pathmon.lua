-- Tests for openuf/pathmon.lua (path monitoring, fw3_caps 0x40), the fields
-- that came with it (fw3_caps, cfgversion_effective, the durations, a
-- client's IPv6 addresses) and an LLDP neighbour's management address.
-- Run from project root: lua tests/run_tests.lua

OPENUF_TEST_MODE = true
local pathmon = dofile("openuf/pathmon.lua")
local inform  = dofile("openuf/inform.lua")
local sysinfo = dofile("openuf/sysinfo.lua")
local lldp    = dofile("openuf/lldp.lua")

-- What controller 10.6.111 sends to a device with fw3_caps 0x40.
local PUSHED = table.concat({
	"radio.1.channel=6",
	"pathmon.status=enabled",
	"pathmon.interval=5",
	"pathmon.timeout=1000",
	"pathmon.ema_samples=60",
	"pathmon.size=56",
	"pathmon.target.1.type=gateway",
	"pathmon.target.2.type=uplink",
}, "\n")

local function reply(ms)
	return ("PING 192.168.1.1 (192.168.1.1): 56 data bytes\n"
		.. "64 bytes from 192.168.1.1: seq=0 ttl=64 time=%s ms\n\n"
		.. "--- 192.168.1.1 ping statistics ---\n"
		.. "1 packets transmitted, 1 packets received, 0%% packet loss\n"
		.. "round-trip min/avg/max = %s/%s/%s ms\n"):format(ms, ms, ms, ms)
end
local LOST = "PING 192.168.1.1 (192.168.1.1): 56 data bytes\n\n"
	.. "--- 192.168.1.1 ping statistics ---\n1 packets transmitted, 0 packets received, 100% packet loss\n"

-- pathmon with its file system and shell in a table.
local function fresh()
	local rec = {files = {}, cmds = {}}
	pathmon._run = nil
	pathmon._read_file = function(p) return rec.files[p] end
	pathmon._remove    = function(p) rec.files[p] = nil end
	pathmon._exec      = function(c) rec.cmds[#rec.cmds + 1] = c; return 0 end
	return rec
end

local function gateway_only(t) return t.type == "gateway" and "192.168.1.1" or nil end

return {
	{
		name = "pathmon: the controller's section is read, and one that is off or names nothing is nil",
		fn = function()
			local c = pathmon.parse(PUSHED)
			assert_eq(c.interval, 5, "interval")
			assert_eq(c.timeout, 1, "1000 ms is ping's one second")
			assert_eq(c.ema_samples, 60, "window")
			assert_eq(c.size, 56, "payload")
			assert_eq(#c.targets, 2, "both targets")
			assert_eq(c.targets[1].type .. " " .. c.targets[2].type, "gateway uplink", "in the pushed order")
			assert_nil(pathmon.parse("radio.1.channel=6"), "no section")
			assert_nil(pathmon.parse((PUSHED:gsub("status=enabled", "status=disabled"))), "switched off")
			assert_nil(pathmon.parse("pathmon.status=enabled\npathmon.interval=5"), "no target")
		end
	},
	{
		name = "pathmon: nothing from the wire reaches the command line unchecked",
		fn = function()
			local c = pathmon.parse(table.concat({
				"pathmon.status=enabled",
				"pathmon.interval=0; reboot",
				"pathmon.timeout=999999999",
				"pathmon.size=70000",
				"pathmon.target.1.type=host",
				"pathmon.target.1.addr=1.2.3.4; reboot",
				"pathmon.target.2.type=host",
				"pathmon.target.2.addr=10.0.0.9",
				"pathmon.target.3.type=`id`",
			}, "\n"))
			assert_eq(c.interval, 5, "not a number: the default")
			assert_eq(c.timeout, 5, "held to the interval")
			assert_eq(c.size, 1472, "held to one frame")
			assert_eq(#c.targets, 1, "only the target with an address")
			assert_eq(c.targets[1].addr, "10.0.0.9", "the clean one")
			local rec = fresh()
			pathmon.tick(c, gateway_only, 100, 10)
			assert_eq(#rec.cmds, 1, "one batch")
			assert_nil(rec.cmds[1]:find("reboot", 1, true), "nothing of the forged values in it")
			assert_contains(rec.cmds[1], "ping -c 1 -W 5 -s 1472 10.0.0.9", "the echo as held")
		end
	},
	{
		name = "pathmon: a batch covers one heartbeat and nothing waits for it",
		fn = function()
			local rec = fresh()
			local c = pathmon.parse(PUSHED)
			pathmon.tick(c, gateway_only, 100, 10)
			assert_eq(#rec.cmds, 1, "started")
			local cmd = rec.cmds[1]
			assert_contains(cmd, "echo B 1", "the batch names itself")
			local _, echoes = cmd:gsub("ping %-c 1 %-W 1 %-s 56 192%.168%.1%.1", "")
			assert_eq(echoes, 2, "two echoes in a 10 s heartbeat at 5 s")
			assert_contains(cmd, "sleep 5", "the interval apart")
			assert_contains(cmd, "mv /tmp/openuf-pathmon.tmp /tmp/openuf-pathmon", "renamed when whole")
			assert_true(cmd:sub(-1) == "&", "detached")
			assert_nil(cmd:find("echo T 2", 1, true), "the uplink has no address: not probed")
			pathmon.tick(c, gateway_only, 101, 10)
			assert_eq(#rec.cmds, 1, "still running: no second batch beside it")
			local r = pathmon.report()
			assert_eq(r.targets[1].state, "pending", "nothing measured yet")
			assert_eq(r.targets[2].resolved, "", "and the uplink owns up to having no address")
		end
	},
	{
		name = "pathmon: replies become latency, jitter and their averages; the next batch follows",
		fn = function()
			local rec = fresh()
			local c = pathmon.parse(PUSHED)
			pathmon.tick(c, gateway_only, 100, 10)
			rec.files[pathmon.FILE] = "B 1\nT 1\n" .. reply("0.400") .. "T 1\n" .. reply("0.600")
			pathmon.tick(c, gateway_only, 110, 10)
			assert_nil(rec.files[pathmon.FILE], "the file is used up")
			assert_eq(#rec.cmds, 2, "and the next batch is running")
			assert_contains(rec.cmds[2], "echo B 2", "under its own number")
			local t = pathmon.report().targets[1]
			assert_eq(t.type, "gateway", "type")
			assert_eq(t.family, "ipv4", "family")
			assert_eq(t.state, "reachable", "answered")
			assert_eq(t.resolved, "192.168.1.1", "where")
			assert_eq(t.samples, 2, "two echoes")
			assert_eq(t.latency_us, 600, "the last reply")
			assert_eq(t.latency_us_ema, 500, "the mean of the two")
			assert_eq(t.jitter_us, 200, "their difference")
			assert_eq(t.jitter_us_ema, 200, "one difference so far")
			assert_eq(t.loss_pcm_ema, 0, "nothing lost")
			assert_eq(t.last_update_ts, 110, "when it was read")
			local r = pathmon.report()
			assert_eq(r.interval, 5, "interval reported")
			assert_eq(r.ema_samples, 60, "window reported")
		end
	},
	{
		name = "pathmon: three lost echoes in a row are an outage, one is not",
		fn = function()
			local rec = fresh()
			local c = pathmon.parse(PUSHED)
			pathmon.tick(c, gateway_only, 100, 10)
			rec.files[pathmon.FILE] = "B 1\nT 1\n" .. reply("0.400") .. "T 1\n" .. LOST
			pathmon.tick(c, gateway_only, 110, 10)
			local t = pathmon.report().targets[1]
			assert_eq(t.state, "reachable", "one lost echo")
			assert_eq(t.loss_pcm_ema, 50000, "half of the echoes so far")
			assert_eq(t.latency_us, 400, "the last reply stands")
			rec.files[pathmon.FILE] = "B 2\nT 1\n" .. LOST .. "T 1\n" .. LOST
			pathmon.tick(c, gateway_only, 120, 10)
			assert_eq(pathmon.report().targets[1].state, "unreachable", "three in a row")
		end
	},
	{
		name = "pathmon: a file from another batch is ignored and a batch that never ends is replaced",
		fn = function()
			local rec = fresh()
			local c = pathmon.parse(PUSHED)
			pathmon.tick(c, gateway_only, 100, 10)
			rec.files[pathmon.FILE] = "B 7\nT 1\n" .. reply("9.000")
			pathmon.tick(c, gateway_only, 102, 10)
			assert_eq(pathmon.report().targets[1].samples, 0, "not this batch's: not counted")
			assert_eq(#rec.cmds, 1, "and the running batch is still waited for")
			pathmon.tick(c, gateway_only, 100 + 6 + pathmon.STALE + 1, 10)
			assert_eq(#rec.cmds, 2, "given up on, replaced")
		end
	},
	{
		name = "pathmon: a target whose address changed starts again, and off removes everything",
		fn = function()
			local rec = fresh()
			local c = pathmon.parse(PUSHED)
			pathmon.tick(c, gateway_only, 100, 10)
			rec.files[pathmon.FILE] = "B 1\nT 1\n" .. reply("0.400")
			pathmon.tick(c, function(t) return t.type == "gateway" and "10.0.0.1" or nil end, 110, 10)
			local t = pathmon.report().targets[1]
			assert_eq(t.resolved, "10.0.0.1", "the new gateway")
			assert_eq(t.samples, 0, "with none of the old one's samples")
			rec.files[pathmon.FILE .. ".tmp"] = "half"
			pathmon.tick(nil, gateway_only, 120, 10)
			assert_nil(pathmon.report(), "off: no object, so the controller drops its copy")
			assert_nil(rec.files[pathmon.FILE .. ".tmp"], "and no file left behind")
		end
	},
	{
		name = "inform: path monitoring runs for an adopted device with a pushed section only",
		fn = function()
			local rec = fresh()
			local o = {inform._pathmon, inform._sysinfo, inform._time, inform._uplink_peer_ip, inform._controller_interval}
			inform._pathmon = pathmon
			inform._sysinfo = {default_gateway_ip = function() return "192.168.1.1" end}
			inform._time = function() return 500 end
			inform._uplink_peer_ip, inform._controller_interval = "192.168.1.2", nil
			local ok, err = pcall(function()
				inform._pathmon_tick({adopted = true}, {})
				assert_eq(#rec.cmds, 0, "nothing pushed: nothing probed")
				local st = {adopted = true, pathmon = pathmon.parse(PUSHED)}
				inform._pathmon_tick(st, {})
				assert_contains(rec.cmds[1], "192.168.1.1", "the gateway")
				assert_contains(rec.cmds[1], "192.168.1.2", "and the uplink neighbour LLDP named")
				inform._pathmon_tick({adopted = false, pathmon = st.pathmon}, {})
				assert_nil(pathmon.report(), "not adopted any more: stopped")
			end)
			inform._pathmon, inform._sysinfo, inform._time, inform._uplink_peer_ip, inform._controller_interval =
				o[1], o[2], o[3], o[4], o[5]
			if not ok then error(err, 0) end
		end
	},
	{
		name = "inform: cfgversion_effective is the reported version except after a rollback",
		fn = function()
			assert_eq(inform._cfgversion_effective({cfgversion = "a"}), "a", "ordinarily the same")
			assert_eq(inform._cfgversion_effective({cfgversion = "new",
				rollback = {cfgversion = "new", effective = "old"}}), "old", "the configuration that is running")
			assert_eq(inform._cfgversion_effective({cfgversion = "newer",
				rollback = {cfgversion = "new", effective = "old"}}), "newer", "a later push ends that")
		end
	},
	{
		name = "inform: cfgtimeout is seconds within a range, or nothing",
		fn = function()
			assert_eq(inform._cfgtimeout(300), 300, "the controller's value")
			assert_eq(inform._cfgtimeout("300"), 300, "as a string")
			assert_eq(inform._cfgtimeout(1), 60, "never at once")
			assert_eq(inform._cfgtimeout(999999), 3600, "never for ever")
			assert_nil(inform._cfgtimeout(nil), "absent")
			assert_nil(inform._cfgtimeout(0), "zero is not a trial")
			assert_nil(inform._cfgtimeout("soon"), "not a number")
		end
	},
	{
		name = "sysinfo: a client's IPv6 addresses come from the neighbour table, rows without a MAC left out",
		fn = function()
			local o = sysinfo._run_cmd
			sysinfo._run_cmd = function(cmd)
				if cmd == "ip -6 neigh show" then
					return "fe80::a066:eeff:feed:1897 dev br-lan lladdr A2:66:EE:ED:18:97 STALE\n"
						.. "2001:db8::5 dev br-lan lladdr a2:66:ee:ed:18:97 REACHABLE\n"
						.. "fe80::1 dev br-lan lladdr 28:70:4e:ab:c2:12 router STALE\n"
						.. "fe80::dead dev br-lan  FAILED\n"
				end
				return ""
			end
			local ok, err = pcall(function()
				local m = sysinfo.ip6_by_mac()
				assert_eq(table.concat(m["a2:66:ee:ed:18:97"], " "), "fe80::a066:eeff:feed:1897 2001:db8::5", "both, MAC lower-cased")
				assert_eq(m["28:70:4e:ab:c2:12"][1], "fe80::1", "the router's row too")
				local n = 0
				for _ in pairs(m) do n = n + 1 end
				assert_eq(n, 2, "the FAILED row names nobody")
			end)
			sysinfo._run_cmd = o
			if not ok then error(err, 0) end
		end
	},
	{
		name = "lldp: a neighbour's IPv4 management address, whether lldpd prints one or several",
		fn = function()
			local function nbr(mgmt)
				return lldp._parse_neighbor({name = "lan1",
					chassis = {{id = {{type = "mac", value = "28:70:4e:ab:c2:12"}}, ["mgmt-ip"] = mgmt}},
					port = {{id = {{type = "ifname", value = "eth4"}}}}})
			end
			assert_eq(nbr("192.168.1.1").mgmt_ip, "192.168.1.1", "one, as a string")
			assert_eq(nbr({"fe80::1", "192.168.1.1"}).mgmt_ip, "192.168.1.1", "the IPv4 one of several")
			assert_eq(nbr({{value = "10.0.0.1"}}).mgmt_ip, "10.0.0.1", "as value objects")
			assert_nil(nbr({"fe80::1"}).mgmt_ip, "IPv6 only: none")
			assert_nil(nbr(nil).mgmt_ip, "not sent")
		end
	},
}
