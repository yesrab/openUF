--[[
	State persistence for openuf.

	Reads and writes /etc/openuf/state.json (configurable via M._state_file,
	which the entry points set from conf.lua's config.state_file).

	Typed fields, each with a default that a wrong-typed value on disk falls
	back to: authkey (32-char hex), adopted (bool), cfgversion (string),
	inform_url (string), use_gcm (bool), upgrade_requested_version (string),
	upgrade_requested_url (string), blocked_stas (array of MAC strings).

	Everything else save() was handed comes back from load() as-is. That is
	not an accident of cjson.encode -- it is load-bearing: inform.lua keeps
	the switch reversibility ledger (swvlan_backup), the IP Settings mode
	(ip_mode, static_*), the last identity MAC (mac), the Locate and LED
	state here too, and USAGE.md documents them as persisted. load() used to
	read back only the typed fields above, so all of those were written on
	every save and silently discarded on every start: the identity-change
	warning never had a previous MAC to compare against, and a daemon
	restart made the switch ledger re-snapshot already-mutated sections as
	the board's originals.

	Security invariant: if adopted == false, authkey is always reset to the
	default key on load, regardless of what the file contains. This prevents a
	stale key from blocking adoption after a reset.
]]--

local cjson = require("cjson")

local M = {}

-- Default adoption key (pre-shared, well-known across all UniFi firmware)
M.DEFAULT_KEY = "ba86f2bbe107c7c57eb5f2690775c712"

-- Override this in tests to point at a temp file
M._state_file = "/etc/openuf/state.json"

-- The inform URL a device uses until a controller (or `syswrapper.sh
-- set-inform`) gives it one. inform.lua's entry point sets this from
-- conf.lua's inform_url; it only ever fills a state.json that has no URL of
-- its own, so an adopted device keeps whatever it was assigned and a factory
-- reset goes back to conf.lua.
M.DEFAULT_INFORM_URL = "http://unifi:8080/inform"

local function defaults()
	return {
		authkey                  = M.DEFAULT_KEY,
		adopted                  = false,
		cfgversion               = "",
		inform_url               = M.DEFAULT_INFORM_URL,
		use_gcm                  = false,
		upgrade_requested_version = "",
		upgrade_requested_url     = "",
		fw_version                = "",
		blocked_stas             = {},
	}
end

-- The fields with a fixed type. Anything else in the file is carried through
-- untouched (see the header), but these are DROPPED when the on-disk value
-- has the wrong type -- the eight with a default fall back to it, the rest
-- come back absent. A corrupted `adopted: "yes"` must not become truthy, and
-- a `locating: "no"` must not read as "still locating" at startup. The list
-- is documentation as much as protection: every field openUF persists is
-- named here with its type, without making the name a registration step a
-- new field can forget (upstream's whitelist approach reintroduced exactly
-- that hazard). state.json is not a trusted input -- an operator edits it,
-- syswrapper writes it.
local TYPED = {
	authkey                   = "string",
	adopted                   = "boolean",
	cfgversion                = "string",
	-- plugins.fingerprint() of the plugins the last push was built with
	-- (inform._reconcile_plugins forgets cfgversion when it moves).
	plugins_fp                = "string",
	inform_url                = "string",
	use_gcm                   = "boolean",
	upgrade_requested_version = "string",
	upgrade_requested_url     = "string",
	fw_version                = "string",
	blocked_stas              = "table",
	-- Identity, re-derived at startup by inform's _populate_net_info. Kept
	-- so the PREVIOUS run's values are readable at that moment: M.run
	-- compares the loaded mac against the live one to catch a modelmap
	-- change that silently re-identifies an adopted device.
	mac                       = "string",
	ip                        = "string",
	hostname                  = "string",
	-- Controller-pushed IP settings. ip_mode is the "was I static before?"
	-- guard on the DHCP path, which must not flush a working lease just
	-- because a steady-state push reaffirmed DHCP.
	ip_mode                   = "string",
	static_ip                 = "string",
	static_netmask            = "string",
	static_gateway            = "string",
	static_dns                = "table",
	-- Commit-confirm for a management address change: the old mode and
	-- static_* values plus a snapshot, until a controller reply confirms
	-- the new address (inform.lua _ip_rollback).
	ip_rollback               = "table",
	-- Live kernel state, not UCI, so it is reapplied from here at startup the
	-- way the blocked-client rules are. locate_prev_trigger is the LED
	-- trigger a Locate displaced, for the unset-locate that may arrive after
	-- a restart.
	led_enabled               = "boolean",
	-- mgmt_cfg's capability list asked for STA_ASSOC_TRACKER notifs. Only
	-- carried by setparam, so it has to outlive a restart.
	notif_assoc_stat          = "boolean",
	-- mgmt_cfg's stun_url, the controller's STUN server (stun.lua). Only
	-- carried by setparam, likewise.
	stun_url                  = "string",
	-- The VAP ifnames a WiFi Blackout Schedule took down (wlansched.lua),
	-- until they are brought back up (also after a restart in between).
	sched_vaps_down           = "table",
	-- Per-client WiFi Speed Limits from rate-update ({mac = {up=, down=}}
	-- kbps, -1 = none), one association each (inform._shaper_resync).
	sta_rates                 = "table",
	locating                  = "boolean",
	locate_prev_trigger       = "string",
	-- The per-port VLAN reversibility ledgers: the stock switch_vlan `ports`
	-- strings openUF overwrote (swconfig), and br-lan's port list exactly as
	-- the board shipped it (DSA). Without them restore() has nothing to put
	-- back and the board keeps openUF's VLAN config forever.
	swvlan_backup             = "table",
	dsa_brlan_ports           = "table",
	-- The bridge-vlan opt-in's ledger: management interface device and
	-- vlan_filtering flag as the board shipped them (switchvlan.bvlan_*).
	bvlan_backup              = "table",
	-- Sockets port-disable took link-down (switchvlan), so re-enable
	-- raises exactly those and no operator-downed socket.
	disabled_ports            = "table",
	-- The controller's ebtables.* intent ({bpdu, tagdrop, ifnames}), so the
	-- nft rules l2guard builds from it come back after a reboot like the
	-- blocklist does.
	l2guard                   = "table",
	-- Airtime Fairness (atf.mode): a debugfs flag, back on after a reboot.
	atf_enabled               = "boolean",
	-- Mesh backhaul (backhaul.lua): "wired" | "wireless", the wired socket the
	-- gateway was last seen behind -- a netdev (DSA, or a swconfig board's
	-- own-PHY socket) or, on swconfig, a physical switch port number -- and
	-- the controller's priority-1 parent.
	backhaul_mode             = "string",
	backhaul_wired_port       = "string",
	backhaul_wired_phys       = "number",
	backhaul_parent           = "string",
	-- The tagged SSIDs' VLANs carried over the mesh hop on a swconfig board
	-- ({bridge, vids}, meshvlan.lua): kernel state, rebuilt at startup.
	meshvlan                  = "table",
	-- Guest portal: the WLANs that need it ({wlanconf_id = true}, from the
	-- last system_cfg) and the guests the controller authorized
	-- ({mac = epoch s}, from authorize-guest). Only carried by pushes and
	-- one-shot cmds, so both have to outlive a restart.
	guest_wlans               = "table",
	guest_authorized          = "table",
	-- The guest WLANs' rules as translated (guestportal.parse) while any
	-- guest WLAN has them, portal on or off; the nft tables are rebuilt from
	-- it at startup.
	guest_portal              = "table",
	-- mgmt_cfg selfrun_guest_mode: "pass" lets guests through while the
	-- controller is unreachable, "off" takes the guest WLANs down.
	guest_selfrun             = "string",
	-- The guest VAP ifnames selfrun_guest_mode=off took down, until they
	-- are brought back up (also after a restart in between).
	guest_vaps_down           = "table",
	-- Reported as guest_token while the portal is on (32 hex).
	guest_token               = "string",
	-- The walled garden's domain half, resolved: {allowed = {name = {ip, ...}},
	-- restricted = {...}}. Kept so a reboot rebuilds the chains from the last
	-- good answers instead of waiting on DNS, and so a name that stops
	-- resolving keeps the addresses it had (guestportal.resolve_garden).
	guest_wg_ips              = "table",
}
-- Exported for tests and tooling that check what survives a restart (upstream
-- names the same table FIELDS).
M.FIELDS = TYPED

