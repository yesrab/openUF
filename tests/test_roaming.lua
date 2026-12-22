-- Tests for openuf/hook/openuf-roaming.sh (`openuf roaming`): what it reports
-- about an rrb-unifi install, what it refuses, and what an install leaves
-- behind. The script is run for real under sh against a scratch root and an
-- unpacked tree (OPENUF_ROAMING_DIR, so nothing is fetched) whose
-- rrb-unifi-setup is a stub. Nothing is installed on the machine.
-- Run from project root: lua tests/run_tests.lua

local cjson = require("cjson")

local SCRIPT = "openuf/hook/openuf-roaming.sh"
local FIX = "tests/fixtures/rrb-unifi/"

local function sh(cmd)
	local p = io.popen(cmd .. " 2>&1")
	local out = p:read("*a")
	p:close()
	return out
end

local function read(path)
	local f = io.open(path, "r")
	if not f then return nil end
	local s = f:read("*a")
	f:close()
	return s
end

local function write(path, text)
	local f = assert(io.open(path, "w"))
	f:write(text)
	f:close()
end

-- A scratch device with openUF "installed" as a package, and an rrb-unifi
-- tree holding `plugin` (a path to copy, or text). The tree's installer stub
-- does what the real one's visible half does: puts the tool and the init
-- script in place.
local function device(plugin_path)
	local root = os.tmpname()
	os.remove(root)
	sh("mkdir -p " .. root .. "/run " .. root .. "/etc " .. root .. "/sbin " .. root .. "/initd "
		.. root .. "/pkg " .. root .. "/tar " .. root .. "/src/openuf-plugin")
	write(root .. "/pkg/inform.lua", "")
	for _, f in ipairs({"rrb-unifi.uc", "rrb-unifi.init", "rrb-unifi.config"}) do
		write(root .. "/src/" .. f, "")
	end
	sh("cp " .. (plugin_path or (FIX .. "rrb-unifi.lua")) .. " " .. root .. "/src/openuf-plugin/rrb-unifi.lua")
	write(root .. "/src/rrb-unifi-setup", "#!/bin/sh\nVERSION=1.5.1\n"
		.. "[ \"$1\" = install ] || exit 0\n"
		.. "cp \"$0\" " .. root .. "/sbin/rrb-unifi-setup && chmod +x " .. root .. "/sbin/rrb-unifi-setup\n"
		.. "printf '#!/bin/sh\\n[ \"$1\" = running ] && exit 1\\necho \"$1\" >> " .. root .. "/svc.log\\n' > "
		.. root .. "/initd/rrb-unifi && chmod +x " .. root .. "/initd/rrb-unifi\n"
		.. "echo tool-ran\n")
	write(root .. "/initd/openuf", "#!/bin/sh\necho \"$1\" >> " .. root .. "/openuf.log\n")
	sh("chmod +x " .. root .. "/initd/openuf")
	local function run(args, env)
		return sh((env or "") .. " OPENUF_ROAMING_RUN=" .. root .. "/run OPENUF_ROAMING_STATE_DIR=" .. root .. "/etc"
			.. " OPENUF_ROAMING_SBIN=" .. root .. "/sbin OPENUF_ROAMING_INITD=" .. root .. "/initd"
			.. " OPENUF_ROAMING_PKG_DIR=" .. root .. "/pkg OPENUF_ROAMING_TAR_DIR=" .. root .. "/tar"
			.. " OPENUF_ROAMING_DIR=" .. root .. "/src sh " .. SCRIPT .. " " .. args)
	end
	return root, run
end

