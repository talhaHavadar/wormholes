# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_author_check() {
	have dfsg-author-check || {
		status skipped
		summary "dfsg-author-check is not installed on the builder"
		notify "The builder has no dfsg-author-check, so review could not list copyright holders missing from debian/copyright. Install the dfsg-author-check package in the builder image."
		return 0
	}
	[ -f debian/copyright ] || {
		status fail
		summary "debian/copyright missing"
		return 1
	}
	rc=0
	timeout 10m dfsg-author-check -max-files 3 . || rc=$?
	case "$rc" in
	0)
		status ok
		summary "every copyright holder found in the tree is named in debian/copyright"
		;;
	1)
		status warn
		summary "copyright holders in the tree that debian/copyright does not name (list above)"
		hint "agent: names are matched loosely, so check each against debian/copyright first. Grade a real omission by Policy 2.3: blocker if the file is built into a binary package, minor if it ships in no binary package or is installed as plain text with its notice intact, important if you cannot tell which"
		;;
	124)
		status warn
		summary "dfsg-author-check timed out after 10m; the list above may be partial"
		;;
	*)
		status fail
		summary "dfsg-author-check exited $rc"
		return 1
		;;
	esac
	return 0
}
