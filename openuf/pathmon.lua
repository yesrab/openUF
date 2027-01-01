--[[
	Path monitoring: how far away the gateway is, measured from the AP.

	A UniFi AP whose `fw3_caps` has 0x40 (the controller's
	supportsPathMonitoring) is sent this in system_cfg (controller 10.6.111,
	com.ubnt.service.config.ubntconf, decompiled 2027-01-01):

	  pathmon.status=enabled
	  pathmon.interval=5         seconds between echoes to one target
	  pathmon.timeout=1000       milliseconds an echo waits for its reply
	  pathmon.ema_samples=60     the averaging window
	  pathmon.size=56            ICMP payload bytes
	  pathmon.target.1.type=gateway
	  pathmon.target.2.type=uplink

	and reports a `pathmon` object in every inform, which the controller stores
	on the device as it arrives (com.ubnt.service.ax) and drops again when the
	object is missing. The shape is a genuine U6 Pro's (8.8.14, udeco's
	mca-dump): {interval, ema_samples, targets = [{type, family, state,
	resolved, latency_us, latency_us_ema, jitter_us, jitter_us_ema,
	loss_pcm_ema, samples, last_update_ts}]}.

	The inform loop is one thread and must not wait a second for an echo that
	is not coming, so nothing here waits. A batch of echoes runs in a detached
	shell that writes its output to a file and renames it when it is done;
	`tick` folds a finished file into the averages and starts the next batch.
	A batch covers one heartbeat: with the usual 10 s heartbeat and 5 s
	interval that is two echoes per target.

	What is not known and how it is handled:
	  - `loss_pcm_ema`: the only values seen are 0. Read as "per cent mille"
	    (100000 = every echo lost), which is udeco's reading too.
	  - `uplink` is the device at the other end of the uplink cable. Its
	    address comes from the caller (LLDP); with none the row stays
	    `pending` with an empty `resolved`, as the U6 Pro's IPv6 gateway row
	    does on a network without IPv6. Nothing is guessed.
	  - `host` targets (target.N.addr) are in the firmware's strings and have
	    never been seen from a controller; an IPv4 address is honoured.
	  - Only IPv4 rows are reported.

	Never run against a controller: written 2027-01-01 from the decompile and
	the capture.
]]--

local M = {}
local util = package.loaded["openuf.util"]
	or assert(loadfile("util.lua") or loadfile("openuf/util.lua"))()

-- Injectable seams.
M._exec      = os.execute
M._read_file = util.read_file
M._remove    = os.remove

M.FILE = "/tmp/openuf-pathmon"

M.MAX_TARGETS = 8
-- An unanswered echo on a busy link is not an outage; three in a row are.
M.LOST_TO_UNREACHABLE = 3
-- A batch that has not produced its file this long after it should have
-- ended is given up on (the shell was killed, /tmp was full) and replaced.
M.STALE = 30

local function is_ipv4(s)
	if type(s) ~= "string" then return false end
	local a, b, c, d = s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	if not a then return false end
	for _, o in ipairs({a, b, c, d}) do
		if #o > 3 or tonumber(o) > 255 then return false end
	end
	return true
end
M.is_ipv4 = is_ipv4

local function clamp(v, default, lo, hi)
	v = tonumber(v)
	if not v or v ~= math.floor(v) then return default end
	if v < lo then return lo end
	if v > hi then return hi end
	return v
end

