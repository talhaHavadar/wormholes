# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_build_warnings() {
	if [ -z "$binaries" ]; then
		status skipped
		summary "no binaries argument. Pass binaries=ppa:owner/name or binaries=archive to analyze build logs"
		return 0
	fi
	_logs=
	for _l in "$ISPKG_PAR_ROOT"/binaries/logs/*; do
		[ -s "$_l" ] && _logs="$_logs $_l"
	done
	if [ -z "$_logs" ]; then
		status skipped
		summary "no build logs were fetched, see binaries_fetch"
		return 0
	fi
	_names=
	for _l in $_logs; do
		_names="$_names $(basename "$_l")"
	done

	echo "=== logs ==="
	echo "logs:$_names"
	echo

	# shellcheck disable=SC2086  # $_logs is a space-separated path list
	build_warnings_report $_logs
	# shellcheck disable=SC2086
	totals=$(build_warnings_totals $_logs)

	if [ "$totals" = "$ISPKG_WARNINGS_NONE" ]; then
		status ok
		summary "no build warnings in:$_names"
		return 0
	fi
	status warn
	summary "build warnings: $totals in:$_names"
	hint "$ISPKG_BUILD_WARNINGS_HINT"
}