-- Load state from disk. Missing file returns defaults. Applies security
-- invariant: resets authkey if adopted == false.
function M.load()
	local f = io.open(M._state_file, "r")
	if not f then
		return defaults()
	end
	local raw = f:read("*a")
	f:close()

	local ok, tbl = pcall(cjson.decode, raw)
	if not ok or type(tbl) ~= "table" then
		-- Falling back to defaults here means the device comes up UNADOPTED
		-- with the well-known key -- the right call for a garbage file, but
		-- it must not be silent, because from the controller's side it is
		-- indistinguishable from a factory reset. An EMPTY file is normal
		-- (install.sh --bootstrap-adopt pre-creates one) and says nothing.
		if type(raw) == "string" and raw:match("%S") then
			io.stderr:write("state: " .. M._state_file .. " is not valid JSON -- "
				.. "starting from defaults; the device will appear unadopted\n")
		end
		return defaults()
	end

	local st = defaults()
	for k, v in pairs(tbl) do
		local want = TYPED[k]
		if want then
			if type(v) == want then st[k] = v end
		else
			-- cjson decodes JSON null to a userdata sentinel, which is the
			-- one value type that has no business in the state table.
			local t = type(v)
			if t == "string" or t == "boolean" or t == "number" or t == "table" then
				st[k] = v
			end
		end
	end

	-- blocked_stas is a list, but a cjson build that tags decoded objects
	-- (the lab image's) saves `{}` plus an append as {"1":mac}, which
	-- reloads with a string key that ipairs never sees -- every block gone
	-- after a restart. Rebuild it as a plain array, in key order.
	local entries = {}
	for k, v in pairs(st.blocked_stas) do
		if type(v) == "string" and tonumber(k) then
			entries[#entries + 1] = {tonumber(k), v}
		end
	end
	table.sort(entries, function(a, b) return a[1] < b[1] end)
	st.blocked_stas = {}
	for i, e in ipairs(entries) do st.blocked_stas[i] = e[2] end

	-- Security invariant: never use a custom key when not adopted
	if not st.adopted then
		st.authkey = M.DEFAULT_KEY
	elseif not st.authkey:match("^%x+$") or #st.authkey ~= 32 then
		-- An AES-128 key is 32 hex digits; anything else cannot encrypt an
		-- inform. Said out loud: the controller will see a key it never gave.
		io.stderr:write("state: " .. M._state_file .. " authkey is not 32 hex digits -- "
			.. "using the default key; the device will need adopting again\n")
		st.authkey = M.DEFAULT_KEY
	end

	return st
end

-- Save state to disk. Creates the parent directory only if the first write
-- fails (avoids shelling out to `mkdir -p` on every heartbeat, since the
-- directory almost always already exists).
--
-- Written to a sibling temp file and renamed into place. rename(2) is atomic
-- within a filesystem, so a power cut or a full overlay mid-write leaves
-- either the old file or the new one and never a truncated one. That matters
-- more here than for most files: load() reads unparseable JSON as "start from
-- defaults", which resets the authkey and clears `adopted` -- so an in-place
-- write interrupted at the wrong moment cost the adoption outright.
-- A side effect worth knowing: the bootstrap account now needs write
-- permission on the DIRECTORY, not on the previous file.
--
-- The saved file's mode. state.json holds the authkey, and a save makes a
-- new file (temp + rename) that would otherwise take the writer's umask --
-- 0644 under procd, world-readable. share_gid is the SSH bootstrap
-- account's group while that account exists (openuf-bootstrap.sh makes
-- the file root:<gid> 0660 so the account can adopt): inform sets it from
-- /etc/passwd, and a save keeps it; false = no account, owner-only. nil =
-- this process does not know (syswrapper set-inform / reset-inform, run as
-- root): keep the group of the state.json in place, when it is
-- group-readable, or a root save would lock the account out of the file
-- until the daemon next saves. Set on the temp file, before the rename,
-- so state.json never exists with another mode, and on the EMPTY temp file,
-- before the body (the authkey) is written into it. Not a umask on the
-- daemon: hostapd runs as user network and reads files the daemon writes.
M.share_gid = nil
M._execute  = os.execute
M._popen    = io.popen
-- `ls -ln`: GNU, BusyBox and BSD all print mode, links, uid, gid first.
-- gid 0 is not the account's: an old 0644 root:root file stays owner-only.
local function current_gid(q)
	local h = M._popen("ls -ln " .. q .. " 2>/dev/null")
	if not h then return nil end
	local line = h:read("*l")
	h:close()
	local gid = tonumber(line and line:match("^%-...r%S*%s+%d+%s+%d+%s+(%d+)%s"))
	return gid ~= 0 and gid or nil
end
local function protect(path)
	local q = "'" .. path:gsub("'", "'\\''") .. "'"
	local gid = M.share_gid
	if gid == nil then
		gid = current_gid("'" .. M._state_file:gsub("'", "'\\''") .. "'")
	end
	gid = tonumber(gid)
	if gid then
		-- A gone group (the account removed since /etc/passwd was read) falls
		-- back to owner-only, never to the writer's umask.
		M._execute("chgrp " .. math.floor(gid) .. " " .. q .. " && chmod 660 " .. q
			.. " || chmod 600 " .. q)
	else
		M._execute("chmod 600 " .. q)
	end
end

-- M.last_written keeps the exact bytes, so inform's change detection can tell
-- this process's own write from syswrapper's: without it every save was read
-- back on the next heartbeat as an out-of-process change, and the full reload
-- rebuilt the firewall's nft table each time.
M.last_written = nil

-- The temp file's name carries the pid (upstream bbc59a8): inform and
-- syswrapper both save, and with one shared name the second writer truncated
-- the first one's half-written file and either rename could carry the other's
-- bytes. A power cut between open and rename leaves a .tmp.<pid> orphan that
-- nothing reuses; load never reads it.
local pid_cache
local function pid()
	if not pid_cache then
		local f = io.open("/proc/self/stat", "r")
		local line = f and f:read("*l")
		if f then f:close() end
		-- No /proc off Linux (the dev box): the table address is unique
		-- within this process, which is all a test needs.
		pid_cache = line and line:match("^(%d+)") or tostring({}):match("(%x+)$") or "x"
	end
	return pid_cache
end
function M._tmp_path() return M._state_file .. ".tmp." .. pid() end

function M.save(st)
	local tmp = M._tmp_path()
	local f = io.open(tmp, "w")
	if not f then
		local dir = M._state_file:match("^(.*)/[^/]+$")
		if dir then os.execute("mkdir -p '" .. dir .. "'") end
		f = io.open(tmp, "w")
		if not f then
			error("state.save: cannot write to " .. tmp)
		end
	end
	protect(tmp)
	local body = cjson.encode(st)
	-- A full overlay fails the write or the close, not the open. Renaming that
	-- short file over the good one cost the adoption on the next start (the
	-- load falls back to defaults), so the old file stays until a write lands.
	local wrote, werr = f:write(body)
	local closed, cerr = f:close()
	if not (wrote and closed) then
		os.remove(tmp)
		error("state.save: cannot write " .. tmp .. ": " .. tostring(werr or cerr)
			.. " -- keeping the previous state file")
	end
	local ok, err = os.rename(tmp, M._state_file)
	if not ok then
		os.remove(tmp)
		error("state.save: cannot replace " .. M._state_file .. ": " .. tostring(err))
	end
	M.last_written = body
end

-- Reset state to defaults and persist immediately.
function M.reset()
	local st = defaults()
	M.save(st)
	return st
end

return M
