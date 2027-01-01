#!/bin/sh
# openuf-airview -- install the airview plugin: the controller's Spectrum
# Analyzer (Network 11.2 and later), served by a WebRTC helper and an openUF
# plugin from the separate openuf-airview project.
#
#   openuf airview --status     JSON: what is installed, and how a running or
#                               finished install is doing
#   openuf airview --install    install it now, in the foreground
#   openuf airview --start      the same, detached (the web UI: the install
#                               restarts openUF and must outlive the request
#                               that started it); --status follows it
#   openuf airview --remove     disable and remove the plugin and its package
#
# It is a native program, so unlike a Lua plugin it comes as a package built
# for this device's architecture and OpenWrt series: the file
#   openuf-airview-<version>-<series>-<arch>.<ipk|apk>
# of the release pinned below, checked against the .sha256 published next to
# it (that catches a damaged download; what vouches for the content is the
# pinned tag). The package brings /usr/bin/openuf-rtc, the spectrum source
# script and the plugin; this script then copies the plugin into
# /etc/openuf/plugins, enables it in /etc/openuf/plugins.enabled and restarts
# openUF. An architecture the release has no file for is refused with that
# said.
#
# The plugin claims the Spectrum Analyzer only for a radio it has a spectrum
# reader for; on other hardware it is installed and stays silent.
#
# Environment (tests, and a device without internet):
#   OPENUF_AIRVIEW_FILE   a package file already on the device; nothing is
#                         fetched and no checksum is asked for
#   OPENUF_AIRVIEW_ROOT   a scratch root every path is taken under (tests)

AIRVIEW_REPO=${OPENUF_AIRVIEW_REPO:-yesrab/openuf-airview}
# Nothing older than v0.1.2 works on a device: 0.1.0 linked OpenWrt's OpenSSL,
# which is built without DTLS, so every handshake failed; 0.1.1 sent text
# frames and the controller's page only decodes binary ones (AP2, 2027-01-02).
# v0.2.0 is the first with a reader for a real radio (mt76's raw IQ capture).
AIRVIEW_TAG=v0.2.0

ROOT=${OPENUF_AIRVIEW_ROOT:-}
RUN=$ROOT/tmp
STATE_DIR=$ROOT/etc/openuf
INITD=$ROOT/etc/init.d
PKG_DIR=$ROOT/usr/lib/openuf
TAR_DIR=$ROOT/opt/openuf
BIN=$ROOT/usr/bin/openuf-rtc
SOURCE=$ROOT/usr/libexec/openuf-airview/source
# airview's reader for MediaTek radios, and where a driver that can capture
# shows it. Stock mt7915e has no such file.
ICAP=$ROOT/usr/libexec/openuf-airview/icap
DEBUGFS=$ROOT/sys/kernel/debug/ieee80211
SHIPPED=$ROOT/usr/share/openuf-airview/airview.lua
RELEASE_FILE=$ROOT/etc/openwrt_release
PKG_FILE=${OPENUF_AIRVIEW_FILE:-}

STATUS=$RUN/openuf-airview.status
LOG=$RUN/openuf-airview.log
LOCK=$RUN/openuf-airview.lock
WORK=$RUN/openuf-airview.d

say()  { printf '%s\n' "$*"; }
warn() { printf 'openuf-airview: %s\n' "$*" >&2; }

json_esc() {
	sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/	/\\t/g' | awk '{ printf "%s%s", (NR > 1 ? "\\n" : ""), $0 }'
}
json_str() { if [ -n "$1" ]; then printf '"%s"' "$(printf '%s' "$1" | json_esc)"; else printf null; fi; }
json_bool() { if [ "$1" = 1 ]; then printf true; else printf false; fi; }

