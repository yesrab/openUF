# VLANs, the switch, bridges and mesh: landmines

Part of the agent notes: [CLAUDE.md](../../CLAUDE.md) is the index and holds the hard constraints.

Read before changing `switchvlan.lua`, `l2guard.lua`, `meshvlan.lua`, `backhaul.lua`, the VLAN
network code in `ucihelper.lua` or the uplink / wired-host code in `sysinfo.lua`.
The bridge-MAC and `lan_cpueth` rules are in [device-maps.md](device-maps.md).

- **`l2guard` protects the VAPs only, never a wired socket, by design.** The controller's
  `--vlan-id <n> -p 802_1Q -j DROP` is bridge-wide on the stock firmware because there the
  tagged uplink is an 8021q sub-device that takes tagged frames before the bridge sees them.
  On a DSA board openUF's tagged uplink is `br-lan.<n>`, ON the bridge, so tagged frames
  from the uplink socket traverse it -- a bridge-wide rule kills the IoT WLAN's uplink. The
  uplink socket is a runtime detection that is refused when unsure, so the rule stays on
  the interfaces the controller's other eight rules name: the VAPs.
- **VLAN ids must be below the switch's VLAN table size** (16 on some boards) — netifd has
  no `vid` option, so the id doubles as the table slot.
- **`uplink_detect = "fdb"` reads ONE bridge's FDB** (`sysinfo.lan_bridge` resolves
  `lan_cpueth` whether it names the bridge or a socket). The whole-FDB read took whichever
  learned line came first for the gateway's MAC, which on an AP with a tagged SSID can be
  the VLAN bridge's own port.
- **A DSA VLAN bridge that holds a socket is VLAN-aware (`vlan_filtering '1'`, no
  `bridge-vlan` sections), and its hosts get host entries on the uplink bridge** (adopted
  from upstream 82bf451, 2026-12-22; measured there on an AX3000T, not on a board of ours).
  With every bridge VLAN-unaware an mt7530 keeps one address table on VID 0: the device on
  a moved socket could receive but never send unicast to the gateway (DHCP still worked, so
  it looked alive). `dsa_apply` sets the flag while the bridge holds a socket and clears it
  when the last one leaves or on restore; `br-lan` is never made VLAN-aware. The other
  direction then floods, so `inform._host_fdb_want` + `switchvlan.reconcile_host_fdb` keep
  `bridge fdb ... dev <uplink bridge> self local` entries for the VLAN side's live hosts
  (ledger `/tmp/openuf-hostfdb`, cleared by the init script's stop and never for a MAC the uplink
  bridge learned itself). Only recorded entries are ever deleted.
- **DSA per-port VLAN is a bridge move, never `bridge-vlan`.** `switchvlan.dsa_apply` moves
  the socket into `br-openuf<id>`; `ucihelper.ensure_vlan_network` owns the tagged uplink
  member and never evicts anyone else; `apply_config`'s `keep_vlans` keeps a wired-only
  VLAN's bridge alive. The ledger is `st.dsa_brlan_ports`, and a push with no `switch.*`
  keys counts as "off" only while a ledger exists.
- **A moved DSA socket and the tagged uplink sub-device run with MAC learning OFF,
  and that is not optional.** The
  VLAN bridge is software but the socket is a port on the same ASIC as the uplink, and
  the ASIC has ONE address table: with learning on it files the attached device against
  the socket and hardware-drops every VLAN-tagged reply to it, while outbound stays
  perfect and every counter says the move worked (upstream: 4 DHCP DISCOVERs out,
  nothing back; 2 ms OFFER with learning off). `dsa_apply` writes
  `openuf_brport<vid>_<socket>` (`learning '0'`), `ensure_vlan_network` writes
  `openuf_brport<vid>` for `<uplink>.<vid>`; both are swept by `prune_vlan_networks` and
  `dsa_restore`. ⚠️ Do NOT extend this to the physical uplink socket: on a Buffalo
  WSR-3200AX4S (mt7531, 2026-12-22) learning off on `wan` fixed moved-socket unicast
  briefly, then poisoned the main network within ~40 min (unknown-unicast flooding,
  host misattribution, IoT devices dropping). That writer was removed; the mt7531
  path is the opt-in bridge-vlan table (`bridge_vlan_ports`), verified 2026-12-23.
  The moved socket's bill: that socket's hosts vanish from `bridge fdb`, the only
  wired-host source on DSA. `switchvlan.reconcile_mac_taps` pays it with an nft
  bridge-family tap (`table bridge openuf_learn`, sets `portmacs` and `portips`, 5-minute
  timeouts), read by `sysinfo.mac_table(ifname, bridge, allow_tap)` only when the FDB is
  silent and only for a socket whose bridge is not the uplink's. Rows carry `vlan` (from
  the `br-openuf<vid>` name) and the tap's `ip`, because the controller files a wired
  client under a network by `host.vlan` (default 1) and the AP has no ARP entry for a host
  on a VLAN it holds no address on. **None of this has run on a JioRouter yet.** The
  uplink socket stays silent, gateway included: one known MAC alone on a port lands in
  `downlink_table` and inverts the topology (feature 39 in PROTOCOL-VALIDATION.md).
