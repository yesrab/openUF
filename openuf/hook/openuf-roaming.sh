#!/bin/sh
# openuf-roaming -- install d-malinowski's rrb-unifi (802.11r roaming with
# genuine UniFi APs: the translator, its service and its openUF plugin) on a
# device where setup.sh was not asked to, or could not download it.
#
#   openuf roaming --status     JSON: what is installed, and how a running or
#                               finished install is doing
#   openuf roaming --install    install it now, in the foreground
#   openuf roaming --start      the same, detached (the web UI: the install
#                               reloads the network and restarts openUF, and
#                               must outlive the request that started it);
#                               --status follows it
#
# What it does is setup.sh's "rrb-unifi" step and nothing else: fetch the
# release this openUF was checked against, refuse a plugin that is not that
# one (sha256), run the project's own installer (rrb-unifi-setup install,
# which adds its two packages and a veth pair), put the plugin into
# /etc/openuf/plugins, enable it in /etc/openuf/plugins.enabled, restart
# openUF. Removing it is the project's own tool: rrb-unifi-setup uninstall.
#
# The pin below is setup.sh's (tests/test_roaming.lua holds the two equal).
#
# Environment (tests, and a device without internet):
#   OPENUF_ROAMING_DIR        an unpacked rrb-unifi tree; nothing is fetched
#   OPENUF_ROAMING_UNVERIFIED 1 installs a plugin that is not the pinned one
#   OPENUF_ROAMING_RUN / _STATE_DIR / _SBIN / _INITD / _PKG_DIR / _TAR_DIR
#                             where things live (tests)

RRB_REPO=${RRB_UNIFI_REPO:-d-malinowski/unifi-openwrt-roaming}
RRB_TAG=v1.5.1
RRB_PLUGIN_SHA256=b17b3904c66fa6626d0220db3b62ba1cdbf0318ef0bf346cdb8835ff3fd0ae84

RUN=${OPENUF_ROAMING_RUN:-/tmp}
STATE_DIR=${OPENUF_ROAMING_STATE_DIR:-/etc/openuf}
SBIN=${OPENUF_ROAMING_SBIN:-/usr/sbin}
INITD=${OPENUF_ROAMING_INITD:-/etc/init.d}
PKG_DIR=${OPENUF_ROAMING_PKG_DIR:-/usr/lib/openuf}
TAR_DIR=${OPENUF_ROAMING_TAR_DIR:-/opt/openuf}
SRC_DIR=${OPENUF_ROAMING_DIR:-}

STATUS=$RUN/openuf-roaming.status
LOG=$RUN/openuf-roaming.log
LOCK=$RUN/openuf-roaming.lock
WORK=$RUN/openuf-roaming.d

say()  { printf '%s\n' "$*"; }
warn() { printf 'openuf-roaming: %s\n' "$*" >&2; }

json_esc() {
	sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/	/\\t/g' | awk '{ printf "%s%s", (NR > 1 ? "\\n" : ""), $0 }'
}
json_str() { if [ -n "$1" ]; then printf '"%s"' "$(printf '%s' "$1" | json_esc)"; else printf null; fi; }
json_bool() { if [ "$1" = 1 ]; then printf true; else printf false; fi; }

# ─── Download ───────────────────────────────────────────────────────────────
# Certificate verification is each client's default and is never turned off
# here. FETCH_WHY: the client's exit code, in words (uclient-fetch and wget
# share them: 4 no connection, 5 certificate, 8 HTTP error).
FETCH_WHY=""
fetch() {
	_host=${1#*://}; _host=${_host%%/*}
	FETCH_WHY="no download client (uclient-fetch, curl or wget)"
	if command -v uclient-fetch >/dev/null 2>&1; then
		uclient-fetch -q -T 20 -O "$2" "$1" 2>/dev/null && return 0
		case $? in
			4) FETCH_WHY="no connection to $_host (timeout or DNS)" ;;
			5) FETCH_WHY="the certificate of $_host could not be verified (is the clock right? $(date 2>/dev/null))" ;;
			8) FETCH_WHY="$_host answered with an HTTP error" ;;
			*) FETCH_WHY="the download from $_host failed" ;;
		esac
	fi
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL -m 120 -o "$2" "$1" 2>/dev/null && return 0
		[ -n "$FETCH_WHY" ] || FETCH_WHY="the download from $_host failed"
	fi
	if command -v wget >/dev/null 2>&1 && [ "$(readlink -f "$(command -v wget)" 2>/dev/null)" != /bin/uclient-fetch ]; then
		wget -q -T 20 -O "$2" "$1" 2>/dev/null && return 0
	fi
	return 1
}

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" 2>/dev/null | awk '{print $1}'
	elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}'
	fi
}