return {
	{
		-- One pin, three places: the fixture the suite runs the plugin of,
		-- setup.sh, and this script. tools/rrb-unifi-compat.sh --bump moves
		-- all three; a hand edit that moves one fails here.
		name = "roaming: the script's pin is setup.sh's and the fixture's",
		fn = function()
			local ver = read(FIX .. "VERSION")
			local tag = ver:match("^(v[%d.]+)\n")
			local sha = ver:match("\n(%x+)  openuf%-plugin/rrb%-unifi%.lua")
			local script, setup = read(SCRIPT), read("setup.sh")
			assert_eq(script:match("\nRRB_TAG=(v[%d.]+)\n"), tag, "the script's tag")
			assert_eq(script:match("\nRRB_PLUGIN_SHA256=(%x+)\n"), sha, "the script's checksum")
			assert_eq(setup:match("\nRRB_UNIFI_PINNED_TAG=(v[%d.]+)\n"), tag, "setup.sh's tag")
			assert_eq(setup:match("\nRRB_UNIFI_PLUGIN_SHA256=(%x+)\n"), sha, "setup.sh's checksum")
		end
	},
	{
		name = "roaming: --status on a device without rrb-unifi is idle and says nothing is installed",
		fn = function()
			local root, run = device()
			local st = cjson.decode(run("--status"))
			sh("rm -rf " .. root)
			assert_eq(st.state, "idle", "no install has run")
			assert_eq(st.installed, false, "not installed")
			assert_eq(st.translator, false, "no translator")
			assert_eq(st.plugin, false, "no plugin")
			assert_eq(st.enabled, false, "not enabled")
			assert_eq(st.pinned, "v1.5.1", "the release it would install")
		end
	},
	{
		name = "roaming: --status calls a vanished install failed, and a commented-out plugin line is not enabled",
		fn = function()
			local root, run = device()
			write(root .. "/run/openuf-roaming.status",
				"state=running\nstep=install\nmessage=running rrb-unifi-setup install\npid=999999\nat=1\n")
			write(root .. "/run/openuf-roaming.log", 'line "one"\nline\ttwo\n')
			write(root .. "/etc/plugins.enabled", "# rrb-unifi\n")
			local st = cjson.decode(run("--status"))
			sh("rm -rf " .. root)
			assert_eq(st.state, "failed", "the installer is gone")
			assert_contains(st.message, "during: install", "and where it stopped")
			assert_eq(st.log, 'line "one"\nline\ttwo', "the log survives the JSON")
			assert_eq(st.enabled, false, "a comment enables nothing")
		end
	},
	{
		name = "roaming: a plugin that is not the pinned one is refused and nothing is installed",
		fn = function()
			local other = os.tmpname()
			write(other, "return { api = 1, name = 'rrb-unifi' }\n")
			local root, run = device(other)
			local out = run("--install")
			local st = cjson.decode(run("--status"))
			local tool = read(root .. "/sbin/rrb-unifi-setup")
			local plugin = read(root .. "/etc/plugins/rrb-unifi.lua")
			sh("rm -rf " .. root .. " " .. other)
			assert_contains(out, "not the one this openUF was checked against", "said why")
			assert_eq(st.state, "failed", "the status says failed")
			assert_eq(st.step, "check", "at the check")
			assert_nil(tool, "the project's installer never ran")
			assert_nil(plugin, "no plugin was placed")
		end
	},
	{
		name = "roaming: an install runs the project's tool, places and enables the plugin, restarts openUF",
		fn = function()
			local root, run = device()
			write(root .. "/etc/plugins.enabled", "other-plugin")   -- no trailing newline
			local out = run("--install")
			local st = cjson.decode(run("--status"))
			local enabled = read(root .. "/etc/plugins.enabled")
			local plugin = read(root .. "/etc/plugins/rrb-unifi.lua")
			local restarted = read(root .. "/openuf.log")
			local svc = read(root .. "/svc.log")
			-- A second run changes nothing and restarts nothing.
			run("--install")
			local restarted2 = read(root .. "/openuf.log")
			local enabled2 = read(root .. "/etc/plugins.enabled")
			sh("rm -rf " .. root)
			assert_contains(out, "tool-ran", "rrb-unifi-setup install ran")
			assert_eq(st.state, "done", "finished")
			assert_eq(st.installed, true, "and reported installed")
			assert_eq(st.version, "1.5.1", "the tool's version")
			assert_eq(plugin, read(FIX .. "rrb-unifi.lua"), "the pinned plugin, byte for byte")
			assert_eq(enabled, "other-plugin\nrrb-unifi\n", "enabled on its own line, the other kept")
			assert_eq(restarted, "restart\n", "openUF restarted once for the plugin")
			assert_eq(svc, "start\n", "the translator started")
			assert_eq(restarted2, "restart\n", "no second restart")
			assert_eq(enabled2, enabled, "no second line")
		end
	},
	{
		name = "roaming: without openUF installed nothing is attempted",
		fn = function()
			local root, run = device()
			os.remove(root .. "/pkg/inform.lua")
			local out = run("--install")
			local tool = read(root .. "/sbin/rrb-unifi-setup")
			sh("rm -rf " .. root)
			assert_contains(out, "openUF is not installed", "said so")
			assert_nil(tool, "the tool never ran")
		end
	},
}