# ─── Download ───────────────────────────────────────────────────────────────
# fetch <url> <dest> [header]. Certificate verification is each client's
# default and is never turned off here. FETCH_WHY: the client's exit code, in
# words (uclient-fetch and wget share them: 4 no connection, 5 certificate,
# 8 HTTP error -- which for a release file means "no such file").
FETCH_WHY=""
fetch() {
	_host=${1#*://}; _host=${_host%%/*}
	FETCH_WHY="no download client (uclient-fetch, curl or wget)"
	if command -v uclient-fetch >/dev/null 2>&1; then
		uclient-fetch -q -T 20 ${3:+"--header=$3"} -O "$2" "$1" 2>/dev/null && return 0
		case $? in
			4) FETCH_WHY="no connection to $_host (timeout or DNS)" ;;
			5) FETCH_WHY="the certificate of $_host could not be verified (is the clock right? $(date 2>/dev/null))" ;;
			8) FETCH_WHY="$_host answered with an HTTP error" ;;
			*) FETCH_WHY="the download from $_host failed" ;;
		esac
	fi
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL -m 120 ${3:+-H "$3"} -o "$2" "$1" 2>/dev/null && return 0
		[ -n "$FETCH_WHY" ] || FETCH_WHY="the download from $_host failed"
	fi
	if command -v wget >/dev/null 2>&1 && [ "$(readlink -f "$(command -v wget)" 2>/dev/null)" != /bin/uclient-fetch ]; then
		wget -q -T 20 ${3:+"--header=$3"} -O "$2" "$1" 2>/dev/null && return 0
	fi
	return 1
}

# The API address of a release file, from the release's JSON. github.com
# itself is the host OpenWrt 25.12's uclient-fetch often cannot reach, while
# api.github.com answers (docs/agents/installers.md, "Downloads from
# GitHub"); the plain download link is the second try. Lua and cjson are
# openUF's own dependencies.
asset_api_url() {   # release.json name
	# Through the environment: `lua -e CODE file` would run the file as a
	# script, which is how this returned nothing for the first real release
	# and left only the github.com route (the test VM, 2027-01-01).
	AIRVIEW_JSON="$1" AIRVIEW_NAME="$2" lua -e '
		local ok, cjson = pcall(require, "cjson")
		if not ok then return end
		local f = io.open(os.getenv("AIRVIEW_JSON"), "r"); if not f then return end
		local okd, rel = pcall(cjson.decode, f:read("*a")); f:close()
		if not okd or type(rel) ~= "table" or type(rel.assets) ~= "table" then return end
		local want = os.getenv("AIRVIEW_NAME")
		for _, a in ipairs(rel.assets) do
			if type(a) == "table" and a.name == want and type(a.url) == "string" then io.write(a.url) return end
		end' 2>/dev/null
}

fetch_asset() {   # release.json name dest
	_api=$(asset_api_url "$1" "$2")
	if [ -n "$_api" ] && fetch "$_api" "$3" "Accept: application/octet-stream" && [ -s "$3" ]; then
		return 0
	fi
	fetch "https://github.com/$AIRVIEW_REPO/releases/download/$AIRVIEW_TAG/$2" "$3" && [ -s "$3" ]
}

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" 2>/dev/null | awk '{print $1}'
	elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}'
	fi
}

