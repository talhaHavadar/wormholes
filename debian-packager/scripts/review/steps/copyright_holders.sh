# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_copyright_holders() {
	[ -f debian/copyright ] || {
		status fail
		summary "debian/copyright missing"
		return 1
	}
	[ -f debian/changelog ] || {
		status fail
		summary "debian/changelog missing"
		return 1
	}
	authors=$(awk '/^ -- /{ sub(/^ -- /,""); sub(/[[:space:]]*<.*/,""); print }' debian/changelog | sort -u)
	holders=$(awk '
		BEGIN { in_deb=0 }
		/^Files:/                { in_deb = ($0 ~ /(^|[[:space:]])debian\/\*/) ? 1 : 0; in_cp=0; next }
		in_deb && /^Copyright:/  { sub(/^Copyright:[[:space:]]*/,""); print; in_cp=1; next }
		in_deb && in_cp && /^[[:space:]]/ { sub(/^[[:space:]]+/,""); print; next }
		in_deb && /^[A-Za-z-]+:/ { in_cp=0 }
		/^$/                     { in_deb=0; in_cp=0 }
	' debian/copyright)
	missing=$(printf '%s\n' "$authors" | while IFS= read -r name; do
		[ -n "$name" ] || continue
		printf '%s\n' "$holders" | grep -qiF -- "$name" || printf '%s\n' "$name"
	done)
	echo "=== debian/changelog authors ==="
	printf '%s\n' "$authors"
	echo
	echo "=== debian/* Copyright lines in debian/copyright ==="
	printf '%s\n' "$holders"
	if [ -z "$missing" ]; then
		status ok
		summary "every debian/changelog author is named in the debian/* stanza of debian/copyright"
		return 0
	fi
	echo
	echo "=== changelog authors missing from the debian/* stanza ==="
	printf '%s\n' "$missing"
	status warn
	summary "$(printf '%s\n' "$missing" | wc -l) changelog author(s) missing from the debian/* stanza: $(printf '%s' "$missing" | paste -sd ',' - | sed 's/,/, /g')"
	hint "agent: names are compared without e-mail addresses. Report as minor: the debian/* stanza should name everyone who holds copyright in the packaging"
}
