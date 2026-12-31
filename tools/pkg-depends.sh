#!/bin/sh
# Print the run-time dependencies a built package declares, one sorted line of
# bare names, and optionally check that a set of names is among them.
#
# The release workflow builds openuf in an SDK with no feeds, so that it does
# not compile the package's run-time dependencies (release.yml says why). What
# the package manager is told must come out the same, and this is the check: a
# package that lost a dependency installs fine and then fails on the device.
#
#   .ipk  a gzipped tar holding control.tar.gz, whose ./control has "Depends:"
#   .apk  apk v3 (an ADB container); `apk adbdump` prints it as YAML. The
#         runner has no apk, so Alpine's is used through docker.
#
# usage: sh tools/pkg-depends.sh <package-file> [expected-name ...]
# Exit 1 when an expected name is missing; names beyond those are fine (the
# build adds libc, and luci.mk may add its own).
set -eu
f=$1; shift

case "$f" in
	*.ipk)
		deps=$(tar -xzOf "$f" ./control.tar.gz | tar -xzOf - ./control \
			| sed -n 's/^Depends:[[:space:]]*//p' | tr ',' '\n')
		;;
	*.apk)
		d=$(cd "$(dirname "$f")" && pwd)
		deps=$(docker run --rm -v "$d:/pkg:ro" alpine:edge \
			apk adbdump "/pkg/$(basename "$f")" \
			| awk '
				/^[^ #-]/      { on = 0 }
				/^  depends:/  { on = 1; next }
				on && /^  [^ -]/ { on = 0 }
				on && /^    - / { sub(/^    - /, ""); print }
			')
		;;
	*) echo "pkg-depends: $f is neither .ipk nor .apk" >&2; exit 2 ;;
esac

# Bare names: drop version constraints ("ucode (>=1.0)", "ucode>=1.0").
names=$(printf '%s\n' "$deps" | sed 's/^[[:space:]]*//; s/[[:space:](<>=~].*$//' \
	| grep -v '^$' | sort -u | tr '\n' ' ')
[ -n "$names" ] || { echo "pkg-depends: no dependencies read from $f" >&2; exit 1; }
echo "$(basename "$f"): $names"

rc=0
for want in "$@"; do
	case " $names " in
		*" $want "*) ;;
		*) echo "pkg-depends: $(basename "$f") does not depend on '$want'" >&2; rc=1 ;;
	esac
done
exit $rc
