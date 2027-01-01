-- Tests for openuf/hook/openuf-airview.sh (`openuf airview`): what it reports,
-- what it refuses, and what an install and a removal leave behind. The script
-- is run for real under sh against a scratch root (OPENUF_AIRVIEW_ROOT) with
-- a package file handed in (OPENUF_AIRVIEW_FILE, so nothing is fetched) and a
-- stub `apk` first in PATH that "installs" it. Nothing touches the machine.
-- Run from project root: lua tests/run_tests.lua

local cjson = require("cjson")

local SCRIPT = "openuf/hook/openuf-airview.sh"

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

-- A scratch device: openUF "installed" as a package with a plugin loader that
-- has the callbacks (or not), an init script that logs, and an `apk` whose
-- `add` puts the helper, the source script and the plugin where the real
-- package does and whose `del` takes them away.
local function device(opts)
	opts = opts or {}
	local root = os.tmpname()
	os.remove(root)
	sh("mkdir -p " .. root .. "/tmp " .. root .. "/etc/openuf " .. root .. "/etc/init.d "
		.. root .. "/usr/lib/openuf " .. root .. "/bin")
	write(root .. "/usr/lib/openuf/inform.lua", "")
	write(root .. "/usr/lib/openuf/plugins.lua",
		opts.old_openuf and "local M = {}\nreturn M\n" or "local M = {}\nfunction M.inform() end\nreturn M\n")
	write(root .. "/etc/openwrt_release", "DISTRIB_RELEASE='25.12.7'\nDISTRIB_ARCH='aarch64_cortex-a53'\n")
	write(root .. "/etc/init.d/openuf", "#!/bin/sh\necho \"$1\" >> " .. root .. "/openuf.log\n")
	write(root .. "/pkg.apk", "package")
	write(root .. "/bin/apk", "#!/bin/sh\necho \"apk $*\" >> " .. root .. "/apk.log\n"
		.. "case \"$1\" in\n"
		.. "add) mkdir -p " .. root .. "/usr/bin " .. root .. "/usr/libexec/openuf-airview " .. root .. "/usr/share/openuf-airview\n"
		.. "  printf '#!/bin/sh\\necho openuf-rtc 0.1.0 test\\n' > " .. root .. "/usr/bin/openuf-rtc\n"
		.. "  chmod +x " .. root .. "/usr/bin/openuf-rtc\n"
		.. "  echo source > " .. root .. "/usr/libexec/openuf-airview/source\n"
		.. (opts.broken_package and "" or ("  echo 'return {name=\"airview\",api=1}' > " .. root .. "/usr/share/openuf-airview/airview.lua\n"))
		.. "  ;;\n"
		.. "del) rm -f " .. root .. "/usr/bin/openuf-rtc " .. root .. "/usr/share/openuf-airview/airview.lua ;;\n"
		.. "esac\n")
	sh("chmod +x " .. root .. "/etc/init.d/openuf " .. root .. "/bin/apk")
	local function run(args, no_file)
		return sh("PATH=" .. root .. "/bin:$PATH OPENUF_AIRVIEW_ROOT=" .. root
			.. (no_file and "" or (" OPENUF_AIRVIEW_FILE=" .. root .. "/pkg.apk"))
			.. " sh " .. SCRIPT .. " " .. args)
	end
	return root, run
end

