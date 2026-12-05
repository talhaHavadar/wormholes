# build-binary.sh — build binary packages (.deb) with sbuild.
# Source-prep args: <kind> <repo|path> <ref> <depth>. Tool args: <distribution> [arch].
# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
acquire_source "$1" "$2" "$3" "$4"
shift 4
fetch_orig
dist=$1
arch=${2:-}
run_sbuild "$dist" "$arch" "" --no-clean-source

# a failed build exits here: on_exit keeps the workspace and console capture
# for debugging, and the tail above carries the diagnostics.
[ "$SBUILD_RC" -eq 0 ] || exit "$SBUILD_RC"

log=$SBUILD_LOG
if [ -n "$SBUILD_CHANGES" ]; then
	echo "=== artifacts ($SBUILD_CHANGES) ==="
	changes_files "$SBUILD_CHANGES"
fi

echo "ISPKG_STEP_BEGIN: build_warnings"
set +e
if [ -z "$log" ]; then
	status skipped
	summary "no .build log found (looked in ../build-area, .., .)"
else
	echo "=== build log: $log ==="
	build_warnings_report "$log"
	totals=$(build_warnings_totals "$log")
	if [ "$totals" = "$ISPKG_WARNINGS_NONE" ]; then
		status ok
		summary "no build warnings in ${log##*/}"
	else
		status warn
		summary "build warnings: $totals in ${log##*/}"
		hint "$ISPKG_BUILD_WARNINGS_HINT"
	fi
fi
set -e
echo "ISPKG_STEP_END: build_warnings exit=0"
_RESULT=ok