-- The pathmon section of a system_cfg, or nil when monitoring is off or
-- names nothing usable. Everything that reaches a command line later is a
-- number held to a range here, or an address `is_ipv4` passed.
function M.parse(text)
	if type(text) ~= "string" then return nil end
	local kv = {}
	for line in text:gmatch("[^\r\n]+") do
		local k, v = line:match("^pathmon%.([%w_.]+)=(.*)$")
		if k then kv[k] = v end
	end
	if kv.status ~= "enabled" then return nil end
	local c = {
		interval    = clamp(kv.interval, 5, 1, 60),
		ema_samples = clamp(kv.ema_samples, 60, 1, 100000),
		-- 1472 = 1500 - 20 (IPv4) - 8 (ICMP): one unfragmented frame.
		size        = clamp(kv.size, 56, 0, 1472),
		targets     = {},
	}
	-- busybox ping takes whole seconds, and an echo has to be over before
	-- the next one to the same target is due.
	local ms = clamp(kv.timeout, 1000, 1, 3600000)
	c.timeout = math.min(math.max(1, math.ceil(ms / 1000)), c.interval)
	for n = 1, M.MAX_TARGETS do
		local t = kv["target." .. n .. ".type"]
		if t == "gateway" or t == "uplink" then
			c.targets[#c.targets + 1] = {type = t}
		elseif t == "host" and is_ipv4(kv["target." .. n .. ".addr"]) then
			c.targets[#c.targets + 1] = {type = t, addr = kv["target." .. n .. ".addr"]}
		end
	end
	if #c.targets == 0 then return nil end
	return c
end

-- What changes the meaning of the averages: a different target list or
-- different probe settings start them again.
local function signature(c)
	local parts = {c.interval, c.timeout, c.ema_samples, c.size}
	for _, t in ipairs(c.targets) do parts[#parts + 1] = t.type .. "/" .. (t.addr or "") end
	return table.concat(parts, " ")
end

local function fresh(t, resolved)
	return {type = t.type, addr = t.addr, resolved = resolved or "", state = "pending",
		samples = 0, lost = 0, latency = 0, latency_ema = 0, jitter = 0, jitter_ema = 0,
		loss_ema = 0, replies = 0, last_update = 0}
end

-- One echo's result into a target's averages. `us` is nil for a lost echo.
function M.add(s, us, ema_samples, now)
	s.samples = s.samples + 1
	s.last_update = now
	local w = 1 / math.min(s.samples, ema_samples)
	if not us then
		s.lost = s.lost + 1
		s.loss_ema = s.loss_ema + w * (100000 - s.loss_ema)
		if s.lost >= M.LOST_TO_UNREACHABLE then s.state = "unreachable" end
		return
	end
	s.lost = 0
	s.state = "reachable"
	s.loss_ema = s.loss_ema + w * (0 - s.loss_ema)
	s.replies = s.replies + 1
	if s.replies > 1 then
		-- Jitter needs two replies, so its average starts with the second.
		s.jitter = math.abs(us - s.latency)
		local wj = 1 / math.min(s.replies - 1, ema_samples)
		s.jitter_ema = s.jitter_ema + wj * (s.jitter - s.jitter_ema)
	end
	s.latency = us
	local wl = 1 / math.min(s.replies, ema_samples)
	s.latency_ema = s.latency_ema + wl * (us - s.latency_ema)
end

-- A finished batch's text into the run. Lines: "B <id>", then per echo
-- "T <index>" followed by ping's own output, whose reply line carries
-- "time=<ms> ms". A file from another batch (an older daemon's, or one
-- started before the configuration changed) is ignored whole: nil, and the
-- batch that is running is still waited for.
function M.fold(run, text, now)
	if type(text) ~= "string" or text:match("^B (%d+)") ~= tostring(run.batch) then return nil end
	local n, cur, ms = 0, nil, nil
	local function close()
		if cur and run.stats[cur] then
			M.add(run.stats[cur], ms and math.floor(ms * 1000 + 0.5) or nil, run.cfg.ema_samples, now)
			n = n + 1
		end
	end
	for line in text:gmatch("[^\n]+") do
		local idx = line:match("^T (%d+)$")
		if idx then
			close()
			cur, ms = tonumber(idx), nil
		elseif cur and not ms then
			ms = tonumber(line:match("time=([%d.]+) ms"))
		end
	end
	close()
	return n
end

-- The detached shell for one batch. `rounds` echoes per target, `interval`
-- apart. Written to a temporary name and renamed, so a file that exists is
-- a whole batch.
function M.command(run, rounds)
	local c, lines = run.cfg, {"echo B " .. run.batch}
	for r = 1, rounds do
		for i, s in ipairs(run.stats) do
			if s.resolved ~= "" then
				lines[#lines + 1] = "echo T " .. i
				lines[#lines + 1] = ("ping -c 1 -W %d -s %d %s"):format(c.timeout, c.size, s.resolved)
			end
		end
		if r < rounds then lines[#lines + 1] = "sleep " .. c.interval end
	end
	return ("( { %s; } > %s.tmp 2>/dev/null; mv %s.tmp %s ) >/dev/null 2>&1 &")
		:format(table.concat(lines, "; "), M.FILE, M.FILE, M.FILE)
end

-- Called every heartbeat. `cfg` is `parse`'s table (or nil: monitoring off),
-- `resolve(target)` gives a gateway or uplink target its IPv4 address or
-- nil, `period` is the seconds until the next call. Returns the run.
M._run = nil
function M.tick(cfg, resolve, now, period)
	if type(cfg) ~= "table" or type(cfg.targets) ~= "table" then
		M.stop()
		return nil
	end
	local run = M._run
	local sig = signature(cfg)
	if not run or run.sig ~= sig then
		run = {cfg = cfg, sig = sig, stats = {}, batch = 0}
		for i, t in ipairs(cfg.targets) do run.stats[i] = fresh(t) end
		M._run = run
	end
	local text = M._read_file(M.FILE)
	if text then
		M._remove(M.FILE)
		if M.fold(run, text, now) then run.due = nil end
	end
	if run.due and now < run.due + M.STALE then return run end
	-- Between batches is the one moment an address may change under a
	-- target: its averages belong to the old address and start again.
	local any = false
	for i, t in ipairs(cfg.targets) do
		local addr = t.addr
		if t.type ~= "host" then
			local ok, a = pcall(resolve, t)
			addr = ok and a or nil
		end
		if not is_ipv4(addr) then addr = "" end
		if run.stats[i].resolved ~= addr then run.stats[i] = fresh(t, addr) end
		if addr ~= "" then any = true end
	end
	if not any then return run end
	local rounds = math.max(1, math.floor((tonumber(period) or cfg.interval) / cfg.interval))
	run.batch = run.batch + 1
	run.due = now + (rounds - 1) * cfg.interval + cfg.timeout * #cfg.targets
	M._exec(M.command(run, rounds))
	return run
end

function M.stop()
	if M._run then
		M._run = nil
		M._remove(M.FILE)
		M._remove(M.FILE .. ".tmp")
	end
end

local function round(x) return math.floor(x + 0.5) end

-- The inform's `pathmon` object, or nil while monitoring is off.
function M.report()
	local run = M._run
	if not run then return nil end
	local targets = {}
	for i, s in ipairs(run.stats) do
		targets[i] = {
			type = s.type, family = "ipv4", state = s.state, resolved = s.resolved,
			latency_us = round(s.latency), latency_us_ema = round(s.latency_ema),
			jitter_us = round(s.jitter), jitter_us_ema = round(s.jitter_ema),
			loss_pcm_ema = round(s.loss_ema), samples = s.samples,
			last_update_ts = s.last_update,
			addr = s.type == "host" and s.addr or nil,
		}
	end
	return {interval = run.cfg.interval, ema_samples = run.cfg.ema_samples, targets = targets}
end

return M
