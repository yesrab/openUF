# Packaging openUF for OpenWrt

Decision record for turning openUF into two OpenWrt packages, `openuf` (the daemon) and
`luci-app-openuf` (the web UI), laid out so that each can later be submitted unchanged to
`openwrt/packages` (`net/openuf`) and `openwrt/luci` (`applications/luci-app-openuf`).
The conventions below were read off those two repositories (checked out beside this one)
on 2026-09-29: `net/travelmate` and `utils/prometheus-node-exporter-lua` for a UCI+procd
service, `applications/luci-app-example` and `luci-app-lldpd` for the UI, and the feeds'
CONTRIBUTING and review rules.

## Layout in this repository

```
openUF/
├── openuf/                       the daemon, unchanged (Lua 5.1, cwd-relative loads)
├── package/                      an OpenWrt feed: one directory per package
│   ├── openuf/                   -> openwrt/packages: net/openuf
│   │   ├── Makefile
│   │   ├── files/openuf.config   -> /etc/config/openuf
│   │   ├── files/openuf.upgrade  -> /lib/upgrade/keep.d/openuf
│   │   │                         (the init script is openuf/etc/init.d/openuf inside
│   │   │                          the source archive: install.sh ships the same file)
│   │   └── test.sh               feed CI runtime check (openuf --version)
│   ├── luci-app-openuf/          -> openwrt/luci: applications/luci-app-openuf
│       ├── Makefile              LUCI_DEPENDS:=+luci-base +openuf +uhttpd-mod-ucode; the
│       │                         postinst/prerm that load and remove the gate
│       ├── htdocs/openuf/{index.html,portal.css,portal.js}
│       │                         the device page (no LuCI files, no web fonts)
│       ├── htdocs/luci-static/resources/preload/openuf_exit.js
│       │                         "Exit LuCI mode" in LuCI's indicator bar
│       ├── root/usr/share/ucode/openuf/gate.uc   the gate in front of LuCI
│       ├── root/etc/uci-defaults/80_openuf-portal
│       │                         registers the gate with uhttpd, creates openuf.web
│       ├── root/usr/share/rpcd/acl.d/luci-app-openuf-portal.json
│       │                         `unauthenticated`: luci.openuf getPublic only
│       ├── htdocs/luci-static/resources/view/openuf/{overview,settings,log}.js
│       ├── htdocs/luci-static/resources/view/status/include/05_openuf.js
│       │                         the essentials on Status → Overview
│       ├── root/usr/share/rpcd/ucode/luci.openuf        the backend (ucode)
│       ├── root/usr/share/rpcd/acl.d/luci-app-openuf.json
│       ├── root/usr/share/luci/menu.d/luci-app-openuf.json
│       └── po/templates/openuf.pot
└── .github/workflows/release.yml verify, build .ipk + .apk, attach to the release

openuf/hook/                      what the packages install as commands
├── openuf-cli.sh                 -> /usr/bin/openuf   (--version, status, probe, the
│                                    syswrapper verbs)
├── openuf-convert.sh             -> /usr/sbin/openuf-convert (--check, --convert, --revert)
└── probe.lua                     `openuf probe status|presets|discover|export`: the one
                                  source the UI reads, in the daemon's own terms
openuf/uciconf.lua                /etc/config/openuf -> the `dev`/`config` tables
```

## Decisions