# ─── What is installed ──────────────────────────────────────────────────────
plugin_enabled() {
	sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//' "$STATE_DIR/plugins.enabled" 2>/dev/null | grep -qxF rrb-unifi
}

openuf_dir() {
	if [ -f "$PKG_DIR/inform.lua" ]; then printf '%s' "$PKG_DIR"
	elif [ -f "$TAR_DIR/inform.lua" ]; then printf '%s' "$TAR_DIR"
	fi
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
	_tool=0; _svc=0; _plugin=0; _enabled=0; _running=0; _ver=""
	if [ -f "$SBIN/rrb-unifi-setup" ]; then
		_tool=1
		_ver=$(sed -n 's/^VERSION=["'\'']\{0,1\}\([A-Za-z0-9._-]*\).*/\1/p' "$SBIN/rrb-unifi-setup" 2>/dev/null | head -1)
	fi
	[ -f "$INITD/rrb-unifi" ] && _svc=1
	[ -f "$STATE_DIR/plugins/rrb-unifi.lua" ] && _plugin=1
	plugin_enabled && _enabled=1
	[ "$_svc" = 1 ] && "$INITD/rrb-unifi" running >/dev/null 2>&1 && _running=1
	_installed=0
	[ "$_tool" = 1 ] && [ "$_svc" = 1 ] && [ "$_plugin" = 1 ] && [ "$_enabled" = 1 ] && _installed=1
	printf '{"state":"%s","step":%s,"message":%s,"installed":%s,"version":%s,"pinned":"%s","translator":%s,"service_running":%s,"plugin":%s,"enabled":%s,"log":%s}\n' \
		"$_state" "$(json_str "$_step")" "$(json_str "$_msg")" \
		"$(json_bool "$_installed")" "$(json_str "$_ver")" "$RRB_TAG" \
		"$(json_bool "$([ "$_tool" = 1 ] && [ "$_svc" = 1 ] && echo 1)")" "$(json_bool "$_running")" \
		"$(json_bool "$_plugin")" "$(json_bool "$_enabled")" \
		"$(json_str "$(tail -n 60 "$LOG" 2>/dev/null)")"
}

# ─── The install ────────────────────────────────────────────────────────────
fail() {   # step message
	status_set failed "$1" "$2"
	warn "$2"
	rm -rf "$WORK" "$LOCK"
	exit 1
}

