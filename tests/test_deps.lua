-- Tests for openuf/hook/openuf-deps.sh (`openuf deps`): the way out for a
-- device that still has the discontinued Halo LuCI theme (--remove-theme),
-- and what --check no longer reports. The script is run for real under sh
-- against stubs on PATH: `uci` over a flat key=value file, `apk` over a list
-- of installed packages, and an `id` that says root. Nothing is installed.
-- Run from project root: lua tests/run_tests.lua

local cjson = require("cjson")

local SCRIPT = "openuf/hook/openuf-deps.sh"

local function sh(cmd)
	local p = io.popen(cmd .. " 2>&1; echo \"rc=$?\"")
	local out = p:read("*a")
	p:close()
	local rc = tonumber(out:match("rc=(%d+)%s*$"))
	return (out:gsub("rc=%d+%s*$", "")), rc
end

local function write(path, text)
	local f = assert(io.open(path, "w"))
	f:write(text)
	f:close()
end

local function read(path)
	local f = io.open(path)
	local text = f and f:read("*a") or ""
	if f then f:close() end
	return text
end

-- grep -F throughout: a UCI key is full of dots, and a section id such as
-- @switch_vlan[0] is a regex character class (docs/agents/installers.md).
local UCI_STUB = [[#!/bin/sh
F=$STUB_ROOT/uci
[ "$1" = -q ] && shift
case "$1" in
	get)    v=$(grep -F "$2=" "$F" | head -1); [ -n "$v" ] || exit 1; printf '%s\n' "${v#*=}" ;;
	set)    grep -vF "${2%%=*}=" "$F" > "$F.n"; printf '%s\n' "$2" >> "$F.n"; mv "$F.n" "$F" ;;
	delete) grep -vF "$2=" "$F" > "$F.n"; mv "$F.n" "$F" ;;
	show)   grep -F "$2." "$F" | sed "s/=\(.*\)/='\1'/" ;;
	commit) echo "$2" >> "$STUB_ROOT/commits" ;;
esac
exit 0
]]

-- `apk add luci-theme-bootstrap` succeeds only when the scratch root has a
-- file named feed-has-bootstrap, and then puts the theme's templates down as
-- the real package would.
local APK_STUB = [[#!/bin/sh
I=$STUB_ROOT/installed
case "$1" in
	list)
		[ "$2" = -I ] || exit 0
		grep -qxF "$3" "$I" && echo "$3-1.1.0-r1 noarch {feed} (Apache-2.0) [installed]"
		exit 0 ;;
	del)
		[ -f "$STUB_ROOT/del-fails" ] && { echo "ERROR: database is locked"; exit 1; }
		grep -vxF "$2" "$I" > "$I.n"; mv "$I.n" "$I"
		echo "$2" >> "$STUB_ROOT/deleted" ;;
	add)
		[ "$2" = luci-theme-bootstrap ] && [ -f "$STUB_ROOT/feed-has-bootstrap" ] || { echo "ERROR: unable to select packages"; exit 1; }
		mkdir -p "$STUB_ROOT/themes/bootstrap" && : > "$STUB_ROOT/themes/bootstrap/header.ut"
		echo "$2" >> "$I" ;;
esac
exit 0
]]

