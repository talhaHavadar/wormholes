# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_binaries_fetch() {
	if [ -z "$binaries" ]; then
		status skipped
		summary "no binaries argument. Pass binaries=ppa:owner/name or binaries=archive to check built packages"
		return 0
	fi
	_bd="$ISPKG_PAR_ROOT/binaries"
	if ! fetch_binaries "$binaries" "$_bd/debs" "$_bd/logs"; then
		status "$BIN_STATUS"
		summary "$BIN_REASON"
		[ -z "$BIN_HINT" ] || hint "$BIN_HINT"
		[ -z "$BIN_NOTIFY" ] || notify "$BIN_NOTIFY"
		return 0
	fi
	echo "=== fetched ==="
	ls -1 "$_bd/debs" "$_bd/logs" 2>/dev/null
	_n=$(bin_count)
	_chg=$(dpkg-parsechangelog -S Version 2>/dev/null) || _chg=
	if _bad=$(debs_version_mismatches "$_bd/debs" "$_chg"); then
		status ok
		summary "fetched $_n .deb files for $BIN_PKG $_chg from $binaries"
		[ -z "$BIN_NOTE" ] || hint "agent: $BIN_NOTE"
		return 0
	fi
	status warn
	summary "fetched version $_bad but the changelog is $_chg"
	hint "agent: the binary checks (lintian_binary, build_warnings) describe version $_bad, not the version under review ($_chg). Say so when you report them, and do not count their findings against this version"
}