do_install() {
	# Root, unless every path was pointed at a scratch root (the tests).
	[ "$(id -u 2>/dev/null || echo 0)" = 0 ] || [ -n "${OPENUF_ROAMING_STATE_DIR:-}" ] \
		|| { warn "must run as root"; exit 1; }
	if ! mkdir "$LOCK" 2>/dev/null; then
		_o=$(cat "$LOCK/pid" 2>/dev/null)
		if [ -n "$_o" ] && kill -0 "$_o" 2>/dev/null; then
			warn "an install is already running (pid $_o)"; exit 1
		fi
		rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || { warn "cannot create $LOCK"; exit 1; }
	fi
	echo $$ > "$LOCK/pid"
	rm -rf "$WORK"; mkdir -p "$WORK" || fail fetch "cannot create $WORK"

	_dir=$(openuf_dir)
	[ -n "$_dir" ] || fail check "openUF is not installed under $PKG_DIR or $TAR_DIR"

	# ── fetch ──
	if [ -n "$SRC_DIR" ]; then
		_src=$(CDPATH= cd -- "$SRC_DIR" 2>/dev/null && pwd) || fail fetch "OPENUF_ROAMING_DIR=$SRC_DIR is not a directory"
		say "rrb-unifi from $_src"
	else
		status_set running fetch "downloading rrb-unifi $RRB_TAG"
		say "fetching rrb-unifi $RRB_TAG"
		# codeload.github.com first: github.com's archive link redirects
		# there, and github.com itself is the one host OpenWrt 25.12's
		# uclient-fetch often cannot reach (a connect timeout).
		fetch "https://codeload.github.com/$RRB_REPO/tar.gz/refs/tags/$RRB_TAG" "$WORK/rrb.tar.gz" \
			|| fetch "https://github.com/$RRB_REPO/archive/refs/tags/$RRB_TAG.tar.gz" "$WORK/rrb.tar.gz" \
			|| fail fetch "could not download rrb-unifi $RRB_TAG: $FETCH_WHY"
		tar -xzf "$WORK/rrb.tar.gz" -C "$WORK" 2>/dev/null || fail fetch "the downloaded archive does not unpack"
		_src=$(dirname "$(find "$WORK" -name rrb-unifi-setup -type f 2>/dev/null | head -1)")
	fi

	# ── check: the same four gates as setup.sh ──
	status_set running check "checking the release"
	[ -n "$_src" ] && [ -f "$_src/rrb-unifi-setup" ] || fail check "the rrb-unifi tree has no rrb-unifi-setup"
	for _f in rrb-unifi.uc rrb-unifi.init rrb-unifi.config openuf-plugin/rrb-unifi.lua; do
		[ -f "$_src/$_f" ] || fail check "the rrb-unifi tree is missing $_f"
	done
	grep -qE 'api[[:space:]]*=[[:space:]]*1[^0-9]' "$_src/openuf-plugin/rrb-unifi.lua" \
		|| fail check "rrb-unifi's openUF plugin does not declare api 1, which is what this openUF speaks"
	if [ "${OPENUF_ROAMING_UNVERIFIED:-}" != 1 ]; then
		_sha=$(sha256_of "$_src/openuf-plugin/rrb-unifi.lua")
		[ "$_sha" = "$RRB_PLUGIN_SHA256" ] \
			|| fail check "the plugin is not the one this openUF was checked against (sha256 ${_sha:-unreadable}); nothing was installed"
	fi
	say "rrb-unifi $(sed -n 's/^VERSION=\(.*\)/\1/p' "$_src/rrb-unifi-setup" | head -1) verified"

	# ── install: the project's own tool does the work ──
	# Its detection path is /opt/openuf (and /usr/lib/openuf since its 1.5.1);
	# on a package install the first is linked to the second, as the openuf
	# package's postinst and setup.sh do, and an existing one is kept.
	if [ "$_dir" = "$PKG_DIR" ] && [ "$TAR_DIR" = /opt/openuf ] && [ ! -e /opt/openuf ] && [ ! -L /opt/openuf ]; then
		mkdir -p /opt && ln -s "$PKG_DIR" /opt/openuf && say "/opt/openuf -> $PKG_DIR"
	fi
	status_set running install "running rrb-unifi-setup install"
	( cd "$_src" && sh ./rrb-unifi-setup install --yes ) \
		|| fail install "rrb-unifi-setup install did not finish; its output is in the log"
	# The veth needs a network reload, which the tool guards with a 120 s
	# watchdog that restores /etc/config/network unless confirmed. Confirmed
	# at once: a veth does not touch the LAN bridge.
	[ -x "$SBIN/rrb-unifi-setup" ] && "$SBIN/rrb-unifi-setup" confirm >/dev/null 2>&1

	# ── plugin: placed here too, in case the tool ran in its no-openUF mode ──
	status_set running plugin "enabling the openUF plugin"
	_placed=0
	mkdir -p "$STATE_DIR/plugins" || fail plugin "cannot create $STATE_DIR/plugins"
	if ! cmp -s "$_src/openuf-plugin/rrb-unifi.lua" "$STATE_DIR/plugins/rrb-unifi.lua"; then
		cp "$_src/openuf-plugin/rrb-unifi.lua" "$STATE_DIR/plugins/rrb-unifi.lua" \
			|| fail plugin "cannot write $STATE_DIR/plugins/rrb-unifi.lua"
		_placed=1
	fi
	if ! plugin_enabled; then
		[ -s "$STATE_DIR/plugins.enabled" ] && [ -n "$(tail -c1 "$STATE_DIR/plugins.enabled")" ] && echo >> "$STATE_DIR/plugins.enabled"
		echo rrb-unifi >> "$STATE_DIR/plugins.enabled" || fail plugin "cannot write $STATE_DIR/plugins.enabled"
		_placed=1
	fi
	# openUF reads its plugin list at start.
	if [ "$_placed" = 1 ] && [ -x "$INITD/openuf" ]; then
		"$INITD/openuf" restart >/dev/null 2>&1 && say "openUF restarted for the plugin"
	fi
	if [ -x "$INITD/rrb-unifi" ] && ! "$INITD/rrb-unifi" running >/dev/null 2>&1; then
		"$INITD/rrb-unifi" start >/dev/null 2>&1 && say "rrb-unifi translator started (it waits for an FT WLAN on its veth)"
	fi

	rm -rf "$WORK" "$LOCK"
	status_set done done "rrb-unifi is installed; Fast Roaming WLANs pick it up on the controller's next push"
	say "done"
}

ACTION=""
while [ $# -gt 0 ]; do
	case "$1" in
		--status|--install|--start|--run) ACTION=$1 ;;
		-h|--help) sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) warn "unknown option: $1 (see --help)"; exit 2 ;;
	esac
	shift
done

case "$ACTION" in
	--status)  do_status ;;
	--install) do_install ;;
	--run)
		# The detached run: everything it says goes to the log --status tails.
		trap '' HUP PIPE
		exec >"$LOG" 2>&1 </dev/null
		do_install ;;
	--start)
		[ "$(id -u 2>/dev/null || echo 0)" = 0 ] || { warn "must run as root"; exit 1; }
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
	*) sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
