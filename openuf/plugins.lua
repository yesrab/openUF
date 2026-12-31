-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
	plugins.lua -- opt-in third-party extensions to the per-VAP UCI options.

	The hook, its `api = 1` contract and its guard rails are jonasevcik/openUF's
	(8287ecf and 9159efd, 2026-10-25/28), taken as they are so that a plugin
	written for upstream runs here unchanged -- d-malinowski's rrb-unifi plugin
	(https://github.com/d-malinowski/unifi-openwrt-roaming, openuf-plugin/) is
	the first one on real hardware, and the reason this tree carries no
	802.11r translator of its own any more. This tree adds one thing: the
	plugin list may also come from UCI (`openuf.main`, `list plugin 'name'`,
	through uciconf.lua), and M.list() reports every requested plugin's load
	state for the LuCI pages.

	openUF cannot carry every interoperability recipe, and some depend on
	software that changes the stock OpenWrt install (daemons, extra netdevs).
	A plugin lets such a recipe live in its own project and be switched on per
	device, while openUF itself stays what ships on a clean OpenWrt.

	Off by default. conf.lua's `config.plugins = {"name", ...}` (or the UCI
	list) is an explicit allowlist: nothing in the plugin directory is loaded
	unless it is named. With the list empty or absent, apply_config's output
	is unchanged.

	A plugin is /etc/openuf/plugins/<name>.lua, which returns

	    return {
	        name = "name",
	        api  = 1,
	        vap_options = function(extra, vap, ctx) ... end,
	    }

	vap_options runs once per VAP in ucihelper.apply_config, after every
	built-in option has been put in `extra` and before wlan_add writes it. It
	edits `extra` (UCI option -> string | list of strings | ctx.DELETE) and
	may override what openUF set, mobility_domain for instance. `vap` is a copy
	of the parsed controller VAP without its passphrase. `ctx` carries:

	    ctx.DELETE            the "remove this option" sentinel
	    ctx.bssid(radio,ssid) this VAP's live BSSID, or nil
	    ctx.cursor()          a UCI cursor for reading other configs
	    ctx.read_file(path)   file contents or nil
	    ctx.util              {bit (band/bor/... table), is_mac, valid_ifname, read_file}
	    ctx.log(msg)          a line in the system log, prefixed with the name

	Guard rails. A plugin that fails to load, has another `api`, raises, or
	returns a bad edit is logged and skipped; the VAP is provisioned without
	its contribution and the push goes on. An edit is all-or-nothing per VAP.
	An option name must be [A-Za-z0-9_]+ (libuci drops anything else
	silently), and a plugin may not touch the section's identity (device,
	mode, ssid, encryption, network, key) or the openuf_* stamps that drive
	openUF's own enforcement.

	No teardown is needed: apply_config rebuilds every openuf_ section from
	scratch on each push (wlan_clear), so dropping a plugin from the list
	drops its options with the next push.

	A plugin is arbitrary Lua running as root, exactly as conf.lua is. This
	module is a hook, not a sandbox.

	Two optional callbacks are this tree's own (2027-01-01), additive under
	the same `api = 1` as the contract allows, so an upstream plugin is
	unaffected and a plugin that has them still loads on an openUF that
	does not call them:

	    cmd    = function(name, msg, ctx)  -> true when the plugin took it
	    inform = function(ctx)             -> {fields=, fw_caps=, scan_radio_caps2=}

	They exist for one kind of feature: a controller function whose device
	half is a separate program (the first is the Spectrum Analyzer, a WebRTC
	stream the controller only brokers with `build-ssh-session` and friends).
	openUF itself can neither run that program nor tell whether it is
	installed, so it cannot claim the capability bit; the plugin that brings
	the program can do both. See M.cmd and M.inform for the limits.
]]--

local M = {}
local util = package.loaded["openuf.util"]
	or assert(loadfile("util.lua") or loadfile("openuf/util.lua"))()

M.API = 1
M.DIR = "/etc/openuf/plugins"
-- Second opt-in source beside conf.lua / UCI: one plugin name per line, `#`
-- starts a comment. An installer edits this, never the user's conf.lua.
M.LIST = "/etc/openuf/plugins.enabled"

-- Injectable seams.
M._read_file = util.read_file
M._log = function(msg) io.stderr:write("openuf: plugin " .. msg .. "\n") end

-- Options a plugin may not set: the section's identity, which wlan_add writes
-- before `extra`, and openUF's own stamps (openuf_*).
local RESERVED = {
	device = true, mode = true, ssid = true, encryption = true,
	network = true, key = true,
}

