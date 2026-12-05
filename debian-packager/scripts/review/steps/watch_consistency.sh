# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)

# Prints the watch file as tab-separated records:
#   V<TAB>5|4|3|2     format version
#   O<TAB>key<TAB>val an option or field; the key is lowercase without - and _
#   U<TAB>url         a URL found in the file
# uscan compares option and field names case-insensitively and ignores - and _.
WC_PARSE_AWK='
function norm(k) { k = tolower(k); gsub(/[-_]/, "", k); return k }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function emit_opt(k, v) {
    printf "O\t%s\t%s\n", norm(k), v
    if (norm(k) ~ /^(source|dist)$/ && v ~ /^[a-z]+:\/\//) printf "U\t%s\n", v
}
{ gsub(/\r$/, ""); lines[NR] = $0 }
END {
    v5 = 0
    for (i = 1; i <= NR; i++) if (lines[i] ~ /^[Vv]ersion[ \t]*:[ \t]*5[ \t]*$/) v5 = 1
    if (v5) {
        print "V\t5"
        key = ""
        for (i = 1; i <= NR; i++) {
            l = lines[i]
            if (l ~ /^#/) continue
            if (l ~ /^[ \t]*$/) { if (key != "") emit_opt(key, val); key = ""; continue }
            if (l ~ /^[ \t]/ && key != "") { val = val " " trim(l); continue }
            if (key != "") emit_opt(key, val)
            if (match(l, /:/)) { key = substr(l, 1, RSTART - 1); val = trim(substr(l, RSTART + 1)) } else key = ""
        }
        if (key != "") emit_opt(key, val)
        exit
    }
    cur = ""
    n = 0
    for (i = 1; i <= NR; i++) {
        l = lines[i]
        if (cur == "" && l ~ /^[ \t]*#/) continue
        if (l ~ /\\[ \t]*$/) { sub(/\\[ \t]*$/, "", l); cur = cur trim(l) " "; continue }
        cur = cur l
        ent[++n] = trim(cur); cur = ""
    }
    if (cur != "") ent[++n] = trim(cur)
    for (i = 1; i <= n; i++) {
        e = ent[i]
        if (e == "" || e ~ /^#/) continue
        if (match(e, /^version[ \t]*=[ \t]*[0-9]+/)) {
            v = substr(e, 1, RLENGTH); sub(/^[^0-9]*/, "", v)
            print "V\t" v
            continue
        }
        if (e ~ /^opts[ \t]*=/) {
            sub(/^opts[ \t]*=[ \t]*/, "", e)
            if (substr(e, 1, 1) == "\"" || substr(e, 1, 1) == "\047") {
                q = substr(e, 1, 1); e = substr(e, 2)
                p = index(e, q)
                if (p == 0) { o = e; e = "" } else { o = substr(e, 1, p - 1); e = substr(e, p + 1) }
            } else {
                p = match(e, /[ \t]/)
                if (p == 0) { o = e; e = "" } else { o = substr(e, 1, p - 1); e = substr(e, p) }
            }
            m = split(o, seg, ",")
            k = ""
            for (j = 1; j <= m; j++) {
                if (seg[j] ~ /^[A-Za-z-]+(=|$)/) {
                    if (k != "") emit_opt(k, v)
                    p = index(seg[j], "=")
                    if (p) { k = substr(seg[j], 1, p - 1); v = substr(seg[j], p + 1) } else { k = seg[j]; v = "" }
                } else v = v "," seg[j]
            }
            if (k != "") emit_opt(k, v)
        }
        e = trim(e)
        split(e, tok, /[ \t]+/)
        if (tok[1] ~ /^[a-z][a-z0-9+.-]*:\/\//) printf "U\t%s\n", tok[1]
    }
}
'

# Reads URLs on stdin; prints "F<TAB>host/owner/repo" for a known forge and
# "N<TAB>host/path" for anything else.
WC_NORM_AWK='
function forge(h) {
    return h == "github.com" || h == "gitlab.com" || h == "codeberg.org" || h == "bitbucket.org" || \
        h == "git.sr.ht" || h == "salsa.debian.org" || h == "invent.kde.org" || h == "framagit.org" || \
        h ~ /^gitlab\./ || h ~ /^gitea\./
}
{
    u = tolower($0)
    sub(/^git\+/, "", u)
    sub(/^[a-z][a-z0-9+.-]*:\/\//, "", u)
    sub(/^[^\/@]*@/, "", u)
    sub(/[?#].*$/, "", u)
    if (u ~ /^[^\/]+:[^\/0-9]/) sub(/:/, "/", u)
    sub(/:[0-9]+\//, "/", u)
    sub(/^www\./, "", u)
    n = split(u, raw, "/")
    m = 0
    for (i = 1; i <= n; i++) if (raw[i] != "") c[++m] = raw[i]
    if (m == 0) next
    if (c[1] == "api.github.com" && c[2] == "repos") { c[1] = "github.com"; for (i = 2; i + 1 <= m; i++) c[i] = c[i + 1]; m-- }
    if (c[1] == "codeload.github.com") c[1] = "github.com"
    h = c[1]
    if (!forge(h)) { out = c[1]; for (i = 2; i <= m && i <= 3; i++) out = out "/" c[i]; print "N\t" out; delete c; next }
    keep = m
    if (h == "github.com" || h == "codeberg.org" || h == "bitbucket.org" || h == "git.sr.ht") keep = (m < 3 ? m : 3)
    else for (i = 4; i <= m; i++) if (c[i] ~ /^(-|releases|tags|archive|tree|blob|raw|repository)([.]|$)/) { keep = i - 1; break }
    out = c[1]
    for (i = 2; i <= keep; i++) out = out "/" c[i]
    sub(/[.]git$/, "", out)
    print "F\t" out
    delete c
}
'

wc_norm() { LC_ALL=C awk "$WC_NORM_AWK"; }

wc_opt() { awk -F'\t' -v k="$1" '$1 == "O" && $2 == k { print $3 }' "$WC_T/watch.tsv"; }

wc_excluded() {
	awk '
		/^[ \t]*$/ { exit }
		/^Files-Excluded(-[^:]*)?:/ { on = 1; sub(/^[^:]*:[ \t]*/, ""); print; next }
		on && /^[ \t]/ { print; next }
		{ on = 0 }
	' debian/copyright 2>/dev/null | tr -s ' \t' '\n\n' | sed '/^$/d'
}

wc_copyright_source() {
	awk '
		/^[ \t]*$/ { exit }
		/^Source:/ { on = 1; sub(/^Source:[ \t]*/, ""); print; next }
		on && /^[ \t]/ { print; next }
		{ on = 0 }
	' debian/copyright 2>/dev/null | grep -oE '(https?|git)://[^ <>)",]+' | sed 's/[.;]*$//'
}

wc_metadata_repos() {
	[ -f debian/upstream/metadata ] || return 0
	sed -n 's/^[ \t]*Repository\(-Browse\)\{0,1\}:[ \t]*//p' debian/upstream/metadata |
		sed "s/^[\"']//; s/[\"'][ \t]*\$//; s/[ \t]*#.*\$//"
}

wc_watch_projects() {
	awk -F'\t' '$1 == "U" { print $2 }' "$WC_T/watch.tsv"
	_tpl=$(wc_opt template | head -1 | tr 'A-Z' 'a-z')
	_own=$(wc_opt owner | head -1)
	_prj=$(wc_opt project | head -1)
	_hst=$(wc_opt host | head -1)
	if [ -n "$_own" ] && [ -n "$_prj" ]; then
		case $_tpl in
		github) echo "https://github.com/$_own/$_prj" ;;
		gitlab) echo "https://${_hst:-gitlab.com}/$_own/$_prj" ;;
		esac
	fi
}

# wc_set <name> <urls-on-stdin> writes forge projects to $WC_T/set.<name>
# and the other hosts to $WC_T/other.<name>.
wc_set() {
	wc_norm >"$WC_T/n.$1"
	sed -n 's/^F\t//p' "$WC_T/n.$1" | sort -u >"$WC_T/set.$1"
	sed -n 's/^N\t//p' "$WC_T/n.$1" | sort -u >"$WC_T/other.$1"
}

wc_join() { paste -sd ',' - | sed 's/,/, /g'; }

wc_add() {
	WC_SUMMARY="${WC_SUMMARY:+$WC_SUMMARY; }$1"
	WC_HINT="${WC_HINT:+$WC_HINT }$2"
	WC_WARN=1
}

wc_check_format() {
	WC_FMT=none
	if [ ! -f debian/watch ]; then
		echo "format: no debian/watch (the watch step reports this)"
		WC_R_FORMAT=skipped
		return 0
	fi
	WC_FMT=$(awk -F'\t' '$1 == "V" { print $2; exit }' "$WC_T/watch.tsv")
	[ -n "$WC_FMT" ] || WC_FMT=unknown
	if [ "$WC_FMT" = 5 ]; then
		_unt=$(wc_opt untrackable | head -1)
		if [ -n "$(wc_opt untrackable)" ] || grep -qi '^[ 	]*untrackable[ 	]*:' debian/watch; then
			WC_UNTRACKABLE=1
			echo "format: version 5, Untrackable: ${_unt:-no reason given}"
		else
			echo "format: version 5"
		fi
		WC_R_FORMAT=ok
		return 0
	fi
	if [ "$WC_FMT" = unknown ]; then
		echo "format: could not tell the watch format (no Version: 5 header and no version= line)"
		WC_R_FORMAT=ok
		return 0
	fi
	echo "format: old format, version $WC_FMT"
	wc_add "format: debian/watch is version $WC_FMT, not 5" "Format: minor. Suggest the version 5 conversion shown in the log."
	WC_R_FORMAT=warn
	if ! have uscan; then
		echo "conversion: skipped, uscan is not installed"
		return 0
	fi
	if ! _why=$(watch_unsafe_reasons debian/watch); then
		echo "conversion: skipped, uscan was not run because debian/watch is unsafe:"
		printf '%s\n' "$_why" | sed 's/^/  /'
		return 0
	fi
	mkdir "$WC_T/conv" || return 0
	cp debian/watch "$WC_T/conv/watch"
	_uv=$(dpkg-parsechangelog -S Version 2>/dev/null | sed 's/^[0-9]*://; s/-[^-]*$//') || _uv=
	_to=
	have timeout && _to="timeout 30"
	# --update-watchfile rewrites the --watchfile in place and exits 1 even on success.
	(cd "$WC_T/conv" && $_to uscan --no-conf --update-watchfile --watchfile watch \
		--package wc-convert --upstream-version "${_uv:-0}" --no-download >out 2>&1) || true
	if grep -qi '^[ 	]*Version[ 	]*:[ 	]*5' "$WC_T/conv/watch" 2>/dev/null; then
		echo "conversion: version 5 equivalent made by uscan --update-watchfile (check it before use, defaults differ):"
		sed 's/^/  /' "$WC_T/conv/watch" | head -40
	else
		echo "conversion: this uscan could not convert the watch file; skipped"
		head -5 "$WC_T/conv/out" 2>/dev/null | sed 's/^/  /'
	fi
}

wc_check_repack() {
	WC_R_REPACK=ok
	_src=$(dpkg-parsechangelog -S Version 2>/dev/null) || _src=
	_src=${_src#*:}
	case $_src in
	*-*) _up=${_src%-*} ;;
	*) _up= ;;
	esac
	if [ -z "$_up" ]; then
		echo "repack: skipped, native package or no changelog version"
		WC_R_REPACK=skipped
		return 0
	fi
	_sfx=
	if printf '%s\n' "$_up" | grep -qE '[+~](dfsg|ds|repack)[0-9]*([.+~]|$)'; then
		_sfx=$(printf '%s\n' "$_up" | grep -oE '[+~](dfsg|ds|repack)[0-9]*' | head -1)
	fi
	_ex=$(wc_excluded)
	_all=0
	_eff=0
	_godeps=
	while IFS= read -r _p; do
		[ -n "$_p" ] || continue
		_all=$((_all + 1))
		_q=${_p#./}
		_q=${_q%/}
		case $_q in
		debian | debian/\* | debian/\*\*) ;;
		*) _eff=$((_eff + 1)) ;;
		esac
		case $_q in
		*Godeps/_workspace*) _godeps=1 ;;
		esac
	done <<EOT
$_ex
EOT
	echo "repack: upstream version $_up, suffix ${_sfx:-none}, Files-Excluded entries $_all ($_eff beyond upstream debian/)"
	if [ -n "$_godeps" ]; then
		echo "repack: Files-Excluded lists Godeps/_workspace, which is obsolete"
		wc_add "repack: Files-Excluded has the stale Godeps/_workspace entry" "Repack: a stale Godeps/_workspace exclusion is minor."
		WC_R_REPACK=warn
	fi
	if [ "$_eff" -gt 0 ] && [ -z "$_sfx" ]; then
		echo "repack: Files-Excluded removes files but the version has no +dfsg, +ds or +repack suffix"
		wc_add "repack: Files-Excluded set but version $_up has no repack suffix" "Repack: the version should carry a repack suffix such as +dfsg when files are excluded."
		WC_R_REPACK=warn
	elif [ "$_eff" -eq 0 ] && [ -n "$_sfx" ]; then
		echo "repack: version has suffix $_sfx but Files-Excluded excludes nothing beyond upstream debian/"
		wc_add "repack: suffix $_sfx but no Files-Excluded" "Repack: check how the tarball is repacked (debian/README.source, a get-orig-source script) before reporting."
		WC_R_REPACK=warn
	elif [ "$_eff" -eq 0 ] && [ "$_all" -gt 0 ]; then
		echo "repack: Files-Excluded only removes upstream debian/, which needs no repack suffix"
	elif [ "$_eff" -gt 0 ] && [ -n "$_sfx" ]; then
		if [ "$WC_FMT" = none ] || [ -n "$WC_UNTRACKABLE" ]; then
			echo "repack: watch file handling not checked (no tracked watch file)"
		else
			_rs=$(wc_opt repacksuffix | sed '/^$/d')
			_dm=$(wc_opt dversionmangle | grep -iE '^(auto$|.*(dfsg|repack|[+~.\\]ds))' || true)
			if [ -z "$_rs" ] && [ -z "$_dm" ]; then
				echo "repack: watch file has no repacksuffix and no dversionmangle that strips $_sfx"
				wc_add "repack: watch lacks repacksuffix or a dversionmangle for $_sfx" "Repack: add repacksuffix=$_sfx or dversionmangle=auto to debian/watch so uscan compares versions correctly."
				WC_R_REPACK=warn
			else
				echo "repack: watch file handles the suffix (repacksuffix=${_rs:-unset}, dversionmangle=${_dm:-unset})"
			fi
		fi
	fi
}

wc_check_signing() {
	WC_R_SIGN=ok
	if [ "$WC_FMT" = none ] || [ -n "$WC_UNTRACKABLE" ]; then
		echo "signing: skipped, no tracked watch file"
		WC_R_SIGN=skipped
		return 0
	fi
	_mode=$(wc_opt pgpmode | head -1 | tr 'A-Z' 'a-z')
	_sig=$(wc_opt pgpsigurlmangle | head -1)
	_on=
	[ -n "$_sig" ] && _on=1
	case $_mode in
	'' | none) ;;
	*) _on=1 ;;
	esac
	if [ -z "$_on" ]; then
		echo "signing: the watch file does not check signatures"
		WC_HINT_SIGN="Signing: if upstream signs release tags or tarballs, add pgpmode=auto or pgpsigurlmangle to debian/watch. This is not an issue."
		return 0
	fi
	if [ -f debian/upstream/signing-key.asc ] || [ -f debian/upstream/signing-key.pgp ]; then
		echo "signing: the watch file checks signatures and a signing key is present"
		return 0
	fi
	echo "signing: the watch file checks signatures (pgpmode=${_mode:-unset}, pgpsigurlmangle=${_sig:-unset}) but debian/upstream/signing-key.asc is missing"
	wc_add "signing: debian/upstream/signing-key.asc missing" "Signing: uscan will fail to verify without debian/upstream/signing-key.asc."
	WC_R_SIGN=warn
}

wc_check_upstream() {
	WC_R_UP=ok
	if [ "$WC_FMT" != none ] && [ -z "$WC_UNTRACKABLE" ]; then wc_watch_projects | wc_set watch; else : | wc_set watch; fi
	wc_copyright_source | wc_set copyright
	wc_metadata_repos | wc_set metadata
	_have=
	_miss=
	_desc=
	for _n in watch copyright metadata; do
		_vals=$(wc_join <"$WC_T/set.$_n")
		_desc="${_desc:+$_desc; }$_n=${_vals:-none}"
		if [ -s "$WC_T/set.$_n" ]; then
			_have="$_have $_n"
		elif [ -s "$WC_T/other.$_n" ]; then
			_miss="${_miss:+$_miss, }$_n (not a known forge: $(wc_join <"$WC_T/other.$_n"))"
		else
			_miss="${_miss:+$_miss, }$_n"
		fi
	done
	echo "upstream: $_desc"
	[ -n "$_miss" ] && echo "upstream: no forge project from $_miss"
	set -- $_have
	if [ "$#" -lt 2 ]; then
		echo "upstream: fewer than two sources name a forge project, nothing to compare"
		return 0
	fi
	cp "$WC_T/set.$1" "$WC_T/common"
	shift
	for _n in "$@"; do
		comm -12 "$WC_T/common" "$WC_T/set.$_n" >"$WC_T/common.new"
		mv "$WC_T/common.new" "$WC_T/common"
	done
	if [ -s "$WC_T/common" ]; then
		echo "upstream: sources agree on $(head -1 "$WC_T/common")"
		return 0
	fi
	echo "upstream: the sources name different projects"
	wc_add "upstream: projects differ ($_desc)" "Upstream: projects move. Check whether upstream was renamed or relocated before reporting. Report a real mismatch as minor."
	WC_R_UP=warn
}

step_watch_consistency() {
	WC_T=$(mktemp -d) || {
		status fail
		summary "could not create a temp dir"
		return 1
	}
	WC_SUMMARY=
	WC_HINT=
	WC_HINT_SIGN=
	WC_WARN=
	WC_UNTRACKABLE=
	WC_FMT=none
	: >"$WC_T/watch.tsv"
	[ -f debian/watch ] && { LC_ALL=C awk "$WC_PARSE_AWK" debian/watch >"$WC_T/watch.tsv" || true; }
	wc_check_format
	wc_check_repack
	wc_check_signing
	wc_check_upstream
	rm -rf "$WC_T"
	echo
	echo "=== watch_consistency ==="
	echo "format: $WC_R_FORMAT"
	echo "repack: $WC_R_REPACK"
	echo "signing: $WC_R_SIGN"
	echo "upstream: $WC_R_UP"
	if [ -n "$WC_WARN" ]; then
		status warn
		summary "$WC_SUMMARY"
		hint "agent: $WC_HINT${WC_HINT_SIGN:+ $WC_HINT_SIGN}"
		return 0
	fi
	status ok
	if [ "$WC_FMT" = none ]; then
		summary "no debian/watch; repack and upstream checks done"
	elif [ -n "$WC_UNTRACKABLE" ]; then
		summary "watch file is version 5 and untrackable; repack and upstream checks done"
	else
		summary "watch format, repack handling, signing and upstream project are consistent"
	fi
	[ -n "$WC_HINT_SIGN" ] && hint "agent: $WC_HINT_SIGN"
	return 0
}
