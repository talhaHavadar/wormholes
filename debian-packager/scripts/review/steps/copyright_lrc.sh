# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_copyright_lrc() {
	if ! have lrc; then
		status skipped
		summary "lrc is not installed on the builder, so no licence check against debian/copyright ran"
		notify "The builder has no lrc, so review did not compare the licences in the tree with debian/copyright. Install the licenserecon package in the builder image."
		return 0
	fi
	log=$(mktemp)
	rc=0
	timeout 30m lrc >"$log" 2>&1 || rc=$?
	cat "$log"
	files=$(grep -c '|' "$log")
	files=$((files > 0 ? files - 1 : 0))
	rm -f "$log"
	if [ "$rc" -eq 0 ]; then
		status ok
		summary "lrc: the licences licensecheck detects match debian/copyright"
	elif [ "$rc" -eq 124 ]; then
		status warn
		summary "lrc timed out after 30m; the list above may be partial"
	else
		status warn
		summary "lrc: $files file(s) where debian/copyright and licensecheck disagree"
		hint "agent: each line is <licence in debian/copyright> | <licence licensecheck detected> <file>. Many are naming differences (Expat vs MIT, an exception spelled differently); read the file's own header before reporting. A real mismatch means the file needs its own Files: stanza or the stanza's License is wrong, which is a licensing issue"
	fi
}