-- Load plugin `name`: its table, or nil and the reason. Cached per process, so
-- a changed plugin file takes a restart (as conf.lua does).
local loaded = {}

function M._load(name)
	local path = M.DIR .. "/" .. name .. ".lua"
	local src = M._read_file(path)
	if not src then return nil, "cannot read " .. path end
	local chunk, err = (loadstring or load)(src, "=" .. path)
	if not chunk then return nil, err end
	local ok, mod = pcall(chunk)
	if not ok then return nil, tostring(mod) end
	return mod
end

-- Forget what has been loaded (tests).
function M._reset() loaded = {} end

-- Why `name` could not be loaded, remembered beside the load result so that
-- M.list can say it without a second attempt.
local reasons = {}

local function get(name)
	if loaded[name] == nil then
		local mod, err
		if not tostring(name):match("^[%w_%-]+$") then
			err = "invalid plugin name"
		else
			mod, err = M._load(name)
		end
		if mod ~= nil and type(mod) ~= "table" then
			mod, err = nil, "did not return a table"
		end
		if mod and mod.api ~= M.API then
			mod, err = nil, string.format("api %s, this openUF speaks api %d",
				tostring(mod.api), M.API)
		end
		if mod and type(mod.vap_options) ~= "function" then
			mod, err = nil, "has no vap_options function"
		end
		if not mod then
			M._log(string.format("%s: not loaded: %s", tostring(name), tostring(err)))
		end
		loaded[name] = mod or false
		reasons[name] = (not mod) and tostring(err) or nil
	end
	return loaded[name] or nil
end