# ─── This device ────────────────────────────────────────────────────────────
release_val() { sed -n "s/^$1=['\"]\{0,1\}\([^'\"]*\).*/\1/p" "$RELEASE_FILE" 2>/dev/null | head -1; }
dev_arch() { release_val DISTRIB_ARCH; }
# 25.12.7 -> 25.12; a snapshot ("SNAPSHOT") has no series and gets no file.
dev_series() { release_val DISTRIB_RELEASE | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p'; }
pkg_fmt() { if command -v apk >/dev/null 2>&1; then echo apk; else echo ipk; fi; }

plugin_enabled() {
	sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//' "$STATE_DIR/plugins.enabled" 2>/dev/null | grep -qxF airview
}

openuf_dir() {
	if [ -f "$PKG_DIR/inform.lua" ]; then printf '%s' "$PKG_DIR"
	elif [ -f "$TAR_DIR/inform.lua" ]; then printf '%s' "$TAR_DIR"
	fi
}

# The plugin works through two callbacks (`cmd`, `inform`) that openUF's
# plugin loader has had since 2027-01-01. On an older openUF it would load
# and do nothing, which looks like a broken install: refuse instead.
openuf_has_hooks() {
	_d=$(openuf_dir)
	[ -n "$_d" ] && grep -q 'M\.inform' "$_d/plugins.lua" 2>/dev/null
}

# ─── --status ───────────────────────────────────────────────────────────────
status_val() { sed -n "s/^$1=//p" "$STATUS" 2>/dev/null | head -1; }
status_set() {   # state step message
	{
		printf 'state=%s\nstep=%s\nmessage=%s\n' "$1" "$2" "$3"
		printf 'pid=%s\nat=%s\n' "$$" "$(date +%s)"
	} > "$STATUS.new" 2>/dev/null && mv "$STATUS.new" "$STATUS"
}

do_status() {
	_state=$(status_val state); _msg=$(status_val message); _step=$(status_val step)
	[ -n "$_state" ] || _state=idle
	if [ "$_state" = running ]; then
		_pid=$(status_val pid)
		# The install died without saying so: do not leave the page spinning.
		# (--start writes "start" under its own short-lived pid a moment
		# before the detached run writes its own: allow that hand-over.)
		_age=$(( $(date +%s) - $(status_val at || echo 0) ))
		if [ "$_step" = start ] && [ "$_age" -lt 20 ] 2>/dev/null; then
			:
		elif [ -z "$_pid" ] || ! kill -0 "$_pid" 2>/dev/null; then
			_state=failed
			_msg="the install stopped before it finished (during: ${_step:-start}). The log below says how far it got"
		fi
	fi
	_helper=0; _plugin=0; _enabled=0; _hooks=0; _test=0; _ver=""
	if [ -x "$BIN" ] && [ -f "$SOURCE" ]; then
		_helper=1
		_ver=$("$BIN" --version 2>/dev/null | awk 'NR == 1 { print $2 }')
	fi
	[ -f "$STATE_DIR/plugins/airview.lua" ] && _plugin=1
	plugin_enabled && _enabled=1
	openuf_has_hooks && _hooks=1
	sed 's/#.*//' "$STATE_DIR/airview.conf" 2>/dev/null | grep -qE '^[[:space:]]*test[[:space:]]*=[[:space:]]*1[[:space:]]*$' && _test=1
	_installed=0
	[ "$_helper" = 1 ] && [ "$_plugin" = 1 ] && [ "$_enabled" = 1 ] && _installed=1
	# How many radios airview can measure. -e, never a read: reading the
	# file runs a capture. Counted the way the plugin's probe decides, so
	# the page does not promise a radio the controller is not told about.
	_radios=0
	if [ -x "$ICAP" ]; then
		for _f in "$DEBUGFS"/*/mt76/icap; do
			[ -e "$_f" ] && _radios=$((_radios + 1))
		done
	fi
	printf '{"state":"%s","step":%s,"message":%s,"installed":%s,"version":%s,"pinned":"%s","helper":%s,"plugin":%s,"enabled":%s,"supported":%s,"test_source":%s,"radios":%s,"arch":%s,"series":%s,"log":%s}\n' \
		"$_state" "$(json_str "$_step")" "$(json_str "$_msg")" \
		"$(json_bool "$_installed")" "$(json_str "$_ver")" "$AIRVIEW_TAG" \
		"$(json_bool "$_helper")" "$(json_bool "$_plugin")" "$(json_bool "$_enabled")" \
		"$(json_bool "$_hooks")" "$(json_bool "$_test")" "$_radios" \
		"$(json_str "$(dev_arch)")" "$(json_str "$(dev_series)")" \
		"$(json_str "$(tail -n 60 "$LOG" 2>/dev/null)")"
}

# ─── The install ────────────────────────────────────────────────────────────
fail() {   # step message
	status_set failed "$1" "$2"
	warn "$2"
	rm -rf "$WORK" "$LOCK"
	exit 1
}

need_root() {
	# Root, unless every path was pointed at a scratch root (the tests).
	[ "$(id -u 2>/dev/null || echo 0)" = 0 ] || [ -n "$ROOT" ] || { warn "must run as root"; exit 1; }
}

restart_openuf() {
	if [ -x "$INITD/openuf" ]; then
		"$INITD/openuf" restart >/dev/null 2>&1 && say "openUF restarted"
	fi
}

do_install() {
	need_root
	mkdir -p "$RUN" 2>/dev/null
	if ! mkdir "$LOCK" 2>/dev/null; then
		_o=$(cat "$LOCK/pid" 2>/dev/null)
		if [ -n "$_o" ] && kill -0 "$_o" 2>/dev/null; then
			warn "an install is already running (pid $_o)"; exit 1
		fi
		rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || { warn "cannot create $LOCK"; exit 1; }
	fi
	echo $$ > "$LOCK/pid"
	rm -rf "$WORK"; mkdir -p "$WORK" || fail fetch "cannot create $WORK"

	[ -n "$(openuf_dir)" ] || fail check "openUF is not installed under $PKG_DIR or $TAR_DIR"
	openuf_has_hooks || fail check "this openUF is older than the plugin needs (its plugin loader has no cmd/inform callbacks); update openUF first"

	# ── fetch ──
	_fmt=$(pkg_fmt)
	if [ -n "$PKG_FILE" ]; then
		[ -f "$PKG_FILE" ] || fail fetch "OPENUF_AIRVIEW_FILE=$PKG_FILE is not a file"
		_pkg=$PKG_FILE
		say "package from $_pkg"
	else
		_arch=$(dev_arch); _series=$(dev_series)
		[ -n "$_arch" ] || fail check "cannot read this device's architecture from $RELEASE_FILE"
		[ -n "$_series" ] || fail check "this is not a numbered OpenWrt release ($(release_val DISTRIB_RELEASE)); there is no package built for it"
		_name="openuf-airview-${AIRVIEW_TAG#v}-$_series-$_arch.$_fmt"
		status_set running fetch "downloading $_name"
		say "fetching $_name ($AIRVIEW_TAG)"
		if ! fetch "https://api.github.com/repos/$AIRVIEW_REPO/releases/tags/$AIRVIEW_TAG" "$WORK/release.json"; then
			# The API answering "no" is an answer: the release is not there.
			# Going on to github.com would end in its timeout and blame the
			# connection (the test VM, 2027-01-01, before any release existed).
			case "$FETCH_WHY" in
				*"HTTP error"*) fail fetch "release $AIRVIEW_TAG of $AIRVIEW_REPO was not found on GitHub (not published yet, or not public)" ;;
			esac
			# Unreachable API: the download still has its second route.
			: > "$WORK/release.json"
		fi
		_pkg=$WORK/$_name
		if ! fetch_asset "$WORK/release.json" "$_name" "$_pkg"; then
			# A release that exists but has no file by this name: say what
			# is missing, not "download failed".
			if [ -s "$WORK/release.json" ] && grep -q '"assets"' "$WORK/release.json"; then
				fail fetch "release $AIRVIEW_TAG has no package for $_arch on OpenWrt $_series ($_name)"
			fi
			fail fetch "could not download $_name: $FETCH_WHY"
		fi
		fetch_asset "$WORK/release.json" "$_name.sha256" "$WORK/sha" \
			|| fail fetch "could not download the checksum of $_name: $FETCH_WHY"
		status_set running check "checking the download"
		_want=$(awk 'NR == 1 { print $1 }' "$WORK/sha"); _got=$(sha256_of "$_pkg")
		[ -n "$_got" ] && [ "$_got" = "$_want" ] \
			|| fail check "the download does not match its checksum (got ${_got:-unreadable}); nothing was installed"
		say "checksum ok"
	fi

	# ── install the package ──
	status_set running install "installing the package"
	if [ "$_fmt" = apk ]; then
		apk add --allow-untrusted "$_pkg" || fail install "apk could not install the package; its output is in the log"
	else
		opkg install "$_pkg" || fail install "opkg could not install the package; its output is in the log"
	fi
	[ -x "$BIN" ] && [ -f "$SHIPPED" ] || fail install "the package did not bring $BIN and $SHIPPED"
	"$BIN" --version >/dev/null 2>&1 || fail install "$BIN does not run on this device"

	# ── plugin ──
	status_set running plugin "enabling the openUF plugin"
	_placed=0
	mkdir -p "$STATE_DIR/plugins" || fail plugin "cannot create $STATE_DIR/plugins"
	if ! cmp -s "$SHIPPED" "$STATE_DIR/plugins/airview.lua"; then
		cp "$SHIPPED" "$STATE_DIR/plugins/airview.lua" || fail plugin "cannot write $STATE_DIR/plugins/airview.lua"
		_placed=1
	fi
	if ! plugin_enabled; then
		[ -s "$STATE_DIR/plugins.enabled" ] && [ -n "$(tail -c1 "$STATE_DIR/plugins.enabled")" ] && echo >> "$STATE_DIR/plugins.enabled"
		echo airview >> "$STATE_DIR/plugins.enabled" || fail plugin "cannot write $STATE_DIR/plugins.enabled"
		_placed=1
	fi
	# openUF reads its plugin list at start.
	[ "$_placed" = 1 ] && restart_openuf

	rm -rf "$WORK" "$LOCK"
	status_set done done "airview is installed; the Spectrum Analyzer appears for a radio it has a spectrum reader for"
	say "done"
}

do_remove() {
	need_root
	_changed=0
	if plugin_enabled; then
		# Only the plugin's own line goes; comments and other plugins stay.
		sed '/^[[:space:]]*airview[[:space:]]*\(#.*\)\{0,1\}$/d' "$STATE_DIR/plugins.enabled" > "$STATE_DIR/plugins.enabled.new" \
			&& mv "$STATE_DIR/plugins.enabled.new" "$STATE_DIR/plugins.enabled" && _changed=1
	fi
	[ -f "$STATE_DIR/plugins/airview.lua" ] && rm -f "$STATE_DIR/plugins/airview.lua" && _changed=1
	# openUF first, so nothing starts a session while the helper goes.
	[ "$_changed" = 1 ] && restart_openuf
	if [ -e "$BIN" ] || [ -e "$SHIPPED" ]; then
		if command -v apk >/dev/null 2>&1; then apk del openuf-airview
		else opkg remove openuf-airview
		fi || { warn "the package manager did not remove openuf-airview"; exit 1; }
	fi
	rm -f "$STATUS" "$LOG"
	say "airview removed"
}

ACTION=""
while [ $# -gt 0 ]; do
	case "$1" in
		--status|--install|--start|--run|--remove) ACTION=$1 ;;
		-h|--help) sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) warn "unknown option: $1 (see --help)"; exit 2 ;;
	esac
	shift
done

case "$ACTION" in
	--status)  do_status ;;
	--install) do_install ;;
	--remove)  do_remove ;;
	--run)
		# The detached run: everything it says goes to the log --status tails.
		trap '' HUP PIPE
		exec >"$LOG" 2>&1 </dev/null
		do_install ;;
	--start)
		need_root
		_o=$(cat "$LOCK/pid" 2>/dev/null)
		if [ -n "$_o" ] && kill -0 "$_o" 2>/dev/null; then
			printf '{"started":false,"error":"an install is already running"}\n'
			exit 1
		fi
		: > "$LOG" 2>/dev/null || { printf '{"started":false,"error":"cannot write %s"}\n' "$LOG"; exit 1; }
		status_set running start "starting"
		( sh "$0" --run </dev/null >/dev/null 2>&1 & )
		printf '{"started":true}\n'
		;;
	*) sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
