# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_watch() {
	# Snapshot-based packages: uscan can't track a monorepo-subdir source.
	# Regenerating the orig with `snapshot orig` IS the upstream health
	# check — success proves upstream is reachable and the orig is
	# reproducible; failure means tracking is broken. uscan's "is there a
	# newer release" question does not apply.
	if is_snapshot_package; then
		have snapshot || {
			status fail
			summary "snapshot-based package detected but 'snapshot' tool not installed on builder"
			return 1
		}
		if [ -f debian/snapshot.conf ]; then
			echo "=== debian/snapshot.conf ==="
			cat debian/snapshot.conf
			echo
		else
			echo "=== snapshot detected via $([ -n "${UPSTREAM_URL:-}" ] && echo 'UPSTREAM_URL env' || echo 'changelog version pattern (~git…)') ==="
			echo
		fi
		echo "=== snapshot orig ==="
		if snapshot orig; then
			status ok
			summary "snapshot orig succeeded — upstream is reachable and orig is reproducible"
			hint "agent: snapshot-based packages have no 'newer release' concept; the maintainer rolls new snapshots manually with 'snapshot create -u <ver>'"
			return 0
		fi
		status fail
		summary "snapshot orig failed — upstream tracking is broken"
		return 1
	fi
	[ -f debian/watch ] || {
		status fail
		summary "debian/watch missing"
		return 1
	}
	have uscan || {
		status fail
		summary "uscan not installed (devscripts)"
		return 1
	}
	if ! why=$(watch_unsafe_reasons); then
		msg=$(watch_refusal_message "$why")
		echo "$msg"
		status fail
		summary "refused to run uscan: debian/watch has options that can execute code (see log_tail)"
		notify "$msg"
		return 1
	fi
	log=$(mktemp)
	rc=0
	uscan --watchfile debian/watch --verbose --report --no-download >"$log" 2>&1 || rc=$?
	cat "$log"
	newest=$(sed -n 's/^uscan info: Newest version of .* on remote site is \(.*\), local version is \(.*\)$/remote \1, local \2/p' "$log" | head -1)
	if grep -qE '^uscan (die|error):' "$log" || [ -z "$newest" ]; then
		rm -f "$log"
		status fail
		summary "uscan could not determine the upstream version (exit $rc): the watch file is broken or upstream is unreachable (see log_tail)"
		return 1
	fi
	if grep -q 'Package is up to date' "$log"; then
		rm -f "$log"
		status ok
		summary "debian/watch works and the package is up to date ($newest)"
		return 0
	fi
	rm -f "$log"
	status ok
	summary "debian/watch works and a newer upstream release exists ($newest)"
	hint "agent: a newer upstream release is information for the maintainer, not a review issue"
}
