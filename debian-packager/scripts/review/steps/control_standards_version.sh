# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
# A Standards-Version is current when its first two components equal those of
# the Policy version installed on the builder (debian-policy's package
# version is the Policy version). 4.7.0 against Policy 4.7.2.0 is current;
# a lower major.minor is a minor issue; a higher one means the builder's
# debian-policy is older than the package, which is not the package's fault.
step_control_standards_version() {
	[ -f debian/control ] || {
		status fail
		summary "debian/control missing"
		return 1
	}
	sv=$(awk -F': *' '/^Standards-Version:/{print $2; exit}' debian/control | tr -d ' \t\r')
	if [ -z "$sv" ]; then
		status fail
		summary "Standards-Version field missing from debian/control"
		return 1
	fi
	echo "Standards-Version: $sv"
	policy=$(dpkg-query -W -f='${Version}' debian-policy 2>/dev/null) || policy=
	if [ -z "$policy" ]; then
		status skipped
		summary "Standards-Version=$sv; debian-policy is not installed on the builder, so it was not compared"
		notify "The builder has no debian-policy package, so review could not check Standards-Version. Install debian-policy in the builder image."
		return 0
	fi
	echo "Debian Policy on the builder: $policy"
	sv2=$(printf '%s' "$sv" | cut -d. -f1-2)
	p2=$(printf '%s' "$policy" | cut -d. -f1-2)
	if [ "$sv2" = "$p2" ]; then
		status ok
		summary "Standards-Version $sv is current (Policy $policy; only the first two components matter)"
		hint "agent: do not suggest bumping the last components; it is not an issue at any severity"
	elif dpkg --compare-versions "$sv2" lt "$p2"; then
		status warn
		summary "Standards-Version $sv is older than Policy $p2.x ($policy), a minor issue"
		hint "agent: report as minor. Before suggesting a bump, check the upgrading checklist (/usr/share/doc/debian-policy/upgrading-checklist.txt on the builder) for changes between $sv and $policy that affect this package"
	else
		status ok
		summary "Standards-Version $sv is newer than the builder's Policy $policy. The builder is out of date, not the package"
		notify "The builder's debian-policy ($policy) is older than the package's Standards-Version ($sv). Update debian-policy in the builder image."
	fi
}
