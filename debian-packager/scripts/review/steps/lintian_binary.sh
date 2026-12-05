# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_lintian_binary() {
	if [ -z "$binaries" ]; then
		status skipped
		summary "no binaries argument. Pass binaries=ppa:owner/name or binaries=archive to lint built packages"
		return 0
	fi
	_debs=$(ls -1 -- "$ISPKG_PAR_ROOT"/binaries/debs/*.deb 2>/dev/null) || _debs=
	if [ -z "$_debs" ]; then
		status skipped
		summary "no .deb files were fetched, see binaries_fetch"
		return 0
	fi
	have lintian || {
		status fail
		summary "lintian not installed"
		return 1
	}
	case $binaries in
	ppa:*) profile="--profile ubuntu" ;;
	*) profile="--profile debian" ;;
	esac

	# shellcheck disable=SC2086  # $debs is a newline-separated path list
	run_lintian "binary packages" $profile $_debs
}
