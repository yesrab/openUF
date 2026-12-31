# Writing an openUF plugin

A plugin lets a recipe that openUF does not ship, typically one that needs extra software on
the AP, add or change the UCI options of the WLANs openUF provisions. It lives in its own
project; openUF only offers the hook. **Third-party plugins are unsupported by openUF**, and
**a plugin is Lua running as root**, with the same trust as `conf.lua`. openUF does not
sandbox it. Enable only code you have read.

The hook and its contract are jonasevcik/openUF's (`api = 1`, 2026-10-25), taken as they are
so that a plugin written for upstream runs here unchanged. The first one on real hardware is
d-malinowski's [rrb-unifi](https://github.com/d-malinowski/unifi-openwrt-roaming) plugin,
802.11r fast roaming with genuine UniFi access points, which `setup.sh` offers to install
(USAGE.md § 6) at a pinned release: `tests/test_rrb_unifi_compat.lua` runs that plugin through
this tree's hook on every suite run, and `tools/rrb-unifi-compat.sh` checks his latest release
both ways before the pin moves. Status here: unit-tested through `apply_config`; the rrb-unifi plugin ran on
its author's BT Home Hub 5A against a U7 Lite. ⚠️ No plugin has run on this tree's own APs yet.

## The contract

A plugin is the file `/etc/openuf/plugins/<name>.lua` (name: letters, digits, `_`, `-`). It
returns a table:

```lua
return {
    name = "myplugin",
    api  = 1,                       -- another number: refused, with a log line
    vap_options = function(extra, vap, ctx)
        if not vap.fast_roaming_enabled then return end   -- leave other WLANs alone
        extra.mobility_domain = "abcd"                    -- override a built-in option
        extra.hostapd_bss_options = {"ft_iface=vft0"}     -- a UCI list
        extra.reassociation_deadline = ctx.DELETE         -- remove an option
    end,
}
```

`vap_options` runs once per WLAN and radio on each controller push, **after every built-in
option is in `extra` and before it is written**. It runs for every WLAN, so check what you need
(`vap.ssid`, `vap.fast_roaming_enabled`, ...) and return early for the rest.

| Argument | Meaning |
|---|---|
| `extra` | The WLAN's UCI options as openUF built them: option name -> string, number, boolean, or list of strings/numbers, or `ctx.DELETE` to remove one. Edit it in place. |
| `vap` | A copy of the parsed controller WLAN without its passphrase (`ssid`, `radio`, `iapp_key`, `fast_roaming_enabled`, ...). Only the neutral fields documented in `inform.lua` are stable. |
| `ctx.DELETE` | Sentinel: `extra.opt = ctx.DELETE` removes the option. |
| `ctx.bssid(radio, ssid)` | The WLAN's live BSSID, or nil. |
| `ctx.cursor()` | A UCI cursor, for reading other configs. |
| `ctx.read_file(path)` | File contents, or nil. |
| `ctx.util` | `{bit, is_mac, valid_ifname, read_file}`: `bit` is the `band`/`bor`/`bxor`/`lshift`/`rshift` table. Use these instead of reaching into openUF's modules. |
| `ctx.log(msg)` | A line in the system log, prefixed with the plugin name. |

## Guard rails

- A plugin that is missing, does not load, has another `api`, raises, or returns a bad edit is
  logged (`logread | grep "openuf: plugin"`) and skipped for that WLAN; the push goes on.
- An edit is all or nothing: one bad option discards that plugin's changes for the WLAN.
- Option names must be `[A-Za-z0-9_]+` (libuci silently drops others). `device`, `mode`, `ssid`,
  `encryption`, `network`, `key` and every `openuf_*` stamp are reserved to openUF.
- Plugins run in the order they are listed; a later one sees an earlier one's edits.
- Capability bits (`wifi_caps` and friends) and the inform payload are not editable through
  `vap_options`: a plugin must never claim what the device cannot honour. A plugin that brings
  the device half of a controller feature has the two callbacks below instead.
- A plugin is loaded once per process: after editing it, `/etc/init.d/openuf restart`.
- **A UCI option must exist in the consumer.** Unknown options are stored and silently dropped.
  Check `/usr/share/schema/wireless.*.json` and `/usr/share/ucode/wifi/` on the device, and read
  the result back (`/var/run/hostapd-phy*.conf`), not just the UCI.

## Controller commands and the inform payload

Two optional callbacks, this tree's own since 2027-01-01. They are additive under `api = 1`:
a plugin that has them still loads on an openUF without them (they are just never called), so
keep a `vap_options`, an empty one if need be, because every loader requires it. Detect them
with `/opt/openuf/plugins.lua` containing `function M.inform`.

They are for a controller function whose device half is a separate program. The first user is
the Spectrum Analyzer: the controller only brokers a WebRTC session between the browser and the
access point, and the program that speaks WebRTC comes with the plugin.

