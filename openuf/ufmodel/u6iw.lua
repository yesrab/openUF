--[[
	U6-InWall device identity.

	fw.ver is the version a fresh device reports: the release-channel entry of

	Ubiquiti's catalog for U6IW when this file was last refreshed:

	https://fw-update.ubnt.com/api/firmware-latest?filter=eq~~product~~unifi-firmware&filter=eq~~platform~~U6IW&filter=eq~~channel~~release

	It needs no tuning afterwards: a controller firmware update is accepted

	virtually (inform.lua) and the offered version is reported from then on.
]]--

local uap = {}

uap = {
	platform		= "U6IW",
	model			= "U6IW",
	fw				= {
		pre			= "U6IW.",
		-- Where a fresh device starts: the real U6IW release firmware
		-- (v8.8.16+20189, the firmware catalog's newest "release" build as
		-- of 2026-12; ubnt_version tag BZ.ipq50xx_8.8.16+20189.261123.0858,
		-- upstream 7535189). The controller compares this string with its
		-- own catalog, and an older one shows an "update available" offer.
		-- That offer is accepted virtually since 2026-11-13 (inform's
		-- _fw_version, st.fw_version), so a stale value here costs one
		-- click or one auto-upgrade night, not a permanent badge.
		ver			= "8.8.16.20189",	-- bare M.m.p.build; the catalog's v8.8.16+20189
		buildtime	= "261123.0858",	-- format YYMMDD.HHMM
		factoryver	= "6.5.28"
	},
	bootver			= "",
	required_version = "6.0.0",			-- minimum controller version
}

return uap
