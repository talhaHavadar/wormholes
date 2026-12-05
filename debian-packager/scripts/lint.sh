# lint.sh: lint a package with lintian.
# Source-prep args: <kind> <repo|path> <ref> <depth>. Tool args: [binaries].
#   binaries set   -> fetch prebuilt binaries (ppa:owner/name, archive, salsa or local[:dist]) with
#                     the prelude's fetch_binaries and lint them. A ppa also
#                     brings the source files, which are linted too.
#   binaries unset -> build the source package locally and lint it (source
#                     only; warns that there are no binaries to lint).
# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
acquire_source "$1" "$2" "$3" "$4"
shift 4
binaries=${1:-}

if [ -n "$binaries" ]; then
	art=$(mktemp -d)
	register_cleanup "$art"
	case $binaries in
	local | local:*) fetch_orig ;;
	esac
	have_bins=1
	if ! fetch_binaries "$binaries" "$art/debs" "" "$art/src"; then
		have_bins=
		if ! ls "$art"/src/*.dsc >/dev/null 2>&1; then
			[ -z "$BIN_NOTIFY" ] || emit_warning "$BIN_NOTIFY"
			emit_error "${BIN_REASON:-no binaries fetched from $binaries}"
			exit 1
		fi
		emit_warning "$BIN_REASON; linting source only"
	fi
	[ -z "$BIN_NOTE" ] || emit_warning "$BIN_NOTE"
	if [ -n "$have_bins" ]; then
		chg=$(dpkg-parsechangelog -S Version)
		bad=$(debs_version_mismatches "$art/debs" "$chg") ||
			emit_warning "fetched binaries are version $bad but the changelog is $chg; the lint results describe a different version"
	fi
	cd "$art" || exit 1
	patterns='src/*.dsc debs/*.deb'
else
	fetch_orig
	dpkg-buildpackage -S -us -uc -d || {
		emit_error "source build failed before lint"
		exit 1
	}
	cd ..
	emit_warning "no binary packages to lint; linted the source package only (pass binaries=ppa:owner/name or binaries=archive to lint built binaries)"
	patterns='*.dsc'
fi

# Lint whichever artifacts actually landed (glob-safe: skip non-matches).
files=
for pat in $patterns; do
	for f in $pat; do
		[ -e "$f" ] && files="$files $f"
	done
done
[ -n "$files" ] || {
	emit_error "no artifacts found to lint"
	exit 1
}

rc=0
# shellcheck disable=SC2086  # intentional word-split of the collected paths
lintian --info --pedantic --no-tag-display-limit $files || rc=$?
[ "$rc" -lt 2 ] && _RESULT=ok # lintian 0/1 = ran fine (tags are findings); >=2 = it failed
exit "$rc"
