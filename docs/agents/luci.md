# The LuCI app, the dashboard and the device page: landmines

Part of the agent notes: [CLAUDE.md](../../CLAUDE.md) is the index and holds the hard constraints.

Read before changing anything under `package/`. PACKAGING.md is the blueprint; the two install
prefixes and `/etc/config/openuf` are in [installers.md](installers.md).

- **The SDK build minifies CSS with csstidy, and csstidy breaks this CSS.** `luci.mk` runs
  `csstidy --template=highest` on every stylesheet under `htdocs`: selectors sharing declarations
  are merged across the file and `margin`/`padding` shorthands are rebuilt by splitting on spaces,
  so a `calc(-1 * …)` margin became `margin:calc(-1;` and the browser dropped every rule after it
  (v0.2.2 on AP2, 2026-10-26: the Halo theme's unstyled login and unusable sidebar, and 17 of
  the dashboard's 143 rules gone). `luci-app-openuf` sets
  `LUCI_MINIFY_CSS:=0` before including `luci.mk`; keep it, and keep jsmin (its output was
  verified byte for byte against luci-base's `jsmin.c`). A package that renders fine from the
  tree and badly from a release is this until proven otherwise: compare the device's file with
  the tree's, and count what Chrome parses (`new CSSStyleSheet().replaceSync(text).cssRules`).
- **The device page is a uhttpd ucode handler that uhttpd loads ONCE, at start.**
  `luci-app-openuf`'s uci-defaults puts `/cgi-bin/luci=/usr/share/ucode/openuf/gate.uc` into
  `uhttpd.*.ucode_prefix` (replacing LuCI's own line, or adding it where stock 25.12 serves
  LuCI as the `/www/cgi-bin/luci` CGI script -- a ucode prefix wins over the CGI file). A
  changed `gate.uc` does nothing until uhttpd restarts; the package's postinst restarts it only
  when uhttpd is already running the gate (an upgrade), so a first install takes over at the
  reboot, as asked. The gate fails OPEN to LuCI on any error. `openuf.web.portal` is read per
  request and needs no restart.
- **uhttpd's ucode handler passes no `DOCUMENT_ROOT`, and LuCI breaks quietly without it**:
  `L.env.documentroot` is null, LuCI lists `null/luci-static/resources/preload`, rpcd refuses,
  and no preload script (ours: *Exit LuCI mode*) ever loads. `gate.uc` supplies uhttpd's
  `home` before dispatching. Anyone running LuCI's own `uhttpd.uc` handler has the same gap.
- **The page switch is `openuf.web.portal`, never `openuf.main.*`.** A `main` section is what
  makes UCI replace `conf.lua` (uciconf.lua); creating one on a tarball install to hold a web
  option would move the identity MAC. The portal therefore writes `main` only where it
  already exists and shows openUF's fields read-only otherwise.
- **A LuCI MultiValue/ListValue with no choices throws and blanks the whole page**
  (`Cannot convert undefined or null to object` in ui.js): build such an option only when
  there is something to choose (settings.js' radio picker on a board with no radio).
- **The overview's Updates section never asks GitHub by itself, and its update outlives the
  request that started it.** `openuf ota --check` runs on the button only; `--start` is
  detached and `--status` is polled (see installers.md, "Changing `openuf-ota.sh`"). The ACL
  splits them: `--check` and `--status` under read, `--start --tag *` under write
  (`tests/test_acl.lua`). `dom.content()` renders a `null` in its list as the text "null":
  build the list without it.
- **cgi-exec refuses a command it is allowed to run whenever rpcd is busy; run `openuf`
  through `openufExec`.** cgi-io asks rpcd `session access` and waits 500 ms (`main.c`,
  `session_access`); rpcd answers one request at a time and the overview's `getStatus` holds
  it for 0.89 s (AP2, 2026-12-31: the question took 0.89 s during a getStatus, 0.00 s
  otherwise). No answer is a 403, "Exec permission denied" or "Access to command denied by
  ACL". About one command in ten, and nearly every one made at page load: `roamingBlock`
  told a device with rrb-unifi running to update openUF. `openufExec` in `overview.js`
  retries a `PermissionError` (a refused command has not run) and nothing else. A faster
  `getStatus` (under 500 ms) would remove the cause; it forks `openuf probe`, a Lua start.
- **The overview's "Roaming with UniFi access points" section** (`roamingBlock`, 2026-12-22)
  follows the Updates section's rules: rendered once outside the polled block, `openuf roaming
  --status` read once (it touches no network), `--start` detached and `--status` polled in a
  modal. A device whose openuf package predates `openuf roaming` answers with nothing: the
  section then says to update openUF and shows no button.
- **The overview's "Spectrum Analyzer" section** (`airviewBlock`, 2027-01-01) is `roamingBlock`
  again for `openuf airview`: read once, `--start` detached, `--status` polled in a modal.
  Its success label for spectrum data is for measured radios only (`st.radios`, counted by the
  hook the way the plugin's probe decides: airview's `icap` reader installed and a phy with
  mt76's `icap` debugfs file, tested with `-e` because reading that file runs a capture).
  With the plugin's test source on it says so in a warning label, and otherwise that no radio
  can be measured.
  `st.supported == false` (an openUF without the plugin callbacks) hides the button. Seen in
  the test VM on Bootstrap (2027-01-01) in its not-installed and failed-install states; the
  installed states have not been seen, no package exists yet.
- **There is no theme package any more: `luci-theme-halo` was discontinued on 2027-01-01, and
  the dashboard and the device page must look right on LuCI's stock Bootstrap.** Style a new
  page through Bootstrap's variables (`--background-color-high`, `--text-color-high`,
  `--primary-color-high`, `--border-color-medium`...; `:root[data-darkmode="true"]` for dark)
  with a literal last, and through LuCI's own classes (`table`, `tr`, `td`, `btn`,
  `cbi-section`, `label`, `alert-message`): there is nothing else to lean on.
  `dashboard.css` still names Halo's tokens (`--bg`, `--surface`, `--text`...) FIRST in each
  chain, on purpose: a device set up before that date may still run the theme, which defines
  none of Bootstrap's variables, and the page would fall to the light literals on its dark
  background. Do not "tidy" them away while such devices exist. `portal.css` defines every
  token it uses and reads nothing from LuCI.
- **A device that has the theme keeps it until its owner runs `openuf deps --remove-theme`.**
  No updater, installer or package script removes it, and none may delete its files or its
  `luci.themes.*` entries without first moving `luci.main.mediaurlbase` to a theme whose
  templates exist (`/usr/share/ucode/luci/template/themes/<name>/header.ut`): the theme's
  uci-defaults made it LuCI's active theme, and LuCI pointed at a theme that is gone renders
  nothing. `luci-base` brings no theme either, so `setup.sh` adds `luci-theme-bootstrap` on a
  device that has none. The reasoning is in PACKAGING.md, "The Halo theme"; the branches are
  in `tests/test_deps.lua`.