- **On swconfig, mesh is two problems DSA does not have** (since 2026-10-18; first run on a
  Deco M4R v1 on 2026-10-19: untagged, online over the air with the cable pulled). (1)
  `br-lan`'s wired port is the CPU trunk's sub-device, whose carrier never
  drops: the uplink policy must read the socket's link from the switch
  (`st.backhaul_wired_phys`, `backhaul.tick`), and on a switch between wire and air the
  bridges are flushed by hand. (2) The VLAN bridges ride `eth0.<vid>`, so a tagged SSID
  needs `br-lan.<vid>` as a second uplink over the hop -- and that port next to `eth0.1` is
  a loop (`br-lan` -> `eth0.1` double-tags, the switch strips the outer tag onto the
  uplink). `meshvlan.lua` therefore keeps it runtime-only and strictly behind nft `bridge
  openuf_meshvlan` (802.1Q in or out of `br-lan` through wireless ports only): guard in
  before the port, port out before the guard, one atomic `nft -f` (not `util.nft_apply`,
  whose fallback deletes the table first). Never move that port into UCI: netifd would
  bring it up at boot, before any guard exists.
- **A MAC-VLAN (Virtual Network Override) station roaming in from another AP carries a stale
  FDB entry on the uplink, and nothing displaces it.** Its address was learned in `br-lan` from
  flooded frames while it was on the genuine AP; here it learns again on the dynamic-VLAN bridge
  (`br-openuf<vid>`), a different bridge, so both entries coexist and unicast DHCP replies follow
  the stale one back out the uplink -- 169.254 until ageing (Buffalo WSR-3200AX4S, 2026-12-22;
  deleting the uplink entry by hand restored DHCP at once). Per-port VLANs are immune because
  learning is off on moved sockets; the wireless path instead clears a listed station's `master`
  FDB entries at authentication, in the collector's auth hook (`ucihelper.mac_vlan_fdb_shell`,
  composed in `inform._rrm_tick`). That makes the fix collector-dependent: enrichment and
  connection tracking both off means no collector and no clear. The hook also fires on `assoc`,
  because an FT roam may never emit `auth`.
- **IGMP snooping is sysfs, never `/etc/config/network`** (`mcsnoop.lua`, `config.igmp_snooping`).
  `br-lan`'s `config device` belongs to the installer or the operator; the three values a U6 Pro
  sets are written to the running bridge and re-checked once a minute because netifd re-creating
  a bridge loses them. The ledger (`/var/run/openuf.mcsnoop`) lists only bridges openUF switched
  from 0, so "off" never stops snooping somebody else turned on. `multicast_querier` is written 0
  on those, as the firmware has it; a bridge that snooped already keeps its own querier.
- **LLDP reads `lldpctl -f json0`** (upstream b0e54a5) and, at start, `lldp.ensure_interfaces`
  points lldpd at the board's sockets and sets `cid_interface` (22f611c). Three rules of this
  tree: no cache on the neighbour list (user's rule, 2026-10-18); a wanted list that contains a
  bridge is not written (the DSA presets' `lan_cpueth = "br-lan"` would bind lldpd to the one
  netdev it hears nothing on); a `cid_interface` equal to `net.lan_name` (what `setup.sh` and
  `openuf-convert.sh` write) is left as it is.
- **Bridge-vlan per-port VLAN is opt-in (`bridge_vlan_ports`, default off) and single-owner.**
  The bridge-move is broken on mt7531 (Buffalo WSR-3200AX4S, 2026-12-22/23): unicast
  blackholed, learning-off-on-uplink floods the main network within ~40 min. With the
  opt-in, `switchvlan.bvlan_apply` generates the whole `openuf_bvlan<vid>` table on
  `br-lan` (management row from the modelmap constant, uplink `u*` there and `t` in
  every other row, tagged-SSID/PPSK/VNO VIDs declared from `wireless_vlans`) and moves
  management to `br-lan.<mgmt_vid>` in the SAME commit -- netifd auto-enables
  vlan_filtering when any bridge-vlan section exists and `local '1'` is tagged-only CPU
  membership, so table-without-migration strands management (measured). Foreign
  bridge-vlan sections on br-lan are refused, never adopted/deleted. Sockets never
  leave br-lan, learning stays on, the nft tap has nothing to do, and wired-host
  `host.vlan` comes from `switchvlan.bridge_vlan_sockets` (no `br-openuf<vid>` name to
  read). `ensure_vlan_network`'s `br-lan.<vid>` + learning-off override stays as-is
  under IVL. Ledger `st.bvlan_backup`; disabling the opt-in or `restore()` removes the
  table and restores management shape in one commit. Tagged downlinks work on
  this path only: `bvlan_members` honours the whole matrix (Block All = exclude,
  Custom = tagged list, Allow All = tagged on every slot VID, expanded to every
  VID in the push incl. wireless/VNO; a port with no override defaults to native
  management + Allow All, PROTOCOL-VALIDATION.md C4). So an Allow All/default port
  really trunks once this code runs -- segmentation is the controller's Block All
  setting, as on a real U6-IW. The bridge-move path still refuses tagged.
  Under the opt-in, wireless VLANs also change shape: `ensure_vlan_network`
  points `openuf_vlan<vid>` at `br-lan.<vid>` instead of building
  `br-openuf<vid>`, so netifd's vlan hotplug puts the VAP/dynamic-VLAN netdev
  in br-lan with that VID untagged/PVID and DSA assisted learning can replace
  a roam-in station's stale ASIC entry (the collector clear cannot reach
  `self` entries; static FDB adds are Invalid argument on mt7531, probed
  2026-12-24). Gate-off keeps the soft bridge. Hardware verification pending:
  hotplug PVID for VID≠mgmt, assisted-learning replacement at FT roam,
  reverse-roam ARL scoping.