-- The plugin names asked for: conf.lua's (or UCI's) list first, then M.LIST's
-- lines. A name listed twice appears once.
local function names_of(cfg)
	local names = cfg and cfg.config and cfg.config.plugins
	local all = {}
	if type(names) == "table" then
		for _, n in ipairs(names) do all[#all + 1] = n end
	elseif names ~= nil then
		M._log("config.plugins must be a list of names; ignored")
	end
	local text = M._read_file(M.LIST)
	if text then
		for raw in text:gmatch("[^\r\n]+") do
			local line = raw:gsub("#.*", ""):match("^%s*(.-)%s*$")
			if line ~= "" then all[#all + 1] = line end
		end
	end
	return all
end

-- The answer to M.enabled, cached for the length of one config push.
--
-- vap_options is called once per VAP, and every call walked names_of again --
-- which opens /etc/openuf/plugins.enabled -- BEFORE the `#list == 0` early
-- return, so an install with no plugins at all (every install, until someone
-- drops a file in) paid one file open per WLAN per push for a list that is
-- always empty. The list cannot change mid-push: conf.lua is read at startup
-- and _reconcile_plugins has already fingerprinted the files.
--
-- Deliberately NOT nest-safe the way ucihelper.begin_pass is: there is one
-- caller (apply_config's VAP loop) and begin_pass drops the cache on entry, so
-- a pass left open by a raise inside the loop cannot serve a stale list to the
-- next push. Outside a pass every call re-reads, which keeps the test suite's
-- per-test _read_file stubs independent of one another.
M._pass = false
M._pass_list = nil
function M.begin_pass() M._pass, M._pass_list = true, nil end
function M.end_pass()   M._pass, M._pass_list = false, nil end

-- The enabled plugins, in order. A name listed twice runs once.
function M.enabled(cfg)
	-- Keyed on the cfg table itself, not just on the pass: a caller that
	-- opened a pass and then asked about a different config gets a real
	-- answer rather than the first one.
	if M._pass and M._pass_list and M._pass_list.cfg == cfg then
		return M._pass_list.list
	end
	local out, seen = {}, {}
	for _, name in ipairs(names_of(cfg)) do
		if not seen[name] then
			seen[name] = true
			local mod = get(name)
			if mod then out[#out + 1] = {name = name, mod = mod} end
		end
	end
	if M._pass then M._pass_list = {cfg = cfg, list = out} end
	return out
end

-- Every requested plugin with its load state, for `openuf probe status` and
-- the LuCI pages: {{name=, loaded=, reason=}, ...}, deduped, in order.
function M.list(cfg)
	local out, seen = {}, {}
	for _, name in ipairs(names_of(cfg)) do
		if not seen[name] then
			seen[name] = true
			local mod = get(name)
			out[#out + 1] = {name = tostring(name), loaded = mod ~= nil,
				reason = (not mod) and reasons[name] or nil}
		end
	end
	return out
end

-- A short string that moves when the set of requested plugins, or the source
-- of one of them, changes. "" when none is requested. Not a security hash: it
-- only tells openUF that the pushed WLAN options may be stale.
function M.fingerprint(cfg)
	local parts = {}
	for _, name in ipairs(names_of(cfg)) do
		local src = tostring(name):match("^[%w_%-]+$") and M._read_file(M.DIR .. "/" .. name .. ".lua")
		local h = 5381
		for i = 1, #(src or "") do h = (h * 33 + src:byte(i)) % 4294967296 end
		parts[#parts + 1] = string.format("%s:%.0f", name, src and h or -1)
	end
	return table.concat(parts, ",")
end

-- The helpers a plugin may use, so it never reaches into openUF's modules.
local function make_util()
	return {
		bit = util.bit(), is_mac = util.is_mac,
		valid_ifname = util.valid_ifname, read_file = M._read_file,
	}
end

-- Deep copy that keeps the DELETE sentinel itself: it is compared by identity.
local function copy(t, keep)
	local out = {}
	for k, v in pairs(t) do
		out[k] = (type(v) == "table" and v ~= keep) and copy(v, keep) or v
	end
	return out
end

local function same(a, b)
	if type(a) ~= "table" or type(b) ~= "table" then return a == b end
	if #a ~= #b then return false end
	for i = 1, #a do
		if a[i] ~= b[i] then return false end
	end
	return true
end

-- Why `v` is not a legal option value, or nil.
local function bad_value(v, DELETE)
	if v == DELETE then return nil end
	local t = type(v)
	if t == "string" or t == "number" or t == "boolean" then return nil end
	if t == "table" then
		for _, e in ipairs(v) do
			local et = type(e)
			if et ~= "string" and et ~= "number" then return "list element is a " .. et end
		end
		return nil
	end
	return "a " .. t
end

-- Why the edit from `before` to `after` is not allowed, or nil.
local function bad_edit(before, after, DELETE)
	for k, v in pairs(after) do
		if type(k) ~= "string" or not k:match("^[%w_]+$") then
			return "option name " .. string.format("%q", tostring(k)) .. " is not [A-Za-z0-9_]+"
		end
		if not same(before[k], v) then
			if RESERVED[k] or k:sub(1, 7) == "openuf_" then
				return "option '" .. k .. "' is reserved to openUF"
			end
			local why = bad_value(v, DELETE)
			if why then return "option '" .. k .. "' is " .. why end
		end
	end
	return nil
end

-- Run every enabled plugin's vap_options on `extra`, in place. `env` is
-- {DELETE, bssid(radio, ssid), cursor()} from ucihelper. Never raises.
function M.vap_options(extra, vap, cfg, env)
	local list = M.enabled(cfg)
	if #list == 0 then return extra end
	local view = copy(vap, env.DELETE)
	view.x_passphrase = nil
	for _, p in ipairs(list) do
		local ctx = {
			DELETE    = env.DELETE,
			bssid     = env.bssid,
			cursor    = env.cursor,
			read_file = M._read_file,
			util      = make_util(),
			log       = function(msg) M._log(p.name .. ": " .. tostring(msg)) end,
		}
		local work = copy(extra, env.DELETE)
		local ok, err = pcall(p.mod.vap_options, work, copy(view, env.DELETE), ctx)
		if ok then err = bad_edit(extra, work, env.DELETE) end
		if ok and not err then
			for k in pairs(extra) do extra[k] = nil end
			for k, v in pairs(work) do extra[k] = v end
		else
			M._log(string.format("%s: skipped for %s on %s: %s", p.name,
				tostring(vap.ssid), tostring(vap.radio), tostring(err)))
		end
	end
	return extra
end

-- ─── Controller commands and the inform payload ─────────────────────────────

local function hook_ctx(p)
	return {
		read_file = M._read_file,
		util      = make_util(),
		log       = function(msg) M._log(p.name .. ": " .. tostring(msg)) end,
	}
end

-- A controller `cmd` openUF has no handler for, offered to each enabled
-- plugin's `cmd` callback in order until one returns true. `msg` is a copy of
-- the whole decoded message (a session command carries TURN credentials the
-- plugin needs, so nothing is redacted: the plugin is root already). Returns
-- true when a plugin took it; the caller then keeps it out of the unhandled
-- ledger. A plugin that raises is logged and counts as "not mine". Never raises.
function M.cmd(name, msg, cfg)
	for _, p in ipairs(M.enabled(cfg)) do
		if type(p.mod.cmd) == "function" then
			local ok, took = pcall(p.mod.cmd, name,
				type(msg) == "table" and copy(msg) or {}, hook_ctx(p))
			if not ok then
				M._log(string.format("%s: cmd %s raised: %s", p.name,
					tostring(name), tostring(took)))
			elseif took == true then
				return true
			end
		end
	end
	return false
end

-- Why `v` cannot go into the JSON payload, or nil. cjson raises on a function
-- or userdata anywhere in the tree, and that raise would cost the whole inform.
local function bad_json(v, depth)
	local t = type(v)
	if t == "string" or t == "boolean" then return nil end
	if t == "number" then
		-- NaN and the infinities are not JSON; cjson raises on them too.
		if v ~= v or v == math.huge or v == -math.huge then return "not a finite number" end
		return nil
	end
	if t ~= "table" then return "a " .. t end
	if depth > 8 then return "nested too deep" end
	for k, e in pairs(v) do
		if type(k) ~= "string" and type(k) ~= "number" then return "keyed by a " .. type(k) end
		local why = bad_json(e, depth + 1)
		if why then return why end
	end
	return nil
end

-- A capability mask from a plugin: a non-negative integer below 2^31, or nil.
-- Bit 31 is openUF's own (the sign bit of fw_caps, see inform.lua) and a
-- fraction or a negative number is a plugin bug, not a mask.
local function mask(v)
	if type(v) ~= "number" or v < 0 or v >= 2147483648 or v ~= math.floor(v) then
		return nil
	end
	return v
end

-- OR two masks below 2^32 by arithmetic. Not util.bit(): luabitop works on
-- signed 32-bit values and openUF's fw_caps has bit 31 set.
function M.bor(a, b)
	local out, bitv = 0, 1
	for _ = 1, 32 do
		if a % 2 == 1 or b % 2 == 1 then out = out + bitv end
		a, b, bitv = math.floor(a / 2), math.floor(b / 2), bitv * 2
	end
	return out
end

-- What the enabled plugins add to this inform. `env.radios` is the list of
-- this device's radios as the payload names them ({name=, radio=, ifname=}),
-- handed to each plugin as ctx.radios. Returns
--
--   fields            {key = value}: extra TOP-LEVEL payload members. The
--                     caller adds only keys the payload does not already
--                     have, so a plugin cannot rewrite what openUF reports.
--   fw_caps           bits to OR into fw_caps
--   scan_radio_caps2  {[radio name] = bits}: radio_caps2 of that radio's
--                     scan_radio_table entry (what gates the Spectrum
--                     Analyzer, RADIO_CAP2_SPECTRAL 0x40)
--
-- merged over all plugins; a later plugin does not replace an earlier one's
-- field. The rule that openUF never claims a bit it cannot honour stands: a
-- plugin claims a bit only while the thing behind it is installed and
-- working, and answers for it. A plugin that raises or returns something
-- that is not JSON is logged and contributes nothing. Never raises.
function M.inform(cfg, env)
	local out = {fields = {}, fw_caps = 0, scan_radio_caps2 = {}}
	for _, p in ipairs(M.enabled(cfg)) do
		if type(p.mod.inform) == "function" then
			local ctx = hook_ctx(p)
			ctx.radios = copy(env and env.radios or {})
			local ok, res = pcall(p.mod.inform, ctx)
			local err
			if not ok then
				err = "raised: " .. tostring(res)
			elseif res ~= nil and type(res) ~= "table" then
				err = "returned a " .. type(res)
			elseif res then
				if res.fields ~= nil and type(res.fields) ~= "table" then
					err = "fields is a " .. type(res.fields)
				end
				for k, v in pairs(not err and res.fields or {}) do
					local why = type(k) ~= "string" and "a field name is not a string"
						or bad_json(v, 0)
					if why then err = "field '" .. tostring(k) .. "': " .. why; break end
				end
				if not err and res.fw_caps ~= nil and not mask(res.fw_caps) then
					err = "fw_caps is not a mask below 2^31"
				end
				if not err and res.scan_radio_caps2 ~= nil then
					if type(res.scan_radio_caps2) ~= "table" then
						err = "scan_radio_caps2 is not a table keyed by radio name"
					else
						for name, bits in pairs(res.scan_radio_caps2) do
							if type(name) ~= "string" or not mask(bits) then
								err = "scan_radio_caps2 has a bad entry"; break
							end
						end
					end
				end
			end
			if err then
				M._log(string.format("%s: inform ignored: %s", p.name, err))
			elseif res then
				for k, v in pairs(res.fields or {}) do
					if out.fields[k] == nil then out.fields[k] = v end
				end
				out.fw_caps = M.bor(out.fw_caps, res.fw_caps or 0)
				for name, bits in pairs(res.scan_radio_caps2 or {}) do
					out.scan_radio_caps2[name] = M.bor(out.scan_radio_caps2[name] or 0, bits)
				end
			end
		end
	end
	return out
end

return M