```lua
return {
    name = "myplugin", api = 1,
    vap_options = function() end,
    cmd = function(name, msg, ctx)
        if name ~= "build-ssh-session" then return false end
        -- start the session msg.uuid ...
        return true                 -- taken: openUF does not ledger it as unhandled
    end,
    inform = function(ctx)
        return {
            fw_caps = 0x4,                          -- bits OR'ed into fw_caps
            scan_radio_caps2 = {radio1 = 0x40},     -- by radio name, see ctx.radios
            fields = {ssh_session_table = {}},      -- extra top-level payload fields
        }
    end,
}
```

| Callback | When | Contract |
|---|---|---|
| `cmd(name, msg, ctx)` | A controller `cmd` no built-in handler takes. | `msg` is a copy of the whole decoded message. Return `true` if it was yours; anything else passes it to the next plugin and finally to the unhandled ledger. A plugin cannot shadow a command openUF handles. Return quickly: the inform loop waits. |
| `inform(ctx)` | Every inform payload, once a heartbeat (once a second while the controller watches the device). | Return `nil` or a table with any of `fields`, `fw_caps`, `scan_radio_caps2`. Must be cheap: read a state file, do not run a scan. |

- `ctx` here is `{log, read_file, util}` as above, and in `inform` also `ctx.radios`: the radios
  with a live interface, `{name = "radio1", radio = "na", ifname = "phy1-ap0"}` each.
- `fields` adds top-level payload members only. A key openUF already reports is kept as openUF
  set it, and between plugins the first one wins. Values must be JSON (no functions, no NaN).
- `fw_caps` is a mask below 2^31. `scan_radio_caps2` ORs into `radio_caps2` of that radio's
  `scan_radio_table` entry; a name that is not one of this device's radios is dropped.
- A result with one bad member is dropped whole, with a log line, and the inform goes on.
- **Claim a bit only while the thing behind it works.** The controller shows UI for a claimed
  bit and sends commands for it; a plugin whose helper is missing or has died must return no
  bits, so the feature disappears instead of failing. This is the same rule openUF follows.

## Enabling, disabling, uninstalling

Nothing in the plugin directory loads unless named. Three sources, merged (duplicates run once):

1. `config.plugins = {"myplugin"}` in `conf.lua` (a file the user owns; a tarball install).
2. `list plugin 'myplugin'` in `openuf.main` of `/etc/config/openuf` (a UCI-managed device:
   the LuCI settings page has the list).
3. `/etc/openuf/plugins.enabled`: one name per line, `#` starts a comment. **An installer
   should use this one**: append or delete a line, never edit `conf.lua` or the user's UCI.
   `/etc/openuf/` survives a sysupgrade.

**Applying.** openUF rebuilds every `openuf_` WLAN section on each push, so a plugin needs no
teardown of its own options. A restart alone does not push, because the controller answers noop
while the config version matches. openUF therefore remembers a fingerprint of the requested names
and of each plugin file's content in `state.json`; at startup, if it has changed since the last
push, openUF forgets its config version and the controller pushes again. Force Provision in the
controller makes it immediate, and is the fallback. The cost: a changed plugin set makes one
extra push, and the push reloads hostapd's settings (not a restart).

**Uninstall order** (matters when the options refer to something the plugin installed, like a veth):

1. Remove the name from `plugins.enabled` (and `conf.lua` / UCI), restart openUF.
2. Wait for the re-push, or Force Provision.
3. Confirm the option is gone: `uci show wireless | grep <option>`.
4. Only then remove what the plugin installed outside UCI. That part is the plugin's own job
   (rrb-unifi-setup's `uninstall` does exactly this).

## Versions and detection

- The hook is present when `/opt/openuf/plugins.lua` exists; its `M.API` is the number. On a
  package install `/opt/openuf` is a symlink to `/usr/lib/openuf`, kept for exactly this check.
- `api` changes only for a breaking change to the contract above. New `ctx` fields and new optional
  callbacks are additive and keep the same `api`, so feature-detect (`if ctx.thing then`).
- A bump is announced under "upgrade notes" in the release notes and here. A plugin declaring an
  `api` openUF does not speak is refused with a log line, never a crash.
- `openuf probe status` lists every requested plugin with its load state (the LuCI overview shows
  the same), and `tools/check.sh` prints the enabled names.

## Testing a plugin

`openuf/plugins.lua` has two seams, `M._read_file` and `M._log`, and `M.vap_options(extra, vap, cfg,
env)` can be called with a fake `env` (`DELETE`, `bssid`, `cursor`). `tests/test_plugins.lua` shows
both that and a full run through `ucihelper.apply_config` with a recording mock cursor. Keep in mind:
a mock accepts what libuci would drop, so check names against `[A-Za-z0-9_]+` yourself, and verify
on a device before claiming a plugin works.
