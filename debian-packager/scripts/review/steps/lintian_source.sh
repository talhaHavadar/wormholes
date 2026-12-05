# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_lintian_source() {
	have lintian || {
		status fail
		summary "lintian not installed"
		return 1
	}
	echo "=== fetch orig ==="
	fetch_orig_quiet || {
		status fail
		if is_snapshot_package; then
			summary "snapshot orig failed (see fetch output above)"
		else
			summary "orig fetch failed or uscan was refused (see fetch output above)"
		fi
		return 1
	}
	if have debuild; then
		echo "=== debuild --no-conf --no-lintian -S -d -uc -us ==="
		debuild --no-conf --no-lintian -S -d -uc -us || {
			status fail
			summary "debuild -S -d failed (see source-build output above)"
			return 1
		}
	else
		echo "=== dpkg-source -b . ==="
		dpkg-source -b . || {
			status fail
			summary "dpkg-source -b failed (see source-build output above)"
			return 1
		}
	fi

	profile=""
	if have dpkg-parsechangelog; then
		dist="$(dpkg-parsechangelog -SDistribution)"
		series=${dist%%-*}
		profile=""
		if have ubuntu-distro-info; then
			if ubuntu-distro-info --series="$series" >/dev/null 2>&1; then
				profile="--profile ubuntu"
			elif debian-distro-info --series="$series" >/dev/null 2>&1; then
				profile="--profile debian"
			fi
		else
			echo "ubuntu-distro-info is missing; lintian runs with its default profile"
		fi
	else
		echo "dpkg-parsechangelog is missing; lintian runs with its default profile"
	fi

	# shellcheck disable=SC2086  # $profile is empty or two words
	run_lintian source $profile
}
