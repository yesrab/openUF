#!/bin/sh
# Rewrite the three package Makefiles so the OpenWrt SDK does not compile
# their run-time dependencies. Run by the release workflow on its checkout,
# never committed: the Makefiles in the tree stay ordinary feed Makefiles.
#
# Why. `make package/<name>/compile` builds every package named in DEPENDS
# first, because a dependency may be a library the package links. Ours link
# nothing -- all three are PKGARCH:=all, scripts and web files -- yet the SDK
# spent 18 minutes (24.10) and 32 minutes (25.12) of a release compiling
# hostapd in every variant (for hostapd-utils; 14 minutes alone), iproute2,
# libbpf, OpenSSL, nftables, lldpd, luci-base and the rest, to then copy a
# few hundred files into three packages (release run of 2026-12-22).
#
# How. EXTRA_DEPENDS is OpenWrt's field for a dependency the build system
# should not act on: it goes into the package's Depends list as written
# (include/package-pack.mk, both .ipk and .apk), and is neither selected in
# the configuration nor compiled. So DEPENDS moves to EXTRA_DEPENDS, name
# for name. Build-time needs are untouched: luci.mk still asks for
# luci-base/host (jsmin, po2lmo) through PKG_BUILD_DEPENDS.
#
# What must not change is what the package manager is told. The workflow
# prints each built package's dependency list; compare it across a change
# here.
#
# Not for a firmware build from source: there DEPENDS is what selects the
# dependencies into the image, which is why the tree keeps it.
#
# usage: sh tools/sdk-runtime-deps.sh [package-dir]     (default: package)
set -eu
dir=${1:-package}

# "+a +b +c" -> "a, b, c". A conditional or version-carrying dependency
# (+FOO:bar, @TARGET_x) is not something EXTRA_DEPENDS can express; refuse
# rather than ship a package with a dependency silently dropped.
to_extra() {
	out=""
	for dep in $1; do
		case "$dep" in
			+*[:@\(]*|@*) echo "sdk-runtime-deps: cannot move '$dep' to EXTRA_DEPENDS" >&2; return 1 ;;
			+*) dep=${dep#+} ;;
			*) echo "sdk-runtime-deps: '$dep' has no leading +" >&2; return 1 ;;
		esac
		out="${out:+$out, }$dep"
	done
	[ -n "$out" ] || { echo "sdk-runtime-deps: empty dependency list" >&2; return 1; }
	printf '%s\n' "$out"
}

# The value of a make assignment that may continue over lines with "\".
# $1 file, $2 the text the assignment line starts with (after optional blanks).
read_value() {
	awk -v key="$2" '
		!on && index($0, key) && match($0, "^[ \t]*") && substr($0, RLENGTH + 1, length(key)) == key {
			on = 1; line = substr($0, RLENGTH + 1 + length(key))
		}
		on && !done {
			if (started) line = $0
			started = 1
			cont = (line ~ /\\[ \t]*$/)
			sub(/\\[ \t]*$/, "", line)
			printf "%s ", line
			if (!cont) done = 1
		}
	' "$1"
}

# Replace that assignment (all its lines) with the lines in $3.
replace_value() {
	awk -v key="$2" -v repl="$3" '
		!on && !done && index($0, key) && match($0, "^[ \t]*") && substr($0, RLENGTH + 1, length(key)) == key {
			on = 1; print repl
		}
		on {
			if ($0 !~ /\\[ \t]*$/) { on = 0; done = 1 }
			next
		}
		{ print }
	' "$1" > "$1.tmp"
	mv "$1.tmp" "$1"
}

f=$dir/openuf/Makefile
deps=$(read_value "$f" "DEPENDS:=")
extra=$(to_extra "$deps")
replace_value "$f" "DEPENDS:=" "  EXTRA_DEPENDS:=$extra"
grep -q "^  EXTRA_DEPENDS:=$extra\$" "$f" || { echo "sdk-runtime-deps: $f not rewritten" >&2; exit 1; }
echo "$f: $extra"

for pkg in luci-app-openuf luci-theme-halo; do
	f=$dir/$pkg/Makefile
	deps=$(read_value "$f" "LUCI_DEPENDS:=")
	extra=$(to_extra "$deps")
	# LUCI_DEPENDS stays, empty: luci.mk appends to it.
	# (\n: awk expands it in a -v value; a literal newline there is an error.)
	replace_value "$f" "LUCI_DEPENDS:=" "LUCI_DEPENDS:=\\nLUCI_EXTRA_DEPENDS:=$extra"
	grep -q "^LUCI_EXTRA_DEPENDS:=$extra\$" "$f" || { echo "sdk-runtime-deps: $f not rewritten" >&2; exit 1; }
	echo "$f: $extra"
done
