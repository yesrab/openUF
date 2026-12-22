-- Tests for openuf/lldp.lua (lldpctl JSON parsing).
-- Run from project root: lua tests/run_tests.lua

local lldp = dofile("openuf/lldp.lua")

local function fixture(name)
	local f = io.open("tests/fixtures/" .. name, "r")
	if not f then error("fixture not found: " .. name) end
	local s = f:read("*a"); f:close()
	return s
end

local function with_cmd(output_or_fn, fn)
	local orig = lldp._run_cmd
	lldp._run_cmd = type(output_or_fn) == "function"
		and output_or_fn
		or function() return output_or_fn end
	-- neighbors() is read fresh every call here (upstream caches it); the
	-- field is still reset on the way in and out.
	lldp._neighbours_cache = nil
	local ok, err = pcall(fn)
	lldp._run_cmd = orig
	lldp._neighbours_cache = nil
	if not ok then error(err, 2) end
end

return {
	{
		name = "lldp: neighbors() reads lldpd's json0 answer, one entry per neighbour",
		fn = function()
			-- A real lldpd 1.0.22 answer: two neighbours behind one port, a
			-- third on another. The parser this replaced read a shape no
			-- lldpd prints and reported nobody.
			local asked
			with_cmd(function(cmd) asked = cmd return fixture("lldpctl_json0.json") end, function()
				local nbrs = lldp.neighbors()
				assert_eq(asked, "lldpctl -f json0", "the fixed-shape format")
				assert_eq(#nbrs, 3, "three neighbours")
				assert_eq(nbrs[1].port, "up0", "local port")
				assert_eq(nbrs[2].port, "up0", "second neighbour on the same port")
				assert_eq(nbrs[3].port, "up1", "third on the other port")
				assert_eq(nbrs[1].chassis_id,  "00:00:5e:00:53:01", "chassis_id")
				assert_eq(nbrs[1].port_id,     "00:00:5e:00:53:01", "port_id")
				assert_eq(nbrs[1].mac,         "00:00:5e:00:53:01", "mac")
				assert_eq(nbrs[1].system_name, "b9b9494f7a63",      "system_name")
				assert_eq(nbrs[1].system_desc, "Peer p2",           "system_desc")
				assert_eq(nbrs[1].port_descr,  "qp2",               "port_descr")
				assert_eq(nbrs[2].system_desc, "Peer p1",           "second neighbour's own chassis")
			end)
		end
	},
	{
		name = "lldp: a neighbour's MAC is its port id's, else its chassis id's, else none",
		fn = function()
			local function one(port_id, chassis_id)
				return ('{"lldp":[{"interface":[{"name":"wan","chassis":[{"id":[%s]}],'
					.. '"port":[{"id":[%s]}]}]}]}'):format(chassis_id, port_id)
			end
			local cases = {
				{one('{"type":"mac","value":"00:00:5E:00:53:0A"}', '{"type":"mac","value":"00:00:5e:00:53:0b"}'),
				 "00:00:5e:00:53:0a", "port id MAC, lower-cased"},
				{one('{"type":"ifname","value":"Port 4"}', '{"type":"mac","value":"00:00:5e:00:53:0b"}'),
				 "00:00:5e:00:53:0b", "chassis MAC when the port id is a name"},
				{one('{"type":"ifname","value":"Port 4"}', '{"type":"local","value":"sw1"}'),
				 nil, "neither is a MAC"},
				{one('{"type":"mac","value":"not-a-mac"}', '{"type":"mac","value":"00:00:5e:00:53:0b"}'),
				 "00:00:5e:00:53:0b", "a malformed MAC is not trusted"},
			}
			for _, c in ipairs(cases) do
				with_cmd(c[1], function()
					local nbrs = lldp.neighbors()
					assert_eq(#nbrs, 1, c[3])
					assert_eq(nbrs[1].mac, c[2], c[3])
				end)
			end
		end
	},
	{
		name = "lldp: an interface entry without a name is skipped, malformed leaves read empty",
		fn = function()
			with_cmd('{"lldp":[{"interface":[{"via":"LLDP"},{"name":"lan2","chassis":"x","port":[1]}]}]}', function()
				local nbrs = lldp.neighbors()
				assert_eq(#nbrs, 1, "the nameless entry is dropped")
				assert_eq(nbrs[1].port, "lan2", "the named one kept")
				assert_eq(nbrs[1].chassis_id, "", "no chassis id")
				assert_eq(nbrs[1].port_descr, "", "no port description")
				assert_nil(nbrs[1].mac, "no MAC")
			end)
		end
	},
	{
		name = "lldp: neighbors() returns {} for empty output",
		fn = function()
			with_cmd("", function()
				assert_eq(#lldp.neighbors(), 0, "empty result")
			end)
		end
	},
	{
		name = "lldp: neighbors() returns {} for malformed JSON",
		fn = function()
			with_cmd("{this is not valid json!!!}", function()
				assert_eq(#lldp.neighbors(), 0, "empty on bad JSON")
			end)
		end
	},
	{
		name = "lldp: neighbors() returns {} when lldp key is absent",
		fn = function()
			with_cmd('{"something_else": {}}', function()
				assert_eq(#lldp.neighbors(), 0, "empty when no lldp key")
			end)
		end
	},
	{
		name = "lldp: the `-f json` shape is not mistaken for neighbours",
		fn = function()
			-- What lldpd prints for -f json: interfaces keyed by name. Not
			-- json0, and read as such it would invent nameless neighbours.
			with_cmd('{"lldp":{"interface":[{"up0":{"chassis":{}}}]}}', function()
				assert_eq(#lldp.neighbors(), 0, "nothing parsed")
			end)
		end
	},
	{
		name = "lldp: neighbor capabilities list is parsed",
		fn = function()
			with_cmd(fixture("lldpctl_json0.json"), function()
				local nbrs = lldp.neighbors()
				-- The fixture has Router enabled and Bridge/Wlan/Station
				-- disabled -- the enabled filter must include the one and
				-- EXCLUDE the others, or a regression emitting disabled caps
				-- passes.
				assert_eq(#nbrs[1].capabilities, 1, "only the enabled capability")
				assert_eq(nbrs[1].capabilities[1], "Router", "Router")
			end)
		end
	},
	{
		name = "lldp: every heartbeat re-reads lldpctl, so a topology change is never a minute late",
		fn = function()
			-- By decision: what the controller shows follows reality on the
			-- next inform. Upstream reuses the list for a minute to save a
			-- fork; this tree does not (see lldp.neighbors).
			local orig_cmd = lldp._run_cmd
			local forks, answer = 0, fixture("lldpctl_json0.json")
			lldp._neighbours_cache = nil
			lldp._run_cmd = function()
				forks = forks + 1
				return answer
			end

			assert_eq(#lldp.neighbors(), 3, "the neighbours are found")
			lldp.neighbors(); lldp.neighbors()
			assert_eq(forks, 3, "one lldpctl read per call, nothing reused")
			answer = '{"lldp":[{}]}'
			assert_eq(#lldp.neighbors(), 0, "the cable came out: gone on the very next read")
			answer = fixture("lldpctl_json0.json")
			assert_eq(#lldp.neighbors(), 3, "and back the moment lldpd hears it again")

			lldp._run_cmd = orig_cmd
			lldp._neighbours_cache = nil
		end
	},
	{
		name = "lldp: an empty answer is not cached",
		fn = function()
			-- No lldpd, a failed fork and a truncated reply all come back
			-- empty. Pinning that for a minute would blank the controller's
			-- topology on a transient the very next heartbeat would have
			-- fixed -- and would keep a device that starts before lldpd
			-- reporting no neighbours long after lldpd is up.
			local orig_cmd, orig_time = lldp._run_cmd, lldp._time
			local clock = 9000
			lldp._time = function() return clock end
			lldp._neighbours_cache = nil
			local up = false
			lldp._run_cmd = function()
				return up and fixture("lldpctl_json0.json") or ""
			end

			assert_eq(#lldp.neighbors(), 0, "nothing yet")
			up = true
			assert_eq(#lldp.neighbors(), 3, "and the neighbours land immediately, not in a minute")

			for _, junk in ipairs({'{"lldp":{"interf', '{"other":1}', "[1]"}) do
				lldp._neighbours_cache = nil
				up = false
				local reply = junk
				lldp._run_cmd = function() return up and fixture("lldpctl_json0.json") or reply end
				assert_eq(#lldp.neighbors(), 0, "garbage reads as nothing: " .. junk)
				up = true
				assert_eq(#lldp.neighbors(), 3, "and is not pinned: " .. junk)
			end

			lldp._run_cmd, lldp._time = orig_cmd, orig_time
			lldp._neighbours_cache = nil
		end
	},
	{
		name = "lldp: ensure_interfaces writes and reloads only when the list differs",
		fn = function()
			-- have: the interface option; cid: cid_interface (already right
			-- unless a test says otherwise).
			local function run(have, opts)
				opts = opts or {}
				local cid = opts.cid == nil and "wan" or opts.cid
				if cid == false then cid = nil end
				local writes, commits, execs = {}, 0, {}
				lldp._uci = {cursor = function() return {
					get = function(_, conf, sec, opt)
						if opts.no_section then return nil end
						if opt == nil then return "lldpd" end
						if opt == "cid_interface" then return cid end
						return have
					end,
					set = function(_, conf, sec, opt, v) writes[#writes + 1] = {conf, sec, opt, v} end,
					commit = function()
						commits = commits + 1
						if opts.refuse then return false, "I/O error" end
						return true
					end,
				} end}
				lldp._exec = function(cmd) execs[#execs + 1] = cmd return 0 end
				local orig_err = io.stderr
				io.stderr = {write = function() end}
				local changed = lldp.ensure_interfaces(opts.cfg or {net = {lan_cpueth = "wan",
					ports = {{idx = 1, ifname = "wan"}, {idx = 2, ifname = "lan2"}}}})
				io.stderr = orig_err
				lldp._uci, lldp._exec = nil, os.execute
				return changed, writes, commits, execs
			end

			local changed, writes, commits, execs = run("br-lan")
			assert_true(changed, "br-lan replaced")
			assert_eq(#writes, 1, "one write")
			assert_eq(writes[1][3], "interface", "the interface option")
			assert_eq(table.concat(writes[1][4], " "), "wan lan2", "as a list of the sockets")
			assert_eq(commits, 1, "committed")
			assert_eq(#execs, 1, "lldpd told")
			assert_contains(execs[1], "/etc/init.d/lldpd reload", "by its reload")

			for _, have in ipairs({"lan2 wan", {"wan", "lan2"}}) do
				changed, writes, commits, execs = run(have)
				assert_false(changed, "already listening there")
				assert_eq(#writes + commits + #execs, 0, "nothing written, committed or reloaded")
			end

			changed = run("wan lan2 lan9")
			assert_true(changed, "a list with a socket too many is narrowed as well")

			changed, writes, commits, execs = run(nil, {no_section = true})
			assert_false(changed, "no lldpd config: lldpd is not installed")
			assert_eq(#writes + commits + #execs, 0, "left alone")

			changed, writes, commits, execs = run(nil)
			assert_true(changed, "an unset list (every port) is narrowed too")

			changed, writes, commits, execs = run("br-lan", {refuse = true})
			assert_false(changed, "a refused commit is no change")
			assert_eq(#execs, 0, "and lldpd is not reloaded onto a setting that was not saved")

			-- The chassis id: from the identity netdev, lan_cpueth.
			for _, c in ipairs({false, "eth0", {"wan", "eth0"}}) do
				changed, writes, commits, execs = run("wan lan2", {cid = c})
				assert_true(changed, "cid_interface " .. tostring(c) .. " is set")
				assert_eq(#writes, 1, "one write")
				assert_eq(writes[1][3], "cid_interface", "the cid_interface option")
				assert_eq(writes[1][4], "wan", "to the identity netdev")
				assert_eq(commits .. #execs, "11", "committed and reloaded (lldpd restarts on it)")
			end
			changed, writes, commits, execs = run("br-lan", {cid = "eth0"})
			assert_eq(#writes .. commits .. #execs, "211", "both options, one commit, one reload")
			changed, writes, commits, execs = run("wan lan2", {cid = {"wan"}})
			assert_false(changed, "a one-entry list naming it is the same setting")
			-- swconfig (C5 shape): listens and identifies on the CPU netdev.
			changed, writes = run("eth1", {cid = false, cfg = {net = {lan_cpueth = "eth1",
				ports = {{idx = 1, swport = 1}}}}})
			assert_eq(#writes .. writes[1][3] .. writes[1][4], "1cid_interfaceeth1", "C5: eth1")
			-- The identity netdev, not just the first port lldpd listens on.
			changed, writes = run("lan2 wan", {cid = false, cfg = {net = {lan_cpueth = "wan",
				ports = {{idx = 1, ifname = "lan2"}, {idx = 2, ifname = "wan"}}}}})
			assert_eq(writes[1][4], "wan", "wan, though lan2 comes first")
			-- A name that is not a netdev name never reaches lldpd's command line.
			changed, writes = run("eth0", {cid = false, cfg = {net = {lan_cpueth = "-x",
				ports = {{idx = 1, ifname = "eth0"}}}}})
			assert_false(changed, "no usable identity netdev: cid_interface left alone")
		end
	},
	{
		name = "lldp: lldpd listens on the board's sockets, or on the CPU netdev of a switch",
		fn = function()
			local function w(cfg) return table.concat(lldp.wanted_interfaces(cfg), " ") end
			assert_eq(w({net = {lan_cpueth = "wan", ports = {
				{idx = 1, ifname = "wan"}, {idx = 2, ifname = "lan2"},
				{idx = 3, ifname = "lan3"}, {idx = 4, ifname = "wan"}}}}),
				"wan lan2 lan3", "DSA: each socket once")
			assert_eq(w({net = {lan_cpueth = "eth1", ports = {
				{idx = 1, swport = "lan1"}, {idx = 2, swport = "lan2"}}}}),
				"eth1", "swconfig: the CPU netdev the switch hands every socket to")
			assert_eq(w({net = {lan_cpueth = "eth1"}}), "eth1", "no port map: the management netdev")
			assert_eq(w({net = {lan_cpueth = "eth1", ports = {
				{idx = 1, ifname = "-x"}, {idx = 2, ifname = "eth0"}}}}),
				"eth0", "a name that is not a netdev name is dropped")
			assert_eq(w(nil), "", "no config: nothing")
		end
	},
	{
		name = "lldp: ensure_interfaces never narrows lldpd to a bridge",
		fn = function()
			-- lan_cpueth = "br-lan" and no socket netdevs in the map: the only
			-- candidate is the netdev lldpd hears nothing on, so its own list
			-- (every port, by default) stays.
			local o_uci, o_br, o_exec = lldp._uci, lldp._is_bridge, lldp._exec
			local wrote = false
			lldp._uci = {cursor = function() return {
				get = function(_, _, _, opt) return opt and nil or "lldpd" end,
				set = function() wrote = true end,
				commit = function() return true end,
			} end}
			lldp._is_bridge = function(n) return n == "br-lan" end
			lldp._exec = function() wrote = true end
			local sets = {}
			lldp._uci = {cursor = function() return {
				get = function(_, _, _, opt)
					if not opt then return "lldpd" end
					if opt == "cid_interface" then return "lan" end
					return nil
				end,
				set = function(_, _, _, opt, v) wrote = true; sets[opt] = v end,
				commit = function() return true end,
			} end}
			-- The installer's cid_interface (the UCI network name) stands.
			local ok, res = pcall(lldp.ensure_interfaces,
				{net = {lan_cpueth = "br-lan", lan_name = "lan"}})
			-- Without it the chassis id is still pinned to the identity
			-- netdev, and the interface list is still not narrowed.
			local ok2, res2 = pcall(lldp.ensure_interfaces, {net = {lan_cpueth = "br-lan"}})
			lldp._uci, lldp._is_bridge, lldp._exec = o_uci, o_br, o_exec
			if not ok then error(res, 0) end
			if not ok2 then error(res2, 0) end
			assert_false(res, "nothing changed")
			assert_true(res2, "the chassis id is set where the installer's is not")
			assert_eq(sets.cid_interface, "br-lan", "from the identity netdev")
			assert_nil(sets.interface, "the interface list is never narrowed to the bridge")
		end
	},
}
