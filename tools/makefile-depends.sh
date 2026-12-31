#!/bin/sh
# Print the run-time dependencies each package Makefile names, one line per
# package: "<package> <name> <name> ...". The release workflow hands each line
# to tools/pkg-depends.sh, which checks that the built package declares them.
#
# That check exists because the SDK builds openuf with no feeds present (see
# release.yml): the dependencies are then not there to be compiled, and
# nothing but the package's own metadata proves they are still named.
#
# usage: sh tools/makefile-depends.sh [package-dir]     (default: package)
set -eu
dir=${1:-package}

# The value of a make assignment that may continue over lines with "\".
# $1 file, $2 the text the assignment starts with (after optional blanks).
read_value() {
	awk -v key="$2" '
		!on && match($0, "^[ \t]*") && substr($0, RLENGTH + 1, length(key)) == key {
			on = 1; line = substr($0, RLENGTH + 1 + length(key)); first = 1
		}
		on && !done {
			if (!first) line = $0
			first = 0
			cont = (line ~ /\\[ \t]*$/)
			sub(/\\[ \t]*$/, "", line)
			printf "%s ", line
			if (!cont) done = 1
		}
	' "$1"
}

# "+a +b" -> "a b". Anything else -- a conditional (+FOO:bar), a bare or
# @-prefixed symbol -- is not a plain run-time dependency this check knows
# how to look for; refuse rather than skip it silently.
names() {
	out=""
	for dep in $1; do
		case "$dep" in
			+*[:@\(]*|@*) echo "makefile-depends: do not know how to check '$dep'" >&2; return 1 ;;
			+*) out="${out:+$out }${dep#+}" ;;
			*) echo "makefile-depends: '$dep' has no leading +" >&2; return 1 ;;
		esac
	done
	[ -n "$out" ] || { echo "makefile-depends: no dependencies found" >&2; return 1; }
	printf '%s\n' "$out"
}

list=$(names "$(read_value "$dir/openuf/Makefile" "DEPENDS:=")")
echo "openuf $list"
for pkg in luci-app-openuf luci-theme-halo; do
	list=$(names "$(read_value "$dir/$pkg/Makefile" "LUCI_DEPENDS:=")")
	echo "$pkg $list"
done
