# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_copyright_format() {
	f=debian/copyright
	[ -f "$f" ] || {
		status fail
		summary "debian/copyright missing"
		return 1
	}
	url=https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
	problems=0

	first=$(awk 'NF { print; exit }' "$f")
	case "$first" in
	Format:* | Format-Specification:*) ;;
	*)
		status warn
		summary "debian/copyright is not machine-readable (no Format: field); propose a DEP-5 replacement"
		hint "agent: write the replacement from the licence evidence (copyright_lrc, prescan, author_check), not by reshuffling the old file. One Files: stanza per group of files with different holders or licence, including debian/*, and one standalone License paragraph per short name"
		return 0
		;;
	esac
	value=$(printf '%s' "$first" | sed 's/^[^:]*:[[:space:]]*//; s/[[:space:]]*$//')
	if [ "$value" != "$url" ]; then
		line=$(grep -n -m1 -E '^Format(-Specification)?:' "$f" | cut -d: -f1)
		echo "line $line: $first"
		echo "  replace with: Format: $url"
		problems=$((problems + 1))
	fi

	missing=$(grep -noE '/usr/share/common-licenses/[A-Za-z0-9][A-Za-z0-9.+_-]*' "$f" |
		while IFS=: read -r line path; do
			path=${path%.}
			[ -e "$path" ] || echo "line $line: $path does not exist on the builder"
		done)
	if [ -n "$missing" ]; then
		printf '%s\n' "$missing"
		problems=$((problems + $(printf '%s\n' "$missing" | wc -l)))
	fi

	# Files-Excluded patterns use copyright-format globbing, where * also
	# matches /, which is what find -path does.
	excluded=$(awk '
		/^Files-Excluded:/ { on = 1; sub(/^Files-Excluded:[[:space:]]*/, ""); print; next }
		on && /^[[:space:]]/ { print; next }
		{ on = 0 }
	' "$f" | tr -s ' \t' '\n\n' | sed '/^$/d')
	stale=$(printf '%s\n' "$excluded" | while IFS= read -r pat; do
		[ -n "$pat" ] || continue
		hit=$(find . -path ./.git -prune -o -path "./${pat#./}" -print 2>/dev/null | head -3)
		if [ -n "$hit" ]; then
			echo "Files-Excluded: $pat still matches:"
			printf '%s\n' "$hit" | sed 's/^/  /'
		fi
	done)
	if [ -n "$stale" ]; then
		printf '%s\n' "$stale"
		problems=$((problems + $(printf '%s\n' "$stale" | grep -c '^Files-Excluded:')))
	fi

	if [ "$problems" -eq 0 ]; then
		status ok
		summary "debian/copyright is DEP-5 with the 1.0 Format URL; common-licenses pointers and Files-Excluded are consistent"
		return 0
	fi
	status warn
	summary "$problems debian/copyright format problem(s), each with its line above"
	hint "agent: a Files-Excluded match means the tree is not the repacked one, or the exclusion is stale. Check which before reporting it"
}