- **The 802.11r translator is NOT part of the `openuf` package** (2026-11-02; it was vendored
  from 2026-10-25 to 2026-11-02). Fast roaming with genuine UniFi APs is d-malinowski's
  rrb-unifi: its translator, service and openUF plugin install from that project's own
  releases (`setup.sh` asks, default yes, and runs `rrb-unifi-setup install --yes`; the plugin
  lands in `/etc/openuf/plugins/rrb-unifi.lua`, enabled through `/etc/openuf/plugins.enabled`).
  `DEPENDS` no longer carries `ucode-mod-socket`/`kmod-veth`; the tool installs them. The
  package's **postinst** links `/opt/openuf` to `/usr/lib/openuf` when the path is free (the
  postrm removes the link when it is ours), because upstream's plugin contract (`PLUGINS.md`)
  names `/opt/openuf/plugins.lua` as the hook's detection path and every third-party
  installer, rrb-unifi-setup included, looks there. A link rather than a packaged file, so a
  link `setup.sh` made before the package had one is kept, never a file conflict; `update.sh`
  refuses to run through it. The postinst's double-install warning ignores the link, and it
  stops a leftover `openuf-rrb`
  daemon from the vendored era (its veth in `/etc/config/network` goes after the daemon's next
  push, never before, see `inform._migrate_legacy_rrb`). `PKG_LICENSE` stays
  `GPL-3.0-or-later` (the repository's licence since 2026-10-25; NOTICE records the history).
- **Overview**: state and adoption, the profile and identity in use (and the refusal
  reason when there is one), the pushed WiFi networks, *Software openUF needs* (the
  hostapd build, full or basic, and the missing packages, from `openuf deps --check`,
  with the button that runs `openuf deps --install` through `fs.exec_direct` -- cgi-io,
  no ubus timeout -- and reloads), and Restart / Scan for neighbours / Forget the
  controller behind confirmations. A basic build is also a red banner at the top. *Turn back into a router* appears only on a device
  `openuf-convert` converted.
- **Settings**: `form.Map('openuf')` on `openuf.main`, in tabs, every field with a
  fully descriptive label and a plain-language description. Two dropdowns, *Hardware
  profile* (Automatic / the shipped presets / Custom profile) and *UniFi model to
  present* (Automatic / the shipped identities / Custom identity), both locked while
  adopted because either moves the address the controller knows the device by. The
  custom sections are shown only while their dropdown says custom:
  - *Custom hardware profile*: `device 'custom'` + one `port` section per socket in a
    GridSection, `vlan`/`swport` on swconfig, `radio na`/`ng` policy. On first use it is
    seeded from `openuf probe discover` (`/etc/board.json` for the LAN/WAN sockets and
    the switch geometry, `/sys/class/leds` with the procd alias that already drives each
    LED, the netdevs with their MACs, the phys with their bands and UCI radio names).
    Two things discovery cannot read are said so in the text: which socket carries
    which label, and which LED is free.
  - *Custom UniFi identity*: `identity 'custom_identity'`, seeded from the shipped
    identity the profile names.
  - The mapping: nothing to show when both are presets; a read-only table of the
    preset's sockets, radios and LED when only the identity is custom (it is the preset's
    mapping that applies); the custom profile's own sections otherwise.
  - *Export the saved custom profile as a file*: `openuf probe export` writes the saved
    custom profile as a modelmap file, header marked unverified, into a modal with a
    download link. A custom identity cannot be named by a shipped file, so the export
    names the profile's own choice and says why.
  - *Convert to an access point and reboot*, shown only while `openuf-convert --check`
    reports a router: a modal with the address choice (DHCP or static with gateway and
    DNS), "keep the WAN socket as WAN", and the warning that the address will change.