return {
	{
		name = "airview hook: --status on a device without it is idle and names the device's package",
		fn = function()
			local root, run = device()
			local st = cjson.decode(run("--status"))
			sh("rm -rf " .. root)
			assert_eq(st.state, "idle", "no install has run")
			assert_eq(st.installed, false, "not installed")
			assert_eq(st.helper, false, "no helper")
			assert_eq(st.plugin, false, "no plugin")
			assert_eq(st.enabled, false, "not enabled")
			assert_eq(st.supported, true, "this openUF has the callbacks")
			assert_eq(st.test_source, false, "no test source")
			assert_eq(st.radios, 0, "no radio to measure")
			assert_eq(st.arch, "aarch64_cortex-a53", "the architecture a package is picked by")
			assert_eq(st.series, "25.12", "and the release series")
			assert_contains(st.pinned, "v", "the release it would install")
		end
	},
	{
		name = "airview hook: an install adds the package, places and enables the plugin, restarts openUF once",
		fn = function()
			local root, run = device()
			write(root .. "/etc/openuf/plugins.enabled", "rrb-unifi")   -- no trailing newline
			local out = run("--install")
			local st = cjson.decode(run("--status"))
			local enabled = read(root .. "/etc/openuf/plugins.enabled")
			local plugin = read(root .. "/etc/openuf/plugins/airview.lua")
			local restarted = read(root .. "/openuf.log")
			local apk = read(root .. "/apk.log")
			run("--install")
			local restarted2 = read(root .. "/openuf.log")
			local enabled2 = read(root .. "/etc/openuf/plugins.enabled")
			sh("rm -rf " .. root)
			assert_contains(out, "done", "finished")
			assert_contains(apk, "apk add --allow-untrusted " .. root .. "/pkg.apk", "the package file went to apk")
			assert_eq(st.state, "done", "status: done")
			assert_eq(st.installed, true, "and installed")
			assert_eq(st.version, "0.1.0", "the helper's version")
			assert_contains(plugin, "airview", "the shipped plugin was placed")
			assert_eq(enabled, "rrb-unifi\nairview\n", "enabled on its own line, the other kept")
			assert_eq(restarted, "restart\n", "openUF restarted once for the plugin")
			assert_eq(restarted2, "restart\n", "a second run restarts nothing")
			assert_eq(enabled2, enabled, "and adds no second line")
		end
	},
	{
		-- On an openUF without the callbacks the plugin would load and do
		-- nothing, which looks like a broken install.
		name = "airview hook: an openUF without the plugin callbacks is refused before anything is installed",
		fn = function()
			local root, run = device({old_openuf = true})
			local out = run("--install")
			local st = cjson.decode(run("--status"))
			local apk = read(root .. "/apk.log")
			sh("rm -rf " .. root)
			assert_contains(out, "update openUF first", "said why")
			assert_eq(st.state, "failed", "failed")
			assert_eq(st.step, "check", "at the check")
			assert_eq(st.supported, false, "and the status says so too")
			assert_nil(apk, "the package manager never ran")
		end
	},
	{
		name = "airview hook: a package that does not bring the plugin leaves nothing enabled",
		fn = function()
			local root, run = device({broken_package = true})
			local out = run("--install")
			local enabled = read(root .. "/etc/openuf/plugins.enabled")
			local restarted = read(root .. "/openuf.log")
			sh("rm -rf " .. root)
			assert_contains(out, "did not bring", "said what is missing")
			assert_nil(enabled, "nothing enabled")
			assert_nil(restarted, "openUF not restarted")
		end
	},
	{
		-- The download itself, with a stub uclient-fetch: the release's JSON
		-- names each file's API address, and the package and its checksum
		-- must come from there, because github.com is the host OpenWrt's
		-- client often cannot reach (here it always "times out").
		name = "airview hook: the package and its checksum are fetched through the API addresses in the release",
		fn = function()
			local root, run = device()
			local name = "openuf-airview-" .. read(SCRIPT):match("\nAIRVIEW_TAG=v([%d.]+)\n") .. "-25.12-aarch64_cortex-a53.apk"
			local sum = sh("openssl dgst -sha256 " .. root .. "/pkg.apk"):match("(%x+)%s*$")
			write(root .. "/release.json", cjson.encode({assets = {
				{name = name, url = "https://api.test/assets/1"},
				{name = name .. ".sha256", url = "https://api.test/assets/2"},
			}}))
			write(root .. "/sum", sum .. "\n")
			write(root .. "/bin/uclient-fetch", "#!/bin/sh\n"
				.. "for a in \"$@\"; do case \"$a\" in http*) url=$a ;; esac; prev2=$prev; prev=$a; done\n"
				.. "out=; while [ $# -gt 0 ]; do [ \"$1\" = -O ] && out=$2; shift; done\n"
				.. "echo \"$url\" >> " .. root .. "/fetch.log\n"
				.. "case \"$url\" in\n"
				.. "  *releases/tags/*) cp " .. root .. "/release.json \"$out\" ;;\n"
				.. "  https://api.test/assets/1) cp " .. root .. "/pkg.apk \"$out\" ;;\n"
				.. "  https://api.test/assets/2) cp " .. root .. "/sum \"$out\" ;;\n"
				.. "  *) exit 4 ;;\n"
				.. "esac\n")
			sh("chmod +x " .. root .. "/bin/uclient-fetch")
			local out = run("--install", true)
			local st = cjson.decode(run("--status", true))
			local fetched = read(root .. "/fetch.log") or ""
			sh("rm -rf " .. root)
			assert_contains(out, "checksum ok", "the checksum was compared")
			assert_eq(st.installed, true, "installed from the download")
			assert_contains(fetched, "https://api.test/assets/1", "the package came from its API address")
			assert_nil(fetched:find("https://github.com/", 1, true), "github.com was never needed")
		end
	},
	{
		name = "airview hook: a snapshot build has no package and is told so without a download",
		fn = function()
			local root, run = device()
			write(root .. "/etc/openwrt_release", "DISTRIB_RELEASE='SNAPSHOT'\nDISTRIB_ARCH='x86_64'\n")
			local out = run("--install", true)
			sh("rm -rf " .. root)
			assert_contains(out, "not a numbered OpenWrt release", "said why")
		end
	},
	{
		name = "airview hook: --remove takes its own line and files, keeps the other plugin, restarts openUF",
		fn = function()
			local root, run = device()
			write(root .. "/etc/openuf/plugins.enabled", "# mine\nrrb-unifi\n")
			run("--install")
			local out = run("--remove")
			local enabled = read(root .. "/etc/openuf/plugins.enabled")
			local plugin = read(root .. "/etc/openuf/plugins/airview.lua")
			local restarted = read(root .. "/openuf.log")
			local apk = read(root .. "/apk.log")
			local st = cjson.decode(run("--status"))
			sh("rm -rf " .. root)
			assert_contains(out, "airview removed", "said so")
			assert_eq(enabled, "# mine\nrrb-unifi\n", "only its own line went")
			assert_nil(plugin, "the plugin file is gone")
			assert_eq(restarted, "restart\nrestart\n", "one restart for the install, one for the removal")
			assert_contains(apk, "apk del openuf-airview", "the package was removed")
			assert_eq(st.installed, false, "status: not installed")
			assert_eq(st.state, "idle", "and no stale result")
		end
	},
	{
		name = "airview hook: a radio counts as measurable only with the capture file and airview's reader",
		fn = function()
			local root, run = device()
			sh("mkdir -p " .. root .. "/sys/kernel/debug/ieee80211/phy0/mt76 "
				.. root .. "/sys/kernel/debug/ieee80211/phy1/mt76 "
				.. root .. "/sys/kernel/debug/ieee80211/phy2 " .. root .. "/usr/libexec/openuf-airview")
			write(root .. "/sys/kernel/debug/ieee80211/phy0/mt76/icap", "")
			write(root .. "/sys/kernel/debug/ieee80211/phy1/mt76/icap", "")
			-- the patched driver alone: nothing reads it
			local before = cjson.decode(run("--status"))
			write(root .. "/usr/libexec/openuf-airview/icap", "#!/bin/sh\n")
			sh("chmod +x " .. root .. "/usr/libexec/openuf-airview/icap")
			local after = cjson.decode(run("--status"))
			sh("rm -rf " .. root)
			assert_eq(before.radios, 0, "no reader, no radio")
			assert_eq(after.radios, 2, "the two phys with the file, not the third")
		end
	},
	{
		name = "airview hook: without openUF installed nothing is attempted",
		fn = function()
			local root, run = device()
			os.remove(root .. "/usr/lib/openuf/inform.lua")
			local out = run("--install")
			local apk = read(root .. "/apk.log")
			sh("rm -rf " .. root)
			assert_contains(out, "openUF is not installed", "said so")
			assert_nil(apk, "the package manager never ran")
		end
	},
	{
		-- The hook greps the installed plugins.lua for the callback; this
		-- tree's loader must keep matching, or every install is refused.
		name = "airview hook: this tree's plugin loader is one the hook accepts",
		fn = function()
			assert_true(read("openuf/plugins.lua"):find("M%.inform") ~= nil, "plugins.lua defines M.inform")
		end
	},
}
