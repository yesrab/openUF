--[[
	Buffalo WSR-3200AX4S hardware profile.

	Verified on the real board, OpenWrt 25.12.7 (mediatek/mt7622,
	aarch64_cortex-a53, kernel 6.12.122), adopted as a U6-InWall and run
	in production on a home network, 2026-12-22..24:
	  • MT7622B, 512 MiB DDR3, 128 MiB SPI-NAND
	  • radio0 = 2.4 GHz (SoC side, 4T4R, HE)
	  • radio1 = 5 GHz   (MT7915, 4T4R, HE160 capable; run HE80)
	  • five gigabit sockets on an MT7531 DSA switch: lan1..lan4 + wan

	This is the board the bridge_vlan_ports path was built and measured
	on. The MT7531 breaks openUF's default DSA per-port VLAN (the
	bridge-move): an assigned socket gets correct-subnet DHCP leases
	but unicast to the gateway blackholes, and the learning-off
	workaround that un-blackholes it floods unknown unicast until the
	rest of the network poisons itself (~40 minutes, measured). The
	fix is to program the ASIC's VLAN table via `config bridge-vlan`
	+ vlan_filtering instead of blinding the switch -- see
	switchvlan.lua's bvlan section for the traps. setup.sh detects
	the MT7531 and enables bridge_vlan_ports for this board
	(--no-bridge-vlan-ports opts out); with the gate on, per-port
	VLAN, tagged trunk ports (Block All / Custom / Allow All) and
	Virtual Network Override roaming to/from genuine UniFi APs are
	all hardware-verified here.

	Port order is the case order and the controller's: LAN1..LAN4 are
	idx 1..4, the WAN socket is idx 5 -- the uplink, opposite a real
	U6-IW, whose Port 5 is a downlink. Nothing here declares that:
	uplink_detect measures which socket the gateway is behind, and
	switchvlan refuses to VLAN-assign the detected uplink, so the
	WAN socket cannot be given a per-port VLAN by mistake.
]]--

local dev = {}
dev.conf = {}

-- OpenWrt board name (the DTS compatible; setup.sh matches it against
-- /tmp/sysinfo/board_name and preselects this profile).
dev.openwrt_boards = {"buffalo,wsr-3200ax4s"}

-- Switch ASIC. setup.sh reads this (and probes the device tree) to
-- decide the bridge_vlan_ports default: mt7531 needs the ASIC table,
-- mt7530 boards run the bridge-move. openUF itself never reads it.
dev.conf.switch_chip = "mt7531"

-- OpenWrt network layout. lan_cpueth is the BRIDGE, not a socket:
-- br-lan's MAC is the identity the controller adopts (stable across
-- cable moves), the management address lives on it (br-lan.1 once
-- bridge_vlan_ports moves it), and a tagged SSID's sub-device
-- (br-lan.<vid>) has to hang off it -- one on a bridge PORT never
-- sees a frame. Same reasoning as the JioRouter maps.
dev.conf.net = {
	lan_name	= "lan",
	lan_cpueth	= "br-lan",
	lan_vlanid	= 1,
	wan_cpueth	= "wan",

	-- UniFi port_idx -> netdev. DSA: the netdev IS the socket, no
	-- swport, no dev.conf.vlan (that is the swconfig map; setting it
	-- would send inform.lua shelling out to a swconfig that is not
	-- installed).
	ports = {
		{idx = 1, ifname = "lan1"},
		{idx = 2, ifname = "lan2"},
		{idx = 3, ifname = "lan3"},
		{idx = 4, ifname = "lan4"},
		{idx = 5, ifname = "wan"},
	},

	-- Find the uplink socket at runtime from br-lan's FDB. Required,
	-- not cosmetic: without it every host beyond the uplink is
	-- reported as a wired client of this AP.
	uplink_detect = "fdb",
}

-- Status LED for the controller's Locate action. The DTS defines six
-- GPIO LEDs but the mt7622 subtarget ships no 01_leds board script,
-- so most have no UCI trigger; amber:power is the power LED, and
-- blinking it for Locate is the verified, liked behaviour on the
-- real board (2026-12-22). Do not "fix" this to amber:wlan.
dev.conf.led = "amber:power"

-- Radio policy. The controller pushes 11naht40 for the emulated
-- U6-IW (a 2x2 board whose UI offers only 20/40 MHz); this board is
-- 4x4 HE160-capable and HE40 throws most of it away. The floor
-- raises width to HE80 -- verified live: ch44/80 MHz, iPhone PHY
-- Rx 1.20 Gbps. A controller genuinely asking for more keeps its
-- value; the hardware clamp still runs afterwards.
dev.conf.radio = {
	na = {
		htmode_floor = "HE80",
	},
	ng = {
		htmode_floor = "HE20",
	},
}

-- No country override here: the regulatory domain is the installer's
-- choice (setup.sh --country), not board truth. The verified board
-- runs country_override JP, chosen at install time.

dev.openuf = {}

dev.openuf.uap = {
	ufmodel		= "u6iw",
	hwassign	= {"radio0", "radio1"},	-- radio0 = 2.4 GHz, radio1 = 5 GHz
}

return dev