-- A scratch device: `media` is luci.main.mediaurlbase, `themes` the template
-- directories that exist, `installed` the package list.
local function device(media, themes, installed)
	local root = os.tmpname()
	os.remove(root)
	sh("mkdir -p " .. root .. "/bin " .. root .. "/themes")
	write(root .. "/bin/uci", UCI_STUB)
	write(root .. "/bin/apk", APK_STUB)
	write(root .. "/bin/id", "#!/bin/sh\necho 0\n")
	sh("chmod +x " .. root .. "/bin/uci " .. root .. "/bin/apk " .. root .. "/bin/id")
	local uci = {"luci.main.mediaurlbase=" .. media}
	for _, t in ipairs(themes) do
		sh("mkdir -p " .. root .. "/themes/" .. t .. " && : > " .. root .. "/themes/" .. t .. "/header.ut")
	end
	uci[#uci + 1] = "luci.themes.Bootstrap=/luci-static/bootstrap"
	uci[#uci + 1] = "luci.themes.Halo=/luci-static/halo"
	uci[#uci + 1] = "luci.themes.HaloDark=/luci-static/halo-dark"
	uci[#uci + 1] = "luci.themes.HaloLight=/luci-static/halo-light"
	write(root .. "/uci", table.concat(uci, "\n") .. "\n")
	write(root .. "/installed", table.concat(installed, "\n") .. (#installed > 0 and "\n" or ""))
	local function run(args)
		return sh("STUB_ROOT=" .. root .. " PATH=" .. root .. "/bin:$PATH OPENUF_THEME_TPL=" .. root .. "/themes"
			.. " sh " .. SCRIPT .. " " .. args)
	end
	return run, root, function() sh("rm -rf " .. root) end
end

local function have_script()
	local f = io.open(SCRIPT)
	if f then f:close() end
	return f ~= nil
end

local function media_of(root)
	return read(root .. "/uci"):match("luci%.main%.mediaurlbase=([^\n]*)")
end

return {
	{
		-- The theme's uci-defaults made it the active theme; a removal that
		-- left mediaurlbase alone would leave LuCI with nothing to render.
		name = "deps: --remove-theme points LuCI at Bootstrap before it removes the Halo theme",
		fn = function()
			if not have_script() then return end
			local run, root, done = device("/luci-static/halo-dark", {"bootstrap", "halo"}, {"luci-theme-halo"})
			local out, rc = run("--remove-theme")
			local media, uci, deleted = media_of(root), read(root .. "/uci"), read(root .. "/deleted")
			done()
			assert_eq(rc, 0, "succeeds: " .. out)
			assert_eq(media, "/luci-static/bootstrap", "the pinned dark variant counts as Halo too")
			assert_eq(deleted, "luci-theme-halo\n", "the package is removed, and nothing else")
			assert_true(uci:find("Halo", 1, true) == nil, "its three entries leave LuCI's theme list")
			assert_true(uci:find("luci.themes.Bootstrap=", 1, true) ~= nil, "Bootstrap's entry stays")
		end
	},
	{
		name = "deps: --remove-theme leaves another theme the user chose as it is",
		fn = function()
			if not have_script() then return end
			local run, root, done = device("/luci-static/material", {"bootstrap", "material", "halo"}, {"luci-theme-halo"})
			local out, rc = run("--remove-theme")
			local media, deleted = media_of(root), read(root .. "/deleted")
			done()
			assert_eq(rc, 0, "succeeds: " .. out)
			assert_eq(media, "/luci-static/material", "not Halo, so not ours to change")
			assert_eq(deleted, "luci-theme-halo\n", "the package is removed")
		end
	},
	{
		-- Refuse rather than guess: with no other theme on the disk and none
		-- to install, the theme that works stays.
		name = "deps: --remove-theme refuses when LuCI would be left without a theme",
		fn = function()
			if not have_script() then return end
			local run, root, done = device("/luci-static/halo", {"halo"}, {"luci-theme-halo"})
			local out, rc = run("--remove-theme")
			local media, deleted = media_of(root), read(root .. "/deleted")
			done()
			assert_true(rc ~= 0, "fails")
			assert_true(out:find("no other theme", 1, true) ~= nil, "and says why: " .. out)
			assert_eq(media, "/luci-static/halo", "LuCI still uses the theme that is there")
			assert_eq(deleted, "", "nothing was removed")
		end
	},
	{
		name = "deps: --remove-theme installs Bootstrap first where the feed has it and no theme is left",
		fn = function()
			if not have_script() then return end
			local run, root, done = device("/luci-static/halo", {"halo"}, {"luci-theme-halo"})
			write(root .. "/feed-has-bootstrap", "")
			local out, rc = run("--remove-theme")
			local media, deleted = media_of(root), read(root .. "/deleted")
			done()
			assert_eq(rc, 0, "succeeds: " .. out)
			assert_eq(media, "/luci-static/bootstrap", "on the theme it just installed")
			assert_eq(deleted, "luci-theme-halo\n", "then the removal")
		end
	},
	{
		name = "deps: --remove-theme puts LuCI back on Halo when the package manager refuses the removal",
		fn = function()
			if not have_script() then return end
			local run, root, done = device("/luci-static/halo", {"bootstrap", "halo"}, {"luci-theme-halo"})
			write(root .. "/del-fails", "")
			local out, rc = run("--remove-theme")
			local media, uci = media_of(root), read(root .. "/uci")
			done()
			assert_true(rc ~= 0, "fails")
			assert_true(out:find("database is locked", 1, true) ~= nil, "with the manager's own words: " .. out)
			assert_eq(media, "/luci-static/halo", "the theme is still installed, so it is still the active one")
			assert_true(uci:find("luci.themes.Halo=", 1, true) ~= nil, "and still in the list")
		end
	},
	{
		name = "deps: --remove-theme changes nothing where the theme is not installed",
		fn = function()
			if not have_script() then return end
			local run, root, done = device("/luci-static/bootstrap", {"bootstrap"}, {})
			local before = read(root .. "/uci")
			local out, rc = run("--remove-theme")
			local after, commits = read(root .. "/uci"), read(root .. "/commits")
			done()
			assert_eq(rc, 0, "succeeds: " .. out)
			assert_true(out:find("nothing to do", 1, true) ~= nil, "and says so")
			assert_eq(after, before, "LuCI's configuration is untouched")
			assert_eq(commits, "", "nothing committed")
		end
	},
	{
		-- A package database that lost the theme (a sysupgrade without its
		-- files, a manual delete) leaves mediaurlbase on a missing theme.
		name = "deps: --remove-theme repairs a LuCI that points at a Halo that is already gone",
		fn = function()
			if not have_script() then return end
			local run, root, done = device("/luci-static/halo", {"bootstrap"}, {})
			local out, rc = run("--remove-theme")
			local media, uci = media_of(root), read(root .. "/uci")
			done()
			assert_eq(rc, 0, "succeeds: " .. out)
			assert_eq(media, "/luci-static/bootstrap", "back on a theme that exists")
			assert_true(uci:find("Halo", 1, true) == nil, "the dead entries are gone")
		end
	},
	{
		-- The overview page read a "theme" member until 2027-01-01, and an
		-- older setup.sh passed --no-theme: neither may break on this script.
		name = "deps: --check reports no theme any more, and --no-theme is still accepted",
		fn = function()
			if not have_script() then return end
			local run, _, done = device("/luci-static/halo", {"bootstrap", "halo"}, {"luci-theme-halo"})
			local out, rc = run("--no-theme --check")
			done()
			assert_eq(rc, 0, "an option from before the theme was discontinued is not an error: " .. out)
			local d = cjson.decode(out)
			assert_eq(d.theme, nil, "no theme member")
			assert_eq(type(d.packages), "table", "the rest of the report is intact")
			assert_eq(type(d.ok), "boolean", "ok closes the object")
		end
	},
}
