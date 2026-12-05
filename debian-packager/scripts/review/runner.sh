# review/runner.sh — execute the enabled review steps across the lanes.
# Assembled last (after framework.sh and every steps/<name>.sh), so all
# step functions are defined by the time this runs.

# fail fast if any enabled step has no matching function — catches drift
# between the ENABLED_STEPS list and the steps/<name>.sh definitions.
# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
missing=
for s in $ENABLED_STEPS; do
	type "step_$s" >/dev/null 2>&1 || missing="$missing $s"
done
if [ -n "$missing" ]; then
	emit_error "review: enabled steps with no step_<name>() function:$missing"
	exit 2
fi

# subtract REVIEW_DISABLED_STEPS (comma-separated) from the enabled list
disabled=" $(printf '%s' "${REVIEW_DISABLED_STEPS:-}" | tr ',' ' ') "
final=
for s in $ENABLED_STEPS; do
	case "$disabled" in
	*" $s "*) ;;
	*) final="$final $s" ;;
	esac
done

select_lanes() {
	NETWORK_LANE="watch"
	BINARIES_LANE="binaries_fetch ci_jobs lintian_binary build_warnings"
	COPYRIGHT_LANE="copyright_lrc copyright_holders author_check prescan"
	BUILD_LANE="lintian_source"
	if is_snapshot_package; then
		NETWORK_LANE=""
		BUILD_LANE="watch lintian_source"
	fi
	case $binaries in
	local | local:*)
		BUILD_LANE="$BUILD_LANE binaries_fetch lintian_binary build_warnings"
		BINARIES_LANE=""
		;;
	esac
}
select_lanes

ISPKG_PAR_ROOT=$(mktemp -d)
register_cleanup "$ISPKG_PAR_ROOT"

build_copy() {
	_dst="$ISPKG_PAR_ROOT/build"
	mkdir -p "$_dst" || return 1
	_copy="$_dst/$(basename "$ISPKG_SRCDIR")"
	cp -a --reflink=auto "$ISPKG_SRCDIR" "$_copy" 2>/dev/null ||
		cp -a "$ISPKG_SRCDIR" "$_copy" || return 1
	_src=$(dpkg-parsechangelog -S Source 2>/dev/null) || _src=
	_ver=$(dpkg-parsechangelog -S Version 2>/dev/null) || _ver=
	_ver=${_ver#*:}
	_ver=${_ver%-*}
	if [ -n "$_src" ] && [ -n "$_ver" ]; then
		for _f in "$ISPKG_SRCDIR/../${_src}_${_ver}.orig"*; do
			[ -f "$_f" ] && ln -s "$(cd "$(dirname "$_f")" && pwd)/$(basename "$_f")" "$_dst/"
		done
	fi
	printf '%s\n' "$_copy"
}

network_pids=
network_bufs=
copyright_pids=
copyright_bufs=
build_pid=
build_bufs=
for s in $final; do
	in_list "$s" "$NETWORK_LANE" || continue
	buf="$ISPKG_PAR_ROOT/buf.$s"
	run_step_buffered "$s" "$buf" &
	network_pids="$network_pids $!"
	network_bufs="$network_bufs $buf"
done
for s in $final; do
	in_list "$s" "$COPYRIGHT_LANE" || continue
	buf="$ISPKG_PAR_ROOT/buf.$s"
	run_step_buffered "$s" "$buf" &
	copyright_pids="$copyright_pids $!"
	copyright_bufs="$copyright_bufs $buf"
done

binaries_pid=
binaries_bufs=
binaries_active=
for s in $BINARIES_LANE; do
	in_list "$s" "$final" && binaries_active="$binaries_active $s"
done
if [ -n "$binaries_active" ]; then
	mkdir -p "$ISPKG_PAR_ROOT/binaries/debs" "$ISPKG_PAR_ROOT/binaries/logs"
	for s in $binaries_active; do binaries_bufs="$binaries_bufs $ISPKG_PAR_ROOT/buf.$s"; done
	(
		for s in $binaries_active; do
			run_step_buffered "$s" "$ISPKG_PAR_ROOT/buf.$s"
		done
	) &
	binaries_pid=$!
fi

build_active=
for s in $BUILD_LANE; do
	in_list "$s" "$final" && build_active="$build_active $s"
done
build_inplace=
if [ -n "$build_active" ]; then
	if build_src=$(build_copy); then
		for s in $build_active; do build_bufs="$build_bufs $ISPKG_PAR_ROOT/buf.$s"; done
		(
			cd "$build_src" || exit 1
			ISPKG_SRCDIR=$build_src
			for s in $build_active; do
				run_step_buffered "$s" "$ISPKG_PAR_ROOT/buf.$s"
			done
		) &
		build_pid=$!
	else
		emit_warning "review: could not copy the source tree for the build lane; running it in place after the read-only lanes"
		build_inplace=1
	fi
fi

for s in $final; do
	in_list "$s" "$NETWORK_LANE $BINARIES_LANE $COPYRIGHT_LANE $BUILD_LANE" && continue
	run_step "$s"
done

# shellcheck disable=SC2086  # intentional word-split of the pid/buffer lists
par_wait $copyright_pids
# shellcheck disable=SC2086
par_flush $copyright_bufs

if [ -n "$build_inplace" ]; then
	# shellcheck disable=SC2086
	par_wait $network_pids $binaries_pid
	for s in $build_active; do run_step "$s"; done
else
	# shellcheck disable=SC2086
	par_wait $build_pid
	# shellcheck disable=SC2086
	par_flush $build_bufs
fi

# shellcheck disable=SC2086
par_wait $network_pids $binaries_pid
# shellcheck disable=SC2086
par_flush $network_bufs $binaries_bufs

# the runner completed; per-step pass/fail is conveyed in the step markers.
_RESULT=ok