- **Log**: `logread -e ^` (ubox's `-e daemon` matched nothing) filtered client-side.

Also on the settings page: *Device page* (`openuf.web.portal`), and the radio picker becomes
a note when the board reports no radio (an empty MultiValue blanks the page).

ACL (`luci-app-openuf-portal.json` adds the `unauthenticated` group: `ubus luci.openuf
getPublic`, nothing else): read `cgi-io exec`, `ubus luci.openuf getStatus/listPresets/discover/exportPreset/
getConvertState`, `file exec` for `logread -e *`, `/etc/init.d/openuf start|stop|restart`,
`openuf reset-inform|11k-scan|deps --check`, `uci openuf`; write `ubus luci.openuf
convert/revert`, `file exec openuf deps --install [*]`, `uci openuf`.

## The device page and the gate (luci-app-openuf, 2026-10-18)

The user's brief: like an adopted Omada or UniFi device, the box should belong to its
controller -- its address opens a page that says where it is managed from, with the local
settings behind a login -- and LuCI should be reachable only through a hidden gesture, with
a way back.

| Piece | What it does |
|---|---|
| `gate.uc` | A uhttpd ucode handler registered for `/cgi-bin/luci`. Per request: `/__openuf/unlock` sets the `openuf_luci=<epoch>` cookie and goes to LuCI; `/__openuf/lock` destroys the LuCI session, clears the cookie, goes to `/openuf/?locked`; with `openuf.web.portal` off (or `/www/openuf/index.html` missing) everything goes to LuCI's dispatcher; otherwise a request passes only with the cookie AND (a valid LuCI session OR the cookie younger than 600 s, to log in), and goes to `/openuf/` (`?expired` when a session ended). Any error falls through to LuCI. It also supplies `DOCUMENT_ROOT`, which uhttpd's ucode handler omits and LuCI's preload discovery needs. Presentation only: LuCI keeps its login, `/ubus` and cgi-io are not behind it |
| `/www/openuf/` | *Overview*: `luci.openuf getPublic` with the unauthenticated rpcd session -- hostname, model, presented identity, MAC, openUF version, adopted, controller host/port, last contact/failure, uptime, running (cached 5 s; the facts the discovery packets already broadcast, plus where to manage it). *Local Settings*: `session.login` as root, then `luci.openuf getStatus/listPresets`, `uci get/set/add/commit` on `openuf` (`main` only where it exists, `web` created when absent), `file exec` for `openuf reset-inform` and the init script, `system reboot`. Konami code / seven taps on the device picture → "Open LuCI?" → `/cgi-bin/luci/__openuf/unlock` |
| `preload/openuf_exit.js` | Shows *Exit LuCI mode* (an indicator beside *Refreshing*) only while the `openuf_luci` cookie is set |
| lifecycle | uci-defaults switches `uhttpd.*.ucode_prefix` to the gate but restarts nothing, so a first install takes over at the next reboot; the postinst restarts uhttpd only when it already runs the gate (an upgrade); the prerm (not on upgrade: apk runs none, opkg sets `PKG_UPGRADE`) restores LuCI's line and restarts uhttpd at once |
| `luci-theme-halo` | Discontinued 2027-01-01 and no longer installed by anything; see "The Halo theme" below for what a device that has it should do |

Verified on an OpenWrt 25.12.6 armsr/armv8 VM under QEMU (stock image + `uhttpd-mod-ucode`,
openUF from the tarball, the app's files laid out as luci.mk installs them) on 2026-10-18:
the redirect from `/` and every `/cgi-bin/luci` path; `getPublic` answering the
unauthenticated session while `getStatus` is refused (-32002); wrong and right password;
settings save creating only `openuf.web` on a box with no `main`; the switch followed live
both ways; the Konami code with real key presses; LuCI's login; *Exit LuCI mode* beside
*Refreshing*; lock and expiry returning to the page; the four lifecycle cases (first install
waits for the reboot, the reboot takes over, an upgrade reloads the gate, removal restores
LuCI immediately); and the same unlock → login (`sysauth_https`) → a session outliving the
10-minute grace → lock → old cookie refused sequence over HTTPS. Light, dark and a 390 px
phone layout were screenshotted. The VM's user-mode networking resets the odd parallel
static request, which also happens with stock uhttpd and no gate. **Not yet run:** on a real
AP (both lab APs are production), through the SDK, on 24.10/opkg.

## The dashboard (luci-app-openuf, admin/dashboard, 2026-10-19)

LuCI's landing page on an openUF device (menu order 5, before Status), a read-only view
(`view/openuf/dashboard.js`, its own stylesheet `openuf/dashboard.css` loaded by the view with
LuCI's `resource_version` token in the URL, so an upgrade never shows the previous sheet from
the browser's cache; written through Bootstrap's own variables with literal fallbacks, so it
needs no theme of its own). Its health tiles are a container query: seven on one row down to a 1280 px
window (the detail line goes first), then two balanced rows. The idea --
one screen that answers "is this access point healthy, and if not, where?" -- is
luci-theme-vantage's dashboard; the implementation is this repo's own and reads only what
LuCI's own network model and rpcd give, polled every five seconds:

- a verdict ("Everything looks healthy" / "N things need attention") over the checks:
  Uplink (the interface carrying the default route, wan-named first; rates from the byte
  counters), Controller (openUF's `getStatus`: stopped / not adopted / adopted, last contact
  age), CPU (1-minute load over the core count from `/proc/cpuinfo`), Memory, Wi-Fi (radios
  up, SSIDs, clients), Signal (clients below -75 dBm), Storage. Each check links to the page
  that fixes it where there is one.
- the network path: gateway (address, DNS) → this device (model, address, uptime) → each
  radio (band, channel · width, rate) with its networks as chips (lock = encrypted, the
  count of clients, or "joined" for a station link).
- throughput: a sparkline per interface (uplink, each radio) over the last five minutes,
  download in the accent colour and upload in its own; peaks beside it. For the uplink,
  received bytes are download; for a radio, transmitted bytes are (the clients' download).
- radios (channel, width, TX power, noise, country, networks), clients (name from LuCI's
  host hints, MAC · IP, network · band, signal bars and dBm, ↓ TX / ↑ RX rate, the Wi-Fi
  generation from the rate flags, connected time; only an access point's own stations
  count -- a station-mode network's peer is the AP it joined), system (firmware, kernel,
  uptime, load, memory and storage bars) and the UniFi controller card (adoption, inform
  URL, last contact and failure, presented identity, hardware profile, version, the
  configuration error if any; a link to Services → openUF).

The ACL `luci-app-openuf` gained the read-only grants the page needs (`system board/info`,
`luci-rpc getNetworkDevices/getWirelessDevices/getHostHints`, `network.interface dump`,
`network.device status`, `network.wireless status`, `iwinfo info/assoclist`, read of
`/proc/cpuinfo`); root needed none of them. Verified in the QEMU VM with two
`mac80211_hwsim` radios (an AP "Halo Lab" and a station on the second radio that joins it,
so a real association shows), light and dark, 1440 px, 960 px and 390 px.

## The Halo theme (luci-theme-halo, 2026-10-18; discontinued 2027-01-01)

`package/luci-theme-halo` was a third package: a full LuCI theme modelled on UniFi Network
(one sidebar in three shapes, cards, meters, light and dark), offered by `setup.sh` and by
`openuf deps --install` where the flash had 4 MB to spare, and attached to every release from
v0.2.0. The owner discontinued it on 2027-01-01: the dashboard and the device page are what
openUF needs from a web interface, both carry their own styles, and a whole theme is a second
product to keep working against every LuCI change. The package directory, its build and its
install paths are gone from the tree; its history is in git (the tag v0.5.2 is the last that has it).

What that leaves, and why:

- **Nothing installs or updates it.** `setup.sh` has no theme question (`--theme` and
  `--no-theme` are still accepted, so an unattended command line from before keeps working;
  `--theme` warns). `openuf deps --install` adds no theme and `--check` has no `theme`
  member. `openuf ota` updates `openuf` and `luci-app-openuf` only, also from a release that
  still attaches the theme (`--tag`, the way back).
- **An installed theme is left alone.** The two production APs have it. An unattended update
  that changed how all of LuCI looks would be the surprise; a theme whose files are on the
  device keeps rendering. The updater, `openuf deps --install` and `setup.sh` each say that
  it is discontinued and name the command below.
- **`openuf deps --remove-theme` is the way out, and the order in it is the point.** The
  theme's uci-defaults had set `luci.main.mediaurlbase=/luci-static/halo` on a first install
  (or the user picked `halo-dark`/`halo-light`) and registered `luci.themes.Halo`,
  `HaloDark` and `HaloLight`. The command points LuCI at another theme FIRST -- Bootstrap
  when its templates are on the disk, else another registered theme, else it installs
  `luci-theme-bootstrap`, else it refuses and the theme stays -- then removes the package,
  deletes the three entries and clears LuCI's caches; a removal the package manager refuses
  puts `mediaurlbase` back. A theme the user had already switched away from is removed
  without touching their choice. The package's own postrm resets to Bootstrap without
  checking that Bootstrap is installed, which is why a bare `apk del luci-theme-halo` is
  not what the documentation gives. `tests/test_deps.lua` covers each branch against stubs;
  it has not been run on a device.
- **`luci-theme-bootstrap` on a device that had no LuCI.** `luci-app-openuf` depends on
  `luci-base`, which brings no theme, and LuCI renders nothing without one; Halo used to be
  that theme where it was accepted. `setup.sh`'s web install now adds `luci-theme-bootstrap`
  to its optional packages when no theme's templates are on the disk. It is not a package
  dependency: that would pull Bootstrap onto a device that runs another theme, and make an
  update depend on the feeds.
- **The dashboard keeps Halo's token names as the first choice in its variable chains**
  (`dashboard.css`), with Bootstrap's own variables second and literals last, so it is
  right under Bootstrap and still right on a device that keeps the theme. The device page
  never read a theme's variables.
- The logo the README shows moved from the theme to `docs/logo.svg`.

## Release workflow (GitHub Actions)

*Actions → Release → Run workflow*: pick the branch, then whether this is a **patch, minor
or major** release. The run finds the newest version tag by number (`v0.0.1` and `0.0.1`
both count; none means `0.0.0`), raises that part, refuses if the tag exists, and only
once the tree has passed verification creates the tag on the chosen branch and the
release with generated notes, so a failed run leaves no tag and no release behind. The
tag is the version: `PKG_VERSION`, `PKG_HASH` and the download URL in the Makefiles are
substituted from it in the build and never committed by the run. A tag pushed by hand
(`git push origin v0.1.0`) or a release published in the web UI (a *draft* fires nothing
until "Publish release") is built the same way: the run creates the release if there is
none and attaches the files if there is. Everything the run creates with the built-in
token never re-triggers the workflow, and a release made in the web UI with a new tag
(which fires `push` and `release` together) is serialised by a concurrency group.

A fourth choice, **rebuild**, builds the newest version tag again and replaces its
files: for a run that failed after the tag and release were made, since a re-run of the
failed jobs uses the workflow file as it was, not the fix.

Lessons from the first attempts (2026-09-28/29): release `0.0.1` was published from the
web UI while the workflow listened only for pushed `v*.*.*` tags, so nothing ran;
`softprops/action-gh-release` updating that release failed with "Invalid
target_commitish" because it re-sends the release's recorded target, the `packaging`
branch, which had been deleted after its merge (the run now uses `gh` and never updates
a release, only creates one or uploads to it); and `v0.0.2`'s package jobs failed in
`openwrt/gh-action-sdk`'s init-script check, which runs `git diff` inside the mounted
feed directory, not a git repository in the container, so it fails on git before shfmt
sees anything (`NO_SHFMT_CHECK: true`; there is no `files/*.init` to check, and the init
script is syntax-checked in `verify`).

1. **verify**: Lua 5.1 + luarocks, `lua tests/run_tests.lua`, `sh tools/dist.sh --verify`,
   `bash -n` and `dash -n` on the shell files; upload `openuf-<ver>.tar.gz` as the release
   archive and record its sha256.
2. **build** (matrix): `openwrt/gh-action-sdk` with `FEED_DIR: package`, once against a
   24.10 SDK (produces `.ipk`) and once against a 25.12 SDK (produces `.apk`). Both packages
   are `PKGARCH:=all`, so one architecture per format is enough. The luci app's Makefile
   includes `luci.mk` from the SDK's luci feed; the same file is included as `../../luci.mk`
   when it lives inside `openwrt/luci`.
3. **publish**: attach the `.ipk`, `.apk` and the source archive to the release.

Formalities the feeds check on submission: `PKG_MAINTAINER`, `PKG_LICENSE:=GPL-3.0-or-later`,
`PKG_LICENSE_FILES:=LICENSE NOTICE`, two-space metadata blocks and tabbed recipes, unindented
`conffiles`, procd init, an executable answering `--version` with `PKG_VERSION`, tabs in the
JavaScript (`js-beautify -t -a -j -w 110`), a `.pot` under `po/templates`.

## One install path per device (2026-10-19)

A Deco M4R set up with `setup.sh` (then a file install under `/opt/openuf`) and later given
the `openuf` and `luci-app-openuf` packages appeared in the controller as two devices. The
init script runs `/usr/lib/openuf` whenever it exists, so the package's copy took over with
the package's `/etc/config/openuf` (`modelmap auto`), not the `conf.lua` the interview had
written -- a different profile is a different `lan_cpueth`, which is a different identity
MAC. `setup.sh` is therefore the one entry point and never mixes the two:

- its interview asks **headless?** (default no): the web install fetches the `.apk`/`.ipk`
  files of the latest GitHub release (`OPENUF_RELEASE_URL`, or `OPENUF_PKG_DIR` for files
  already on the device), installs `openuf` + `luci-app-openuf` in one transaction with `apk add --allow-untrusted` /
  `opkg install`, writes the answers to `/etc/config/openuf` (a generated profile as the
  `custom` device + `port` sections), creates the adoption account through the new
  `openuf bootstrap-account` (`hook/openuf-bootstrap.sh`) and removes a leftover
  `/opt/openuf`; headless is the file install as before;
- `install.sh install` refuses when `/usr/lib/openuf/inform.lua` exists;
- the package's `postinst-pkg` warns when `/opt/openuf/inform.lua` exists and says how to
  carry the configuration over.

Testing this in the VM found a second bug: on apk, `apk info -e hostapd` is true for
`wpad-basic-mbedtls` (it PROVIDES hostapd), so `setup.sh`'s packages phase believed a full
wpad was installed and skipped the swap -- on every 25.12 device, which then had an openUF
that never starts. The phase now decides by the binary (`wnm_sleep_mode` in
`/usr/sbin/hostapd`, as the init script does), and every `pkg_installed` on apk (setup.sh,
install.sh, openuf-deps.sh) matches the exact package line of `apk list -I`.

A third, found when the new hook ran in the VM: `install.sh` hashed the bootstrap account's
password with `openssl passwd -6`, and a stock image has no `openssl` binary (lua-openssl
brings the library only, the CLI is `openssl-util`) -- the hash came out empty and the
account had no password at all. `hook/openuf-bootstrap.sh` now creates the account locked
(`!`), then hashes with what the image has (the openssl CLI; busybox `passwd -a sha512`
fed on stdin under `setsid`, so it does not ask the terminal; `uhttpd -m`), and says so
when none of them worked -- locked beats open. `install.sh` calls the same hook.

A fourth, found on AP2 on 2026-10-25 -- the first L2 adoption of a device through the mobile
app since the hook existed: dropbear checks a login's shell against `/etc/shells` before the
password (`getusershell(3)`; the code is the same in 24.10's 2024.86 and 25.12's 2025.89), and
OpenWrt's base-files has shipped that file with `/bin/ash` alone since 2006. The forced shell was
never listed, so every `ubnt` login on a real device was `User 'ubnt' has invalid shell,
rejected` (three attempts from the gateway in twelve seconds) and the app fell back to asking
for root credentials. It had only ever passed against the validation container's OpenSSH, which
has no such check. The hook now registers the shell, repairs an existing account's entry when
run again, and `install.sh uninstall` removes it.

A fifth, in the v0.2.2 packages the SDK built (AP2, 2026-10-26): LuCI's `luci.mk` runs every
`.css` under `htdocs` through `csstidy --template=highest`, which merges selectors that share
declarations across the whole file (the cascade order goes with it) and rebuilds `margin`/`padding`
shorthands by splitting on spaces, so `margin: calc(-1 * var(--card-py)) …` came out as
`margin:calc(-1;` -- an unclosed paren the browser reads as one declaration running to the end
of the file. Chrome kept 145 of the theme's 869 rules; the login page had no styling and the
sidebar neither opened nor collapsed (the Halo theme's, discontinued 2027-01-01; the
dashboard's stylesheet lost 17 of its 143 rules the same way). `luci-app-openuf` sets
`LUCI_MINIFY_CSS:=0` (luci-theme-footstrap's precedent, for `:has()` and `color-mix()`). JS
minification stays on: jsmin's output for these files is byte for byte what the device ran,
passes a syntax check, and keeps template and regex literals intact.

The release workflow attached `luci-theme-halo` from v0.2.0 until the theme was discontinued
on 2027-01-01; releases after that ship `openuf` and `luci-app-openuf` only, as v0.1.8 and
earlier did.

## Order of work

1. `package/openuf` plus the UCI loader, with `install.sh`, `update.sh` and `deploy.sh` kept
   until the package has parity. Installable with `apk add ./openuf.apk`.
   **Done 2026-09-29** (branch `packaging`): `openuf/uciconf.lua` (+ `tests/test_uciconf.lua`),
   both daemons and the hook honour `/etc/config/openuf` when it has a `main` section, the
   init script finds either prefix, refuses a configuration that does not load and restarts
   on a change to `openuf`, `openuf-cli.sh` is `/usr/bin/openuf` on both install paths,
   `package/openuf/` is the feed directory, `tools/release-archive.sh` makes the source
   archive. Trialled on AP2 the same day by hand-installing the archive the way the
   Makefile does (`/usr/lib/openuf`, the new init script, `/etc/config/openuf` mirroring its
   conf.lua): both daemons ran under UCI with the same identity MAC, `openuf --version` and
   `status` answered, an unknown preset was refused at start by name with no daemon left
   running, `reload` after fixing it brought both back, and the `/opt` install was restored.
   Not yet run through an SDK: no docker on the dev machine, so the first tag is the first
   real build.
2. The release workflow, producing both formats. **Written 2026-09-29**, unverified until
   the first tag; the SDK image tags and `gh-action-sdk` inputs are the parts to check.
3. `luci-app-openuf` with the status page and the preset-only settings. **Done 2026-09-29:**
   `openuf probe status|presets` (hook/probe.lua, the daemon's own description of how the
   configuration resolved, authkey never included) is the single source the UI reads; the
   ucode backend `luci.openuf` adds the service state and the optional-package check;
   views `overview` (state, device, WLANs, packages, ledger, restart / scan / forget with a
   confirm), `settings` (form.Map on `openuf.main` with tabs; profile and identity locked
   while adopted; a tarball install is seeded from the probe so its first save changes only
   the source) and `log`. Tried live on AP2's LuCI (25.12.5): all three pages render with a
   clean console; a Save & Apply on the tarball-installed AP2 created `/etc/config/openuf`
   from the seed, the reload trigger restarted both daemons the second the file was written,
   the identity MAC and informs were unchanged, and the overview then reported the UCI
   source; the Scan button ran `openuf 11k-scan` through the ACL and the daemon consumed it.
   Three things found only by running it: LuCI's `uci.load` rejects a missing file (so
   install.sh now creates an empty `/etc/config/openuf`), lua-cjson encodes an empty table
   as `{}` (every list from the probe is guarded in JS), and buttons inside a polled block
   are re-created under the cursor (rendered once, outside it). The log view fetches the
   whole ring buffer with `-e ^` and filters client-side: ubox's `-e daemon` matched nothing.
4. Discovery, the custom forms, the mapping section, export, convert-to-AP.
   **Done 2026-09-29** (uncommitted, branch `packaging`): `openuf probe discover` and
   `export` in `hook/probe.lua` with three `/etc/board.json` fixtures (DSA, swconfig
   untagged and tagged CPU) in `tests/test_probe.lua`; the custom sections, the mapping
   rules and the export modal in `settings.js`; `openuf-convert` (`--check`, `--convert`,
   `--revert`) ported from `setup.sh`'s conversion phase; `getConvertState`, `convert`
   and `revert` in the backend; the revert button on the Overview; the status widget.
   Tried live on AP2: discovery reported the DSA layout, five sockets, both radios with
   their UCI names and the LEDs with what procd drives; the custom forms rendered seeded
   from it; a Save & Apply moved AP2 onto the custom profile with the identity MAC and
   the informs unchanged; the export modal produced a file that loads and passes the
   daemon's checks; `openuf-convert --check` said `ap`; AP2 was then put back on the
   shipped profile. Found only by running it: a custom identity leaves the cosmetic
   `fw.buildtime`/`factoryver` unset and `announce.lua` crash-looped on the nil (the loader
   now defaults them to empty), `m.lookupOption` exists only after the map has rendered,
   and hiding a section means hiding its `.cbi-section` ancestor, not the inner container.
   **Not run on hardware**: `--convert` and `--revert`, for want of a router to convert;
   their refusals and the backup/stamp round trip are what to watch on the first one.
