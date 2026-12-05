# prelude.sh — shared shell stage library for the debian-packager tools.
#
# Go prepends this to each tool body and runs the combined script as a single,
# self-contained command on the builder. Nothing is assumed to survive between
# tool runs: every tool composes the stages it needs here, in one invocation.
#
# Temp dirs we create are removed on success and kept on failure (so a broken
# build can be inspected); the next run sweeps any left behind. A tool body
# marks the run successful with `_RESULT=ok` once it has done its job — so the
# final command must NOT be exec'd, or the EXIT trap won't run.
#
# Output markers the Go side parses:
#   ISPKG_WORKSPACE=<dir>   the git clone workspace
#   ISPKG_ERROR: <msg>      a prerequisite failed; relayed to the user as an error
#   ISPKG_WARNING: <msg>    a non-fatal caveat; relayed as a warning
#   ISPKG_STEP_*            step blocks (see the helpers below); review wraps
#                           every checklist step in them, and the build tools
#                           (build-binary.sh, build-source.sh) each emit one
#                           standalone block for their build-log analysis
# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
set -eu

_CLEANUP=
_RESULT=fail

emit_error() { echo "ISPKG_ERROR: $*" >&2; }
emit_warning() { echo "ISPKG_WARNING: $*" >&2; }

# register_cleanup <dir> — mark a temp dir for removal on a clean exit.
register_cleanup() { _CLEANUP="$_CLEANUP $1"; }

# on_exit removes the registered temp dirs on success, or keeps them and points
# the user at them on failure.
on_exit() {
	_st=$?
	if [ -n "$_CLEANUP" ]; then
		if [ "$_RESULT" = ok ]; then
			# shellcheck disable=SC2086  # word-split the dir list
			rm -rf -- $_CLEANUP 2>/dev/null || true
		else
			emit_warning "kept for debugging (exit $_st):$_CLEANUP"
		fi
	fi
	exit "$_st"
}
trap on_exit EXIT

# acquire_source <kind> <repo-or-path> <ref> <depth>
#   git:   clone into a fresh temp workspace (with a sibling build-area for
#          sbuild), then cd into the package dir. Workspaces live under a
#          fixed root (${TMPDIR:-/tmp}) so every run sweeps the same place
#          regardless of the runner's starting cwd. Echoes ISPKG_WORKSPACE=<dir>.
#   local: the runner already set cwd to the source tree (and contained mounts
#          it), so there is nothing to do.
acquire_source() {
	if [ "$1" = git ]; then
		prefix=interstellar-build-
		root=${TMPDIR:-/tmp}
		# Sweep only STALE leftovers (kept-on-failure workspaces from earlier
		# runs): age-gated so a concurrent call's live workspace on the same
		# builder survives. 24h outlasts any sane build; note the top-level
		# dir mtime stays at creation time (sbuild writes inside build-area/),
		# so a build longer than this could still be reaped mid-run.
		find "$root" -maxdepth 1 -name "${prefix}*" -mmin +1440 \
			-exec rm -rf -- {} + 2>/dev/null || true
		d=$(cd "$(mktemp -d "$root/${prefix}XXXXXX")" && pwd)
		register_cleanup "$d"
		echo "ISPKG_WORKSPACE=$d"
		# Assemble the clone argv in a subshell so reusing the positional list does
		# not clobber the tool args the caller still holds in "$@".
		(
			repo=$2
			ref=$3
			depth=$4
			set -- clone
			[ -n "$ref" ] && set -- "$@" --branch "$ref"
			[ "${depth:-0}" -gt 0 ] 2>/dev/null && set -- "$@" --depth "$depth"
			exec git "$@" -- "$repo" "$d/pkg"
		) || {
			emit_error "git clone failed for $2${3:+ (ref $3)}"
			exit 1
		}
		mkdir -p "$d/build-area"
		cd "$d/pkg"
	fi
	# Anchor the source tree for later stages. Multi-step tools (review) use
	# this to defensively cd back before each step, guarding against
	# subprocesses that leak cwd (uscan/debuild have been observed to).
	# shellcheck disable=SC2034  # read by the review fragments (run_step*)
	ISPKG_SRCDIR=$PWD
}

# is_snapshot_package reports whether the package uses the `snapshot` tool
# rather than uscan-driven upstream tracking. Any one of these signals counts:
#   * debian/snapshot.conf exists       (explicit, default config location)
#   * UPSTREAM_URL is set in the env    (explicit, env-driven config)
#   * the top changelog version carries snapshot's encoded git stamp,
#     ~git<date>.<sha> or +git<date>.<sha>  (the version pattern snapshot
#     itself writes; reliable even when both configs are absent)
# A non-default snapshot config path (-c <path>) is not auto-detected — the
# user must point review at it explicitly (symlink it to debian/snapshot.conf
# or export UPSTREAM_URL).
is_snapshot_package() {
	[ -f debian/snapshot.conf ] && return 0
	[ -n "${UPSTREAM_URL:-}" ] && return 0
	[ -f debian/changelog ] || return 1
	ver=$(dpkg-parsechangelog -S Version 2>/dev/null) || return 1
	case "$ver" in
	*~git[0-9]* | *+git[0-9]*) return 0 ;;
	esac
	return 1
}

# fetch_orig — make the upstream tarball available for a non-native package.
# The orig lands in ../ (where dpkg-source and sbuild look).
#
# Source selection:
#   native package         -> no orig needed
#   snapshot package       -> use `snapshot orig` (uscan can't synthesise
#                             monorepo-subdir or multi-component origs).
#                             Requires `snapshot` on the builder PATH.
#                             See is_snapshot_package for the detection.
#   otherwise              -> `gbp export-orig` first (regenerate the orig from
#                             the pristine-tar/upstream branch, no network),
#                             falling back to uscan --download-current-version
#                             when gbp is absent or has nothing to export.
#
# A failure is relayed clearly via ISPKG_ERROR instead of surfacing later as a
# confusing dpkg-source error.
fetch_orig() {
	{ [ -f debian/source/format ] && grep -q '(native)' debian/source/format; } && return 0
	if is_snapshot_package; then
		if ! command -v snapshot >/dev/null 2>&1; then
			emit_error "snapshot-based package detected but the 'snapshot' tool is not on the builder PATH"
			return 1
		fi
		snapshot orig && return 0
		emit_error "snapshot orig failed (could not regenerate orig from upstream/pristine-tar)"
		return 1
	fi
	# Prefer git-buildpackage's orig export for git-maintained packages: it
	# rebuilds the orig from the pristine-tar/upstream branch with no network
	# round-trip. Only attempt it when gbp is installed, and fall back to uscan
	# when it has nothing to export (no pristine-tar data, no upstream branch).
	if command -v gbp >/dev/null 2>&1; then
		gbp export-orig && return 0
		emit_warning "gbp export-orig produced no orig; falling back to uscan"
	fi
	if ! reasons=$(watch_unsafe_reasons); then
		emit_error "$(watch_refusal_message "$reasons")"
		return 1
	fi
	uscan --download-current-version && return 0
	emit_error "orig tarball fetch failed (gbp export-orig and uscan --download-current-version)"
	return 1
}

# require_tool <command> <package> — fail with an actionable message when a
# helper this stage needs is not installed on the builder.
require_tool() {
	command -v "$1" >/dev/null 2>&1 && return 0
	emit_error "$1 not found on the builder — install $2 there to use this"
	return 1
}

# ── debian/watch guard ──────────────────────────────────────────────────
# A watch file can make uscan run code: the ctype option's value is
# interpolated into a Perl eval, and a "transport::address" git URL (ext::)
# runs a command. Packages under review may come from someone else
# (sponsoring), so every uscan call goes through watch_unsafe_reasons
# first. The checks are deliberately narrow: they refuse only the values
# known to make uscan do something other than fetch from an upstream site,
# and leave judging the watch file's correctness to uscan.
#
# Option names are compared the way uscan compares them: case-insensitive,
# with "-" and "_" ignored, so "C-Type:", "ctype=" and "--ctype" are the
# same option. A whole-word count of "ctype" must equal the number of ctype
# options parsed, so no spelling slips past the parser. Comment lines are
# skipped because uscan never reads them.
#
# shellcheck disable=SC2016  # $0 etc. are awk's, expansion is not wanted
ISPKG_WATCH_GUARD_AWK='
BEGIN {
    schemes["http"] = 1; schemes["https"] = 1; schemes["ftp"] = 1; schemes["git"] = 1
    modes["http"] = 1; modes["https"] = 1; modes["ftp"] = 1; modes["git"] = 1
    modes["gitlab"] = 1; modes["metacpan"] = 1; modes["svn"] = 1
}
/^[ \t]*#/ { next }
{
    line = $0
    low = tolower(line)

    rest = low
    while (match(rest, /[a-z][a-z0-9+.-]*:\/\//)) {
        s = substr(rest, RSTART, RLENGTH - 3)
        if (!(s in schemes)) bad_scheme = s
        rest = substr(rest, RSTART + RLENGTH)
    }
    if (low ~ /(^|[^a-z0-9+.-])[a-z][a-z0-9+.-]*::[^ \t]/) transport = 1

    rest = line; lrest = low
    while (match(lrest, /[a-z0-9_-]+[ \t]*[=:]/)) {
        name = substr(lrest, RSTART, RLENGTH)
        sub(/[ \t]*[=:]$/, "", name)
        gsub(/[-_]/, "", name)
        rest = substr(rest, RSTART + RLENGTH)
        lrest = substr(lrest, RSTART + RLENGTH)
        if (name != "ctype" && name != "mode") continue
        v = rest
        sub(/^[ \t]*/, "", v)
        match(v, /^[^,"\047 \t]*/)
        v = substr(v, 1, RLENGTH)
        if (name == "ctype") {
            parsed_ctype++
            if (v != "perl" && v != "nodejs") bad_ctype = 1
        } else if (!(tolower(v) in modes)) {
            bad_mode = 1
        }
    }

    t = low
    gsub(/[-_]/, "", t)
    while (match(t, /(^|[^a-z0-9])ctype([^a-z0-9]|$)/)) {
        seen_ctype++
        t = substr(t, RSTART + RLENGTH - 1)
    }
}
END {
    if (bad_scheme != "") printf "it uses a %s:// URL; only http, https, ftp and git URLs are allowed\n", substr(bad_scheme, 1, 20)
    if (transport) print "it contains a git \"transport::address\" URL, which can run a command"
    if (bad_ctype || seen_ctype != parsed_ctype) print "it has a ctype option whose value is not exactly perl or nodejs (uscan evaluates that value as Perl)"
    if (bad_mode) print "it has a mode option that is not one of http, ftp, git, gitlab, metacpan or svn"
}
'

# watch_unsafe_reasons [watchfile] prints why uscan must not run on the
# watch file, one reason per line, and returns 1. It prints nothing and
# returns 0 for a safe or absent file; uscan reports a missing file itself.
# ISPKG_TRUST_WATCH=1 in the builder's environment disables the guard;
# the agent has no way to set it.
watch_unsafe_reasons() {
	_wf=${1:-debian/watch}
	[ "${ISPKG_TRUST_WATCH:-}" = 1 ] && return 0
	[ -f "$_wf" ] || return 0
	_r=
	if [ "$(LC_ALL=C tr -d '\011\012\015\040-\176\200-\377' <"$_wf" | wc -c)" -gt 0 ]; then
		_r="it contains control characters"
	fi
	_a=$(printf '%s' "$ISPKG_WATCH_GUARD_AWK" | LC_ALL=C awk -f - "$_wf")
	_r=$(printf '%s\n%s\n' "$_r" "$_a" | sed '/^$/d')
	[ -z "$_r" ] && return 0
	printf '%s\n' "$_r"
	return 1
}

watch_refusal_message() {
	printf 'refused to run uscan on debian/watch: %s. A crafted watch file can make uscan execute code; tell the user to inspect debian/watch by hand. If they trust it, the builder admin can set ISPKG_TRUST_WATCH=1 in the builder environment.' \
		"$(printf '%s' "$1" | paste -sd ';' - | sed 's/;/; /g')"
}

# ── step markers ────────────────────────────────────────────────────────
# From inside an ISPKG_STEP_BEGIN/END block, these emit:
#   ISPKG_STEP_STATUS:  <ok|warn|fail|skipped>
#   ISPKG_STEP_SUMMARY: <one-line takeaway shown to the agent>
#   ISPKG_STEP_HINT:    <follow-up suggestion for the agent>
#   ISPKG_STEP_NOTIFY:  <message the agent must relay to the user verbatim>
# A step that doesn't set STATUS gets ok on exit 0, fail otherwise. notify
# is for what only the user can act on (a refused watch file, a tool the
# builder lacks); it may be emitted more than once per step.
status() { echo "ISPKG_STEP_STATUS: $1"; }
summary() { echo "ISPKG_STEP_SUMMARY: $*"; }
hint() { echo "ISPKG_STEP_HINT: $*"; }
notify() { echo "ISPKG_STEP_NOTIFY: $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

# run_lintian <label> [lintian args...] runs lintian with experimental,
# info and pedantic tags and sets the step status from the tags it printed.
# lintian exits 0 for warnings and exits 2 only for --fail-on tags, so its
# exit status cannot tell a clean package from one with warnings.
run_lintian() {
	_label=$1
	shift
	_log=$(mktemp)
	_rc=0
	lintian -EIL +pedantic "$@" >"$_log" 2>&1 || _rc=$?
	cat "$_log"
	if [ "$_rc" -ne 0 ] && [ "$_rc" -ne 2 ]; then
		rm -f "$_log"
		status fail
		summary "lintian $_label failed to run (exit $_rc)"
		return 1
	fi
	echo
	echo "=== tag counts ==="
	awk '/^[EWIPX]: / {
		line = $0; sev = substr(line, 1, 1)
		sub(/^[EWIPX]: [^:]*: /, "", line); split(line, a, " ")
		c[sev " " a[1]]++
	} END { for (k in c) printf "%5d  %s\n", c[k], k }' "$_log" | sort -k2,2 -k1,1nr
	_counts=
	for _s in E W I P X; do
		_counts="$_counts $_s=$(grep -c "^$_s: " "$_log")"
	done
	_e=$(grep -c '^E: ' "$_log")
	_w=$(grep -c '^W: ' "$_log")
	rm -f "$_log"
	_counts=${_counts# }
	if [ "$_e" -gt 0 ] || [ "$_w" -gt 0 ]; then
		status warn
		summary "lintian $_label: $_counts"
		hint "agent: every E needs a fix; every W needs a fix or an override with a reason. I, P and X tags are optional: report one only if it shows a real problem. Run lintian-explain-tags <tag> on the builder for a tag's explanation"
		return 0
	fi
	status ok
	summary "lintian $_label: no errors or warnings ($_counts)"
}

# ── build-log warning analysis ──────────────────────────────────────────
#
# Categories:
#   S — dpkg-gencontrol undefined substvars       (dedup key: var+pkg)
#       Relationship substvars (${misc:Depends}, ${foo:Recommends}, ...) are
#       listed apart and not counted: they are undefined when nothing
#       contributed a value, which is normal.
#   P — dpkg-shlibdeps unresolvable plugin refs   (dedup key: symbol)
#   U — dpkg-shlibdeps "useless dependency"       (dedup key: path+lib)
#   O — other dpkg tool warnings                  (dedup key: full line)
#   D — dh_* warnings                             (dedup key: full line)
#   C — CMake Warning headers                     (dedup key: full line)
#
# No single quotes anywhere in the program — required, since it's
# single-quoted in shell.
# shellcheck disable=SC2016  # $0 etc. are awk's, expansion is not wanted
ISPKG_WARNINGS_AWK='
BEGIN {
    s_n = 0; p_n = 0; u_n = 0; o_n = 0; d_n = 0; c_n = 0; r_n = 0
    limit = 100
    nrel = split("depends pre-depends recommends suggests enhances breaks conflicts replaces provides built-using static-built-using", rf, " ")
    for (i = 1; i <= nrel; i++) relfield[rf[i]] = 1
}

# 1. dpkg-gencontrol undefined substvar
/dpkg-gencontrol: warning: .* substitution variable .* used, but is not defined/ {
    match($0, /package [^:]+:/); pkg = substr($0, RSTART + 8, RLENGTH - 9)
    match($0, /\$\{[^}]+\}/);    var = substr($0, RSTART, RLENGTH)
    k = var SUBSEP pkg
    fld = var; sub(/^.*:/, "", fld); sub(/\}$/, "", fld)
    if (tolower(fld) in relfield) {
        if (!(k in rsubst)) {
            rsubst[k] = 1; r_n++
            relpkgs[var] = relpkgs[var] " " pkg
        }
    } else if (!(k in subst)) {
        subst[k] = 1; s_n++
        varpkgs[var] = varpkgs[var] " " pkg
    }
    next
}

# 2. shlibdeps unresolvable plugin symbol
/dpkg-shlibdeps: warning:.*unresolvable reference to symbol .*: it is probably a plugin/ {
    match($0, /symbol [^ :]+/); sym = substr($0, RSTART + 7, RLENGTH - 7)
    plug[sym]++; p_n++
    next
}

# 3. shlibdeps useless dep
/dpkg-shlibdeps: warning: package could avoid a useless dependency if .* was not linked against / {
    if (match($0, /if [^ ]+ was not linked against [^ ]+/)) {
        frag = substr($0, RSTART, RLENGTH)
        n = split(frag, a, " ")
        # a[1]=if a[2]=<path> a[3]=was a[4]=not a[5]=linked a[6]=against a[7]=<lib>
        path = a[2]; lib = a[7]
        k = path SUBSEP lib
        if (!(k in use)) { use[k] = 1; u_n++ }
    }
    next
}

# 4. other dpkg tool warnings — the source-build side (unrepresentable diff
# changes, mode changes, missing fields). Deliberately NOT a catch-all for
# every dpkg-*: gencontrol and shlibdeps have dedicated buckets above, and
# their uncategorized variants stay unreported as before.
/^dpkg-source: warning: extracting unsigned source package/ { next }
/^dpkg-(source|genchanges|buildpackage): warning:/ {
    if (!($0 in dpkgw)) { dpkgw[$0] = 1; o_n++ }
    next
}

# 5. dh_* warning
/^dh_[a-z_]+: warning:/ {
    if (!($0 in dhw)) { dhw[$0] = 1; d_n++ }
    next
}

# 6. CMake warning block: header + following indented message lines.
# getline consumes lines from the main input stream, so any warning that
# begins immediately after (no blank line separating) would be lost — CMake
# in practice always emits a trailing blank, so this is acceptable. Un-
# indented lines like "Call Stack (most recent call first):" terminate the
# block; the raw log still carries the stack if a reviewer needs it.
/^CMake Warning at / {
    header = $0
    block = $0
    added = 0
    while (added < 8 && (getline line) > 0) {
        if (line !~ /^[[:space:]]/ && line != "") break
        block = block "\n" line
        added++
        if (line ~ /^[[:space:]]*$/ && added > 1) break
    }
    if (!(header in cmw)) { cmw[header] = block; c_n++ }
    next
}

END {
    pu = 0; for (s in plug) pu++
    if (mode == "totals") {
        printf "S=%d P=%dx%d U=%d O=%d D=%d C=%d\n", s_n, p_n, pu, u_n, o_n, d_n, c_n
        exit 0
    }

    printf "=== undefined substvars (%d) ===\n", s_n
    if (s_n == 0) print "(none)"
    else {
        i = 0
        for (v in varpkgs) {
            if (i++ >= limit) { printf "[... %d more omitted]\n", s_n - limit; break }
            n = split(varpkgs[v], a, " "); seen = ""; out = ""
            for (j = 1; j <= n; j++) {
                if (a[j] == "") continue
                if (index(seen, " " a[j] " ") == 0) {
                    seen = seen " " a[j] " "
                    out = out (out == "" ? "" : ", ") a[j]
                }
            }
            printf "%-24s used by: %s\n", v, out
        }
    }
    print ""

    printf "=== undefined relationship substvars, harmless (%d) ===\n", r_n
    if (r_n == 0) print "(none)"
    else {
        i = 0
        for (v in relpkgs) {
            if (i++ >= limit) { print "[... truncated]"; break }
            n = split(relpkgs[v], a, " "); seen = ""; out = ""
            for (j = 1; j <= n; j++) {
                if (a[j] == "") continue
                if (index(seen, " " a[j] " ") == 0) {
                    seen = seen " " a[j] " "
                    out = out (out == "" ? "" : ", ") a[j]
                }
            }
            printf "%-24s used by: %s\n", v, out
        }
    }
    print ""

    printf "=== shlibdeps: unresolvable plugin refs (%d total, %d unique symbol%s) ===\n", \
        p_n, pu, (pu == 1 ? "" : "s")
    if (p_n == 0) print "(none)"
    else {
        i = 0
        for (s in plug) {
            if (i++ >= limit) { printf "[... %d more omitted]\n", pu - limit; break }
            printf "%-40s x %d (plugin architecture -- usually expected)\n", s, plug[s]
        }
    }
    print ""

    printf "=== shlibdeps: useless dependencies (%d unique) ===\n", u_n
    if (u_n == 0) print "(none)"
    else {
        i = 0
        for (k in use) {
            if (i++ >= limit) { printf "[... %d more omitted]\n", u_n - limit; break }
            split(k, p, SUBSEP)
            printf "%-40s -> %s\n", p[1], p[2]
        }
    }
    print ""

    printf "=== other dpkg warnings (%d unique) ===\n", o_n
    if (o_n == 0) print "(none)"
    else {
        i = 0
        for (m in dpkgw) {
            if (i++ >= limit) { print "[... truncated]"; break }
            print m
        }
    }
    print ""

    printf "=== dh_ warnings (%d unique) ===\n", d_n
    if (d_n == 0) print "(none)"
    else {
        i = 0
        for (m in dhw) {
            if (i++ >= limit) { print "[... truncated]"; break }
            print m
        }
    }
    print ""

    printf "=== CMake warnings (%d unique) ===\n", c_n
    if (c_n == 0) print "(none)"
    else {
        i = 0
        for (h in cmw) {
            if (i++ >= limit) { print "[... truncated]"; break }
            print cmw[h]
            print ""
        }
    }
}
'

# build_warnings_report <log>... — categorized, deduped warning report.
build_warnings_report() {
	printf '%s' "$ISPKG_WARNINGS_AWK" | awk -f - "$@"
}

# build_warnings_totals <log>... — the one-line machine summary
# (S=<substvars> P=<total>x<unique plugin refs> U=<useless deps>
# O=<other dpkg> D=<dh> C=<cmake>).
build_warnings_totals() {
	printf '%s' "$ISPKG_WARNINGS_AWK" | awk -f - -v mode=totals "$@"
}

# ISPKG_WARNINGS_NONE — the totals line a clean log produces; callers compare
# build_warnings_totals output against this. Keep in sync with the totals
# printf in the awk END block above.
# shellcheck disable=SC2034  # read by the tool-body fragments
ISPKG_WARNINGS_NONE='S=0 P=0x0 U=0 O=0 D=0 C=0'

# fetch_binaries <spec> <debs-dir> [<logs-dir> [<source-dir>]] runs from the
# source tree. It fills the dirs with .deb files, build logs and (ppa only)
# source files, and returns 0 when at least one .deb arrived. On failure it
# sets BIN_STATUS (warn or fail), BIN_REASON, and optionally BIN_HINT and
# BIN_NOTIFY (what only the user or builder admin can fix).
# The binaryFileUrls and sourceFileUrls operations exist only in the devel
# version of the Launchpad API.
ISPKG_LP_API=https://api.launchpad.net/devel
ISPKG_DEBIAN_MIRROR=http://deb.debian.org/debian
ISPKG_DEBIAN_SECURITY=http://security.debian.org/debian-security
BIN_PKG=
BIN_VER=
BIN_SERIES=
BIN_ARCH=
BIN_DEBS=
BIN_LOGS=
BIN_SRC=
BIN_STATUS=warn
BIN_REASON=
BIN_HINT=
BIN_NOTIFY=
BIN_NOTE=
BIN_FETCHED=

# with_timeout <seconds> <command>...: plain run when timeout is missing.
with_timeout() {
	if have timeout; then
		timeout "$@"
	else
		shift
		"$@"
	fi
}

# bin_need <command> <package>: on a missing tool, sets the failure
# variables and returns 1.
bin_need() {
	have "$1" && return 0
	BIN_STATUS=fail
	BIN_REASON="$1 is not installed on the builder"
	BIN_NOTIFY="the builder is missing $1. Ask the builder admin to install $2 in the builder image"
	return 1
}

# version_matches <binary-version> <changelog-version>: equal, or the
# binary carries a binNMU suffix (+b<digits>) or the Salsa CI suffix
# (+salsaci+<digits>+<digits>).
version_matches() {
	[ "$1" = "$2" ] && return 0
	case $1 in
	"$2"+salsaci+[0-9]*+[0-9]*)
		_sr=${1#"$2"+salsaci+}
		case ${_sr%%+*} in "" | *[!0-9]*) return 1 ;; esac
		case ${_sr#*+} in "" | *[!0-9]*) return 1 ;; esac
		return 0
		;;
	esac
	case $1 in
	"$2"+b[0-9]*)
		case ${1#"$2"+b} in
		*[!0-9]*) return 1 ;;
		esac
		return 0
		;;
	esac
	return 1
}

# deb_matches_version <deb> <changelog-version>: the deb's Version matches,
# or the version in its Source field does (binNMUs name the source version
# there).
deb_matches_version() {
	_dv=$(dpkg-deb -f "$1" Version 2>/dev/null) || return 1
	version_matches "$_dv" "$2" && return 0
	_ds=$(dpkg-deb -f "$1" Source 2>/dev/null) || _ds=
	case $_ds in
	*"("*")"*)
		_ds=${_ds#*\(}
		_ds=${_ds%%\)*}
		version_matches "$_ds" "$2" && return 0
		;;
	esac
	return 1
}

# debs_version_mismatches <dir> <changelog-version>: prints the distinct
# versions of the .deb files that do not match, space separated, and
# returns 1 when there are any.
debs_version_mismatches() {
	_bad=
	for _d in "$1"/*.deb; do
		[ -f "$_d" ] || continue
		deb_matches_version "$_d" "$2" && continue
		_v=$(dpkg-deb -f "$_d" Version 2>/dev/null) || _v=unknown
		case " $_bad " in
		*" $_v "*) ;;
		*) _bad="$_bad $_v" ;;
		esac
	done
	[ -z "$_bad" ] && return 0
	printf '%s\n' "${_bad# }"
	return 1
}

# rmadison_suites <version>: reads rmadison output on stdin and prints the
# suites that carry this exact source version, one per line. Plain suites
# come first, then dashed ones (-security, -proposed-updates). Debug suites
# are left out. A component suffix (unstable/non-free) is dropped.
rmadison_suites() {
	awk -F'|' -v v="$1" '
	{
		for (i = 1; i <= NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i)
		if ($2 != v) next
		if ($4 !~ /(^|, )source(,|$)/) next
		s = $3
		sub(/\/.*/, "", s)
		if (s ~ /-debug$/ || (s in seen)) next
		seen[s] = 1
		if (s ~ /-/) other[++no] = s; else plain[++np] = s
	}
	END {
		for (i = 1; i <= np; i++) print plain[i]
		for (i = 1; i <= no; i++) print other[i]
	}'
}

arch_token_matches() {
	case $2 in
	all | any) return 0 ;;
	!*) return 1 ;;
	"$1") return 0 ;;
	esac
	have dpkg-architecture || return 1
	dpkg-architecture -a "$1" -i "$2" 2>/dev/null
}

# control_binary_packages <arch> [control-file]: prints "<package> <arch>"
# for each binary package built on <arch> or for all (the second word is
# "all" for Architecture: all packages, otherwise <arch>). udebs are skipped.
control_binary_packages() {
	_ctl=${2:-debian/control}
	awk -v RS= -F'\n' '
	{
		pkg = ""; arch = ""; skip = 0
		for (i = 1; i <= NF; i++) {
			if ($i ~ /^#/) continue
			l = tolower($i)
			if (l ~ /^source:/) skip = 1
			else if (l ~ /^package:/) { pkg = $i; sub(/^[^:]*:[ \t]*/, "", pkg) }
			else if (l ~ /^architecture:/) { arch = $i; sub(/^[^:]*:[ \t]*/, "", arch) }
			else if (l ~ /^package-type:[ \t]*udeb/) skip = 1
		}
		if (!skip && pkg != "") print pkg "\t" arch
	}' "$_ctl" | while IFS='	' read -r _p _a; do
		for _t in $_a; do
			if arch_token_matches "$1" "$_t"; then
				if [ "$_a" = all ]; then echo "$_p all"; else echo "$_p $1"; fi
				break
			fi
		done
	done
}

# apt_pick_version <source-name> <source-version>: reads `apt-cache show`
# output on stdin and prints the version of the package built from that
# source version. An exact match wins over binNMU versions (+bN); among
# those the highest N wins.
apt_pick_version() {
	awk -v RS= -F'\n' -v sn="$1" -v sv="$2" '
	BEGIN { best = -1 }
	{
		pkg = ""; ver = ""; src = ""
		for (i = 1; i <= NF; i++) {
			if ($i ~ /^Package:/) { pkg = $i; sub(/^Package:[ \t]*/, "", pkg) }
			else if ($i ~ /^Version:/) { ver = $i; sub(/^Version:[ \t]*/, "", ver) }
			else if ($i ~ /^Source:/) { src = $i; sub(/^Source:[ \t]*/, "", src) }
		}
		if (src == "") src = pkg
		name = src; sver = ver
		if (match(src, /\(.*\)/)) {
			sver = substr(src, RSTART + 1, RLENGTH - 2)
			sub(/[ \t]*\(.*$/, "", name)
		}
		if (name != sn || sver != sv) next
		score = -1
		if (ver == sv) score = 1000000
		else if (index(ver, sv "+b") == 1) {
			n = substr(ver, length(sv) + 3)
			if (n ~ /^[0-9]+$/) score = n + 0
		}
		if (score > best) { best = score; out = ver }
	}
	END { if (out != "") print out }'
}

# priv_apt <apt-tool> [args...]: runs apt against a private configuration
# in $ISPKG_APT_DIR, so the builder's own apt state is never read or changed.
priv_apt() {
	_tool=$1
	shift
	"$_tool" \
		-o Dir::Etc::SourceList="$ISPKG_APT_DIR/sources.list" \
		-o Dir::Etc::SourceParts=/dev/null \
		-o Dir::State::Lists="$ISPKG_APT_DIR/lists" \
		-o Dir::Cache="$ISPKG_APT_DIR/cache" \
		-o Dir::State::status=/dev/null \
		-o Debug::NoLocking=1 \
		-o Acquire::Languages=none \
		-o APT::Sandbox::User=root \
		"$@"
}

archive_apt_setup() {
	_key=/usr/share/keyrings/debian-archive-keyring.pgp
	[ -f "$_key" ] || _key=/usr/share/keyrings/debian-archive-keyring.gpg
	if [ ! -f "$_key" ]; then
		BIN_STATUS=fail
		BIN_REASON="no Debian archive keyring on the builder"
		BIN_NOTIFY="the builder is missing the Debian archive keyring. Ask the builder admin to install debian-archive-keyring in the builder image"
		return 1
	fi
	_mirror=$ISPKG_DEBIAN_MIRROR
	case $1 in
	*-security) _mirror=$ISPKG_DEBIAN_SECURITY ;;
	esac
	ISPKG_APT_DIR=$(mktemp -d)
	register_cleanup "$ISPKG_APT_DIR"
	mkdir -p "$ISPKG_APT_DIR/lists/partial" "$ISPKG_APT_DIR/cache/archives/partial"
	echo "deb [signed-by=$_key] $_mirror $1 main contrib non-free non-free-firmware" >"$ISPKG_APT_DIR/sources.list"
	if ! priv_apt apt-get -q update >"$ISPKG_APT_DIR/update.log" 2>&1; then
		tail -n 5 "$ISPKG_APT_DIR/update.log"
		BIN_STATUS=fail
		BIN_REASON="apt-get update failed for suite $1 (network or mirror problem)"
		return 1
	fi
}

bin_count() {
	_n=0
	for _f in "$BIN_DEBS"/*.deb; do
		[ -f "$_f" ] && _n=$((_n + 1))
	done
	echo "$_n"
}

# archive_download_apt <suite> <package-list>: downloads each package at
# the version built from this source. Notes the packages it could not get.
archive_download_apt() {
	archive_apt_setup "$1" || return 1
	echo "$2" | while read -r _p _pa; do
		[ -n "$_p" ] || continue
		_v=$(priv_apt apt-cache show "$_p" 2>/dev/null | apt_pick_version "$BIN_PKG" "$BIN_VER") || _v=
		if [ -z "$_v" ]; then
			echo "$_p" >>"$ISPKG_APT_DIR/missing"
			continue
		fi
		(cd "$BIN_DEBS" && priv_apt apt-get -q download "$_p=$_v") ||
			echo "$_p" >>"$ISPKG_APT_DIR/missing"
	done
	if [ -f "$ISPKG_APT_DIR/missing" ]; then
		BIN_NOTE="not downloaded from the archive: $(paste -sd ' ' "$ISPKG_APT_DIR/missing")"
	fi
	[ "$(bin_count)" -gt 0 ]
}

# archive_download_snapshot <package-list>: snapshot.debian.org fallback,
# one debsnap call per package, with a time budget because the service is
# slow.
archive_download_snapshot() {
	_t0=$(date +%s)
	_miss=
	_stage=$(mktemp -d)
	register_cleanup "$_stage"
	_i=0
	while read -r _p _pa; do
		[ -n "$_p" ] || continue
		if [ $(($(date +%s) - _t0)) -gt 900 ]; then
			_miss="$_miss $_p"
			continue
		fi
		_i=$((_i + 1))
		with_timeout 300 debsnap -d "$_stage/$_i" -a "$_pa" "$_p" "$BIN_VER" || true
		_got=
		for _f in "$_stage/$_i"/*.deb; do
			[ -f "$_f" ] || continue
			mv "$_f" "$BIN_DEBS/"
			_got=1
		done
		[ -n "$_got" ] || _miss="$_miss $_p"
	done <<EOF
$1
EOF
	[ -n "$_miss" ] && BIN_NOTE="not found on snapshot.debian.org:$_miss"
	[ "$(bin_count)" -gt 0 ]
}

# archive_fetch_logs: the builder arch's build log from the Debian
# auto-builders. getbuildlog takes regular expressions, so the version is
# escaped.
archive_fetch_logs() {
	[ -n "$BIN_LOGS" ] || return 0
	have getbuildlog || return 0
	_vre=$(printf '%s' "$BIN_VER" | sed 's/[^A-Za-z0-9_-]/\\&/g')
	(cd "$BIN_LOGS" && with_timeout 300 getbuildlog "$BIN_PKG" "$_vre" "$BIN_ARCH" >/dev/null 2>&1) || true
}

fetch_binaries_archive() {
	bin_need rmadison devscripts || return 1
	bin_need apt-get apt || return 1
	bin_need apt-cache apt || return 1
	_pkgs=$(control_binary_packages "$BIN_ARCH")
	if [ -z "$_pkgs" ]; then
		BIN_REASON="debian/control lists no binary package for $BIN_ARCH or all"
		return 1
	fi
	if ! _rm=$(with_timeout 120 rmadison -u debian "$BIN_PKG"); then
		BIN_STATUS=fail
		BIN_REASON="rmadison query for $BIN_PKG failed (network problem?)"
		return 1
	fi
	_suite=$(printf '%s\n' "$_rm" | rmadison_suites "$BIN_VER" | head -n 1)
	if [ -n "$_suite" ]; then
		echo "$BIN_PKG $BIN_VER is in suite $_suite"
		archive_download_apt "$_suite" "$_pkgs" || echo "apt download got no packages from $_suite"
	else
		echo "$BIN_PKG $BIN_VER is in no Debian suite, trying snapshot.debian.org"
	fi
	if [ "$(bin_count)" -eq 0 ]; then
		bin_need debsnap devscripts || return 1
		archive_download_snapshot "$_pkgs" || true
	fi
	if [ "$(bin_count)" -eq 0 ]; then
		BIN_REASON="$BIN_PKG $BIN_VER is not in the Debian archive or on snapshot.debian.org"
		BIN_HINT="agent: this version is probably still in NEW or not uploaded yet, so no binary was checked. Tell the user binaries=archive cannot cover it; binaries=salsa or binaries=local will once available"
		return 1
	fi
	BIN_FETCHED=$BIN_VER
	archive_fetch_logs
	return 0
}

lp_get() {
	_u=$1
	_o=$2
	shift 2
	curl -sfG --retry 3 --retry-delay 2 "$_u" "$@" -o "$_o"
}

# lp_pick_source <json>: prints "<version> <self_link>" of the first source
# publication in a getPublishedSources reply.
lp_pick_source() {
	python3 -c '
import json, sys
es = json.load(open(sys.argv[1])).get("entries") or []
if es:
    print(es[0]["source_package_version"], es[0]["self_link"])
' "$1"
}

# lp_binary_links <json> <arch>: prints the self_link of each published
# binary to download: the builder arch's, plus one of each arch-independent
# package.
lp_binary_links() {
	python3 -c '
import json, sys
want = sys.argv[2]
seen = set()
for e in json.load(open(sys.argv[1])).get("entries") or []:
    if e.get("status") not in ("Published", "Pending"):
        continue
    arch = (e.get("distro_arch_series_link") or "").rsplit("/", 1)[-1]
    key = (e.get("binary_package_name"), e.get("binary_package_version"))
    if e.get("architecture_specific"):
        if arch != want:
            continue
    elif key in seen:
        continue
    seen.add(key)
    print(e["self_link"])
' "$1" "$2"
}

# lp_all_binary_links <source-pub-link> <tmpdir>: pages through
# getPublishedBinaries (next_collection_link, at most 20 pages) and prints the
# links lp_binary_links selects.
lp_all_binary_links() {
	_next=
	_pg=0
	while [ "$_pg" -lt 20 ]; do
		_pg=$((_pg + 1))
		if [ -z "$_next" ]; then
			lp_get "$1" "$2/bins.json" --data-urlencode "ws.op=getPublishedBinaries" || return 0
		else
			curl -sf --retry 3 --retry-delay 2 "$_next" -o "$2/bins.json" || return 0
		fi
		lp_binary_links "$2/bins.json" "$BIN_ARCH"
		_next=$(python3 -c '
import json, sys
print(json.load(open(sys.argv[1])).get("next_collection_link") or "")
' "$2/bins.json")
		[ -n "$_next" ] || return 0
	done
}

# lp_file_urls <json> [suffix...]: prints "<url> <filename>" for each URL in
# a binaryFileUrls or sourceFileUrls reply whose name ends in a suffix. With
# no suffix every URL is printed. File names come from the uploader, so a
# name that is empty, holds a "/" or starts with "." is skipped with a note
# on stderr.
lp_file_urls() {
	python3 -c '
import json, sys, urllib.parse
suffixes = tuple(sys.argv[2:])
for u in json.load(open(sys.argv[1])):
    name = urllib.parse.unquote(u.rsplit("/", 1)[-1])
    if not name or "/" in name or name.startswith("."):
        print("skipped unsafe file name: %r" % name, file=sys.stderr)
        continue
    if not suffixes or name.endswith(suffixes):
        print(u, name)
' "$@"
}

# lp_builds_list <json>: prints "<log-url> <arch> <state>" for each build
# with a log in a final state.
lp_builds_list() {
	python3 -c '
import json, sys
for e in json.load(open(sys.argv[1])).get("entries") or []:
    if not e.get("build_log_url"):
        continue
    if e.get("buildstate") not in ("Successfully built", "Failed to build"):
        continue
    print(e["build_log_url"], e.get("arch_tag", "?"), e["buildstate"].replace(" ", "_"))
' "$1"
}

lp_download_files() {
	while read -r _url _name; do
		[ -n "$_url" ] || continue
		curl -sfL --retry 3 --retry-delay 2 -o "$2/$_name" "$_url" || rm -f "${2:?}/$_name"
	done <"$1"
}

# lp_fetch_logs <builds-json>: saves each final build log as
# $BIN_LOGS/<arch>.log. Launchpad serves them as raw gzip, so
# curl --compressed does not decode them; gunzip is needed. Capped at 6
# logs, 10 MB compressed and 100 MB decoded each.
lp_fetch_logs() {
	have gunzip || return 0
	_lst=$(mktemp)
	lp_builds_list "$1" >"$_lst"
	_i=0
	while IFS=' ' read -r _url _arch _state; do
		case $_arch in
		"" | *[!a-z0-9]*)
			echo "skipped build log with unsafe arch tag: $_arch"
			continue
			;;
		esac
		_i=$((_i + 1))
		[ "$_i" -gt 6 ] && break
		_log="$BIN_LOGS/$_arch.log"
		curl -sfL --retry 3 --retry-delay 2 --max-filesize 10485760 "$_url" 2>/dev/null |
			gunzip -c 2>/dev/null |
			head -c 104857600 >"$_log" || true
		[ -s "$_log" ] || rm -f "${BIN_LOGS:?}/$_arch.log"
	done <"$_lst"
	rm -f "$_lst"
}

fetch_binaries_ppa() {
	bin_need curl curl || return 1
	bin_need python3 python3 || return 1
	_pp=${1#ppa:}
	_owner=${_pp%/*}
	_pname=${_pp#*/}
	_au="$ISPKG_LP_API/~$_owner/+archive/ubuntu/$_pname"
	_tmp=$(mktemp -d)
	register_cleanup "$_tmp"
	if [ -z "$BIN_SERIES" ]; then
		BIN_REASON="the changelog Distribution is empty, so the series is unknown"
		return 1
	fi
	_pubq() {
		lp_get "$_au" "$_tmp/pub.json" \
			--data-urlencode "ws.op=getPublishedSources" \
			--data-urlencode "source_name=$BIN_PKG" \
			--data-urlencode "exact_match=true" \
			--data-urlencode "order_by_date=true" \
			--data-urlencode "distro_series=$ISPKG_LP_API/ubuntu/$BIN_SERIES" "$@"
	}
	if ! _pubq --data-urlencode "version=$BIN_VER"; then
		BIN_REASON="Launchpad API unreachable, or PPA $_owner/$_pname or series $BIN_SERIES not found"
		return 1
	fi
	_pub=$(lp_pick_source "$_tmp/pub.json")
	if [ -z "$_pub" ]; then
		_pubq --data-urlencode "status=Published" || true
		_pub=$(lp_pick_source "$_tmp/pub.json")
		if [ -z "$_pub" ]; then
			BIN_REASON="no publication of $BIN_PKG in $1 for $BIN_SERIES"
			return 1
		fi
		BIN_NOTE="version $BIN_VER is not published in $1, using the latest published one"
	fi
	BIN_FETCHED=${_pub%% *}
	_link=${_pub#* }
	echo "using $BIN_PKG $BIN_FETCHED from $1 ($BIN_SERIES)"

	lp_all_binary_links "$_link" "$_tmp" >"$_tmp/bins.list"
	if [ -s "$_tmp/bins.list" ]; then
		while read -r _bl; do
			[ -n "$_bl" ] || continue
			lp_get "$_bl" "$_tmp/files.json" --data-urlencode "ws.op=binaryFileUrls" || continue
			lp_file_urls "$_tmp/files.json" .deb >"$_tmp/files.list"
			lp_download_files "$_tmp/files.list" "$BIN_DEBS"
		done <"$_tmp/bins.list"
	fi
	if [ -n "$BIN_LOGS" ] && lp_get "$_link" "$_tmp/builds.json" --data-urlencode "ws.op=getBuilds"; then
		lp_fetch_logs "$_tmp/builds.json"
	fi
	if [ -n "$BIN_SRC" ] && lp_get "$_link" "$_tmp/src.json" --data-urlencode "ws.op=sourceFileUrls"; then
		lp_file_urls "$_tmp/src.json" >"$_tmp/src.list"
		lp_download_files "$_tmp/src.list" "$BIN_SRC"
	fi
	if [ "$(bin_count)" -eq 0 ]; then
		BIN_REASON="no .deb published in $1 for $BIN_PKG $BIN_FETCHED on $BIN_ARCH (not built yet?)"
		return 1
	fi
	return 0
}

fetch_binaries_local() {
	_ldist=${1#local}
	_ldist=${_ldist#:}
	if [ -z "$_ldist" ]; then
		_ldist=$(dpkg-parsechangelog -S Distribution 2>/dev/null) || _ldist=
	fi
	if [ -z "$_ldist" ]; then
		BIN_REASON="the changelog Distribution is empty and no local:<dist> was given"
		return 1
	fi
	if ! have sbuild; then
		BIN_STATUS=fail
		BIN_REASON="sbuild is not installed on the builder"
		BIN_NOTIFY="the builder cannot build locally for $_ldist on $BIN_ARCH. Ask the builder admin to install sbuild and create a chroot for it in the builder image"
		return 1
	fi
	_lv=${BIN_VER#*:}
	_ldsc="$(cd .. && pwd)/${BIN_PKG}_${_lv}.dsc"
	if [ -f "$_ldsc" ]; then
		echo "building $_ldsc for $_ldist"
		run_sbuild "$_ldist" "" "$_ldsc" --no-run-lintian --no-run-autopkgtest --no-run-piuparts --arch-all
	else
		echo "no .dsc for $BIN_VER in .., building from the source tree for $_ldist"
		run_sbuild "$_ldist" "" "" --no-run-lintian --no-run-autopkgtest --no-run-piuparts --arch-all --no-clean-source
	fi
	if [ -n "$SBUILD_LOG" ] && [ -n "$BIN_LOGS" ]; then
		cp "$SBUILD_LOG" "$BIN_LOGS/"
	fi
	if [ "$SBUILD_RC" -ne 0 ]; then
		BIN_STATUS=fail
		BIN_REASON="local sbuild failed (exit $SBUILD_RC)"
		if [ -n "$SBUILD_LOG" ]; then
			echo "=== sbuild log tail ==="
			tail -n 80 "$SBUILD_LOG"
		fi
		if grep -Eqs '^E: (Chroot for distribution .* not found|auto-creating chroot failed)' "$SBUILD_CONSOLE" ${SBUILD_LOG:+"$SBUILD_LOG"}; then
			BIN_NOTIFY="sbuild has no chroot for $_ldist on $BIN_ARCH and could not create one. Ask the builder admin to create it in the builder image, for example with sbuild-createchroot or mmdebstrap"
		fi
		return 1
	fi
	if [ -z "$SBUILD_CHANGES" ]; then
		BIN_REASON="sbuild finished but wrote no .changes file"
		return 1
	fi
	_lout=$(dirname "$SBUILD_CHANGES")
	for _lf in $(changes_files "$SBUILD_CHANGES"); do
		case $_lf in
		*-dbgsym_*) ;;
		*_all.deb | *_"$BIN_ARCH".deb) cp "$_lout/$_lf" "$BIN_DEBS/" ;;
		*.deb | *.ddeb | *.buildinfo) ;;
		*) [ -z "$BIN_SRC" ] || cp "$_lout/$_lf" "$BIN_SRC/" ;;
		esac
	done
	if [ -n "$BIN_SRC" ] && [ ! -f "$BIN_SRC/${BIN_PKG}_${_lv}.dsc" ]; then
		for _ld in "$_lout" ..; do
			[ -f "$_ld/${BIN_PKG}_${_lv}.dsc" ] || continue
			cp "$_ld/${BIN_PKG}_${_lv}.dsc" "$BIN_SRC/"
			for _lf in $(changes_files "$_ld/${BIN_PKG}_${_lv}.dsc"); do
				[ -f "$_ld/$_lf" ] && cp "$_ld/$_lf" "$BIN_SRC/"
			done
			break
		done
	fi
	if [ "$(bin_count)" -eq 0 ]; then
		BIN_REASON="sbuild produced no .deb for $BIN_ARCH or all"
		return 1
	fi
	BIN_FETCHED=$BIN_VER
	return 0
}

fetch_binaries() {
	_spec=$1
	BIN_DEBS=$2
	BIN_LOGS=${3:-}
	BIN_SRC=${4:-}
	BIN_STATUS=warn
	BIN_REASON=
	BIN_HINT=
	BIN_NOTIFY=
	BIN_NOTE=
	BIN_FETCHED=
	BIN_PKG=$(dpkg-parsechangelog -S Source 2>/dev/null) || BIN_PKG=
	BIN_VER=$(dpkg-parsechangelog -S Version 2>/dev/null) || BIN_VER=
	BIN_SERIES=$(dpkg-parsechangelog -S Distribution 2>/dev/null) || BIN_SERIES=
	BIN_SERIES=${BIN_SERIES%%-*}
	BIN_ARCH=$(dpkg --print-architecture 2>/dev/null) || BIN_ARCH=
	if [ -z "$BIN_PKG" ] || [ -z "$BIN_VER" ] || [ -z "$BIN_ARCH" ]; then
		BIN_STATUS=fail
		BIN_REASON="could not read the source name, version or architecture (dpkg-parsechangelog or dpkg failed)"
		return 1
	fi
	mkdir -p "$BIN_DEBS"
	[ -z "$BIN_LOGS" ] || mkdir -p "$BIN_LOGS"
	[ -z "$BIN_SRC" ] || mkdir -p "$BIN_SRC"
	case $_spec in
	ppa:*) fetch_binaries_ppa "$_spec" ;;
	archive) fetch_binaries_archive ;;
	salsa) fetch_binaries_salsa ;;
	local | local:*) fetch_binaries_local "$_spec" ;;
	*)
		BIN_STATUS=fail
		BIN_REASON="unsupported binaries value: $_spec"
		return 1
		;;
	esac
}

# Fetches the .deb files and sbuild log that Salsa CI built for the commit
# at HEAD of the source tree. Salsa serves job artifacts anonymously but
# job logs (the trace endpoint) need a login, even on public projects.
ISPKG_SALSA_API=https://salsa.debian.org/api/v4

# salsa_project_from_url <url>: prints the Salsa project path (group/project,
# nested groups allowed) for a git URL on salsa.debian.org, or returns 1.
# Anything after the first word (Vcs-Git adds " -b <branch>") is ignored.
salsa_project_from_url() {
	_u=${1%% *}
	case $_u in
	https://salsa.debian.org/* | http://salsa.debian.org/*) _p=${_u#*://salsa.debian.org/} ;;
	ssh://git@salsa.debian.org/* | ssh://salsa.debian.org/*)
		_p=${_u#ssh://}
		_p=${_p#git@}
		_p=${_p#salsa.debian.org/}
		;;
	git@salsa.debian.org:*) _p=${_u#git@salsa.debian.org:} ;;
	*) return 1 ;;
	esac
	_p=${_p%/}
	_p=${_p%.git}
	case $_p in
	*[!A-Za-z0-9_./-]* | *..* | /* | "") return 1 ;;
	*/*) ;;
	*) return 1 ;;
	esac
	printf '%s\n' "$_p"
}

# salsa_project_candidates [control]: the Salsa projects to ask for a
# pipeline, one per line: the origin remote's project first (often a personal
# fork), then the Vcs-Git project when it is a different one.
salsa_project_candidates() {
	_o=$(git config --get remote.origin.url 2>/dev/null) || _o=
	_op=$(salsa_project_from_url "$_o") || _op=
	_v=$(sed -n 's/^[Vv][Cc][Ss]-[Gg][Ii][Tt]:[ \t]*//p' "${1:-debian/control}" 2>/dev/null | head -n 1) || _v=
	_vp=$(salsa_project_from_url "$_v") || _vp=
	[ -z "$_op" ] || echo "$_op"
	[ -z "$_vp" ] || [ "$_vp" = "$_op" ] || echo "$_vp"
	return 0
}

# salsa_classify <status> <failure_reason>: prints success, timeout, failed,
# pending or stopped.
salsa_classify() {
	case $1 in
	success) echo success ;;
	failed)
		case $2 in
		job_execution_timeout | stuck_or_timeout_failure) echo timeout ;;
		*) echo failed ;;
		esac
		;;
	created | pending | running | preparing | waiting_for_resource | scheduled) echo pending ;;
	*) echo stopped ;;
	esac
}

# salsa_pick_job <jobs-json> <name>: prints "<id> <status> <reason> <web_url>"
# for the newest job with that name ("none" stands for an empty reason).
salsa_pick_job() {
	python3 -c '
import json, sys
jobs = [j for j in json.load(open(sys.argv[1])) if j.get("name") == sys.argv[2]]
if jobs:
    j = max(jobs, key=lambda j: j["id"])
    print(j["id"], j["status"], j.get("failure_reason") or "none", j.get("web_url") or "")
' "$1" "$2"
}

salsa_job_names() {
	python3 -c '
import json, sys
print(" ".join(sorted({j["name"] for j in json.load(open(sys.argv[1]))})))
' "$1"
}

salsa_jobs_report() {
	python3 -c '
import json, sys
for j in sorted(json.load(open(sys.argv[1])), key=lambda j: j["id"]):
    d = j.get("duration")
    print("%s | %s | %s | %ss | %s" % (j["name"], j["status"], j.get("failure_reason") or "-", int(d) if d else 0, j.get("web_url") or "-"))
' "$1"
}

# salsa_jobs_names_where <jobs-json> failed|pending: names of the jobs that
# failed (allow_failure jobs excluded) or have not finished.
salsa_jobs_names_where() {
	python3 -c '
import json, sys
pending = {"created", "pending", "running", "preparing", "waiting_for_resource", "scheduled"}
out = []
for j in json.load(open(sys.argv[1])):
    if sys.argv[2] == "failed" and j["status"] == "failed" and not j.get("allow_failure"):
        out.append(j["name"])
    elif sys.argv[2] == "pending" and j["status"] in pending:
        out.append(j["name"])
print(" ".join(out))
' "$1" "$2"
}

# salsa_extract <zip> <debs-dir> <logs-dir-or-empty> <arch>: extracts only
# debian/output/*.deb (builder arch and all, no dbgsym) and the largest
# debian/output/*.build. The member's base name is used and must be a plain
# file name, because the archive comes from the package's own CI.
salsa_extract() {
	python3 -I -c '
import os, shutil, sys, zipfile
zpath, debs, logs, arch = sys.argv[1:5]
LIMIT = 1 << 30
def safe(name):
    return bool(name) and "/" not in name and "\\" not in name and not name.startswith(".")
with zipfile.ZipFile(zpath) as z:
    best = None
    for m in z.infolist():
        if m.is_dir() or not m.filename.startswith("debian/output/"):
            continue
        name = m.filename[len("debian/output/"):]
        if not safe(name):
            if name:
                print("skipped unsafe archive member: %r" % m.filename, file=sys.stderr)
            continue
        if m.file_size > LIMIT:
            print("skipped oversized archive member: %r" % name, file=sys.stderr)
            continue
        if name.endswith(".deb") and "-dbgsym_" not in name and (name.endswith("_all.deb") or name.endswith("_" + arch + ".deb")):
            with z.open(m) as src, open(os.path.join(debs, name), "wb") as dst:
                shutil.copyfileobj(src, dst)
            print(name)
        elif name.endswith(".build") and logs and (best is None or m.file_size > best.file_size):
            best = m
    if best is not None:
        name = best.filename[len("debian/output/"):]
        with z.open(best) as src, open(os.path.join(logs, name), "wb") as dst:
            shutil.copyfileobj(src, dst)
        print(name)
' "$@"
}

salsa_get() {
	_enc=$(printf '%s' "$1" | sed 's|/|%2F|g')
	curl -sf --retry 3 --retry-delay 2 "$ISPKG_SALSA_API/projects/$_enc/$2" -o "$3"
}

fetch_binaries_salsa() {
	bin_need curl curl || return 1
	bin_need python3 python3 || return 1
	bin_need git git || return 1
	_t0=$(date +%s)
	_cands=$(salsa_project_candidates)
	if [ -z "$_cands" ]; then
		BIN_REASON="the source tree is not on salsa.debian.org (neither the origin remote nor Vcs-Git points there)"
		return 1
	fi
	if ! _sha=$(git rev-parse HEAD 2>/dev/null); then
		BIN_REASON="the source tree is not a git checkout, so the Salsa pipeline for the reviewed commit cannot be found"
		return 1
	fi
	_short=$(printf '%s' "$_sha" | cut -c1-10)
	_tmp=$(mktemp -d)
	register_cleanup "$_tmp"
	_state=$(dirname "$BIN_DEBS")
	rm -f "${_state:?}/salsa-jobs.json" "${_state:?}/salsa-pipeline"
	_first=
	_pl=
	_reached=
	for _proj in $_cands; do
		[ -n "$_first" ] || _first=$_proj
		salsa_get "$_proj" "pipelines?per_page=20&sha=$_sha" "$_tmp/pipelines.json" || continue
		_reached=1
		_pl=$(python3 -c '
import json, sys
p = json.load(open(sys.argv[1]))
if p:
    print(p[0]["id"], p[0].get("web_url") or "")
' "$_tmp/pipelines.json") || _pl=
		[ -z "$_pl" ] || break
	done
	if [ -z "$_reached" ]; then
		BIN_STATUS=fail
		BIN_REASON="Salsa API unreachable, or no project of $(echo $_cands | sed 's/ / and /g') is public"
		return 1
	fi
	if [ -z "$_pl" ]; then
		BIN_REASON="no Salsa CI pipeline ran for $_short in $(echo $_cands | sed 's/ / or /g')"
		BIN_HINT="agent: Salsa CI has not built this commit, so no binary was checked. Suggest binaries=local once it is available, or push the commit to Salsa and run review again"
		return 1
	fi
	[ "$_proj" = "$_first" ] || BIN_NOTE="the Salsa pipeline came from $_proj, not from the origin project $_first"
	_pid=${_pl%% *}
	_purl=${_pl#* }
	echo "using Salsa pipeline $_pid for $_short in $_proj ($_purl)"
	echo "$_pl" >"$_state/salsa-pipeline"
	_wait=${ISPKG_SALSA_WAIT:-900}
	_poll=${ISPKG_SALSA_POLL:-30}
	while :; do
		if ! salsa_get "$_proj" "pipelines/$_pid/jobs?per_page=100" "$_state/salsa-jobs.json"; then
			BIN_STATUS=fail
			BIN_REASON="could not list the jobs of Salsa pipeline $_pid"
			return 1
		fi
		_job=$(salsa_pick_job "$_state/salsa-jobs.json" build)
		if [ -z "$_job" ]; then
			BIN_REASON="Salsa pipeline $_pid has no job named build (jobs: $(salsa_job_names "$_state/salsa-jobs.json"))"
			return 1
		fi
		set -- $_job
		_jid=$1
		_jstatus=$2
		_jreason=$3
		_jurl=${4:-}
		_class=$(salsa_classify "$_jstatus" "$_jreason")
		[ "$_class" = pending ] || break
		if [ $(($(date +%s) - _t0)) -ge "$_wait" ]; then
			BIN_REASON="the Salsa build job is still $_jstatus after ${_wait}s"
			BIN_HINT="agent: the Salsa build is still running; call review again with binaries=salsa after it finishes ($_purl)"
			return 1
		fi
		echo "Salsa build job $_jid is $_jstatus, waiting"
		sleep "$_poll"
	done
	case $_class in
	timeout)
		BIN_REASON="Salsa CI timed out building this commit, so the package is likely too large for Salsa runners"
		BIN_NOTIFY="Salsa CI timed out building $_proj at $_short ($_jurl). The package is probably too large for Salsa runners; review cannot check its binaries from Salsa."
		return 1
		;;
	failed)
		BIN_REASON="Salsa CI build failed ($_jreason)"
		BIN_HINT="agent: the build job log is at $_jurl and needs a Salsa login, so give that URL to the user"
		return 1
		;;
	stopped)
		BIN_REASON="the Salsa CI build job is $_jstatus"
		return 1
		;;
	esac
	_code=$(curl -sL --retry 3 --retry-delay 2 --max-filesize 2147483648 -o "$_tmp/artifacts.zip" -w '%{http_code}' \
		"$ISPKG_SALSA_API/projects/$(printf '%s' "$_proj" | sed 's|/|%2F|g')/jobs/$_jid/artifacts") || _code=000
	case $_code in
	200) ;;
	404)
		BIN_REASON="Salsa CI artifacts for job $_jid expired (Salsa keeps them 30 days)"
		return 1
		;;
	*)
		BIN_STATUS=fail
		BIN_REASON="downloading the artifacts of Salsa job $_jid failed (HTTP $_code)"
		return 1
		;;
	esac
	if ! salsa_extract "$_tmp/artifacts.zip" "$BIN_DEBS" "$BIN_LOGS" "$BIN_ARCH" >"$_tmp/extracted.txt"; then
		BIN_STATUS=fail
		BIN_REASON="could not read the artifacts zip of Salsa job $_jid"
		return 1
	fi
	salsa_get "$_proj" "pipelines/$_pid/jobs?per_page=100" "$_state/salsa-jobs.json" || true
	if [ "$(bin_count)" -eq 0 ]; then
		BIN_REASON="the Salsa build job $_jid produced no .deb for $BIN_ARCH or all"
		return 1
	fi
	BIN_FETCHED=$BIN_VER
	return 0
}

# shellcheck disable=SC2034  # read by build_warnings.sh and build-binary.sh
ISPKG_BUILD_WARNINGS_HINT="agent: undefined custom substvars (S) need a look at debian/rules. Undefined relationship substvars such as misc:Depends are harmless and listed apart. Useless shlibdeps can be fixed with -Wl,--as-needed. Plugin-symbol refs are usually expected on plugin architectures. A CMake warning that something was not found matters when it silently disables a feature: check whether the missing package exists in Debian before reporting it"

# sbuild_dist_args <distribution> <arch>: prints the sbuild arguments, one
# per line, that select the distribution. UNRELEASED builds for unstable.
# experimental, rc-buggy and <suite>-backports have no chroot of their own:
# they build in the base suite's chroot (unstable, or <suite>) with the suite
# added as an extra repository. Any other name is passed through and left to
# the builder's chroots.
sbuild_dist_args() {
	_sdist=${1%% *}
	_sarch=$2
	_repo="deb http://deb.debian.org/debian $_sdist main"
	case $_sdist in
	UNRELEASED)
		printf '%s\n' -d unstable
		;;
	experimental | rc-buggy)
		printf '%s\n' -d "$_sdist" -c "unstable-$_sarch" "--extra-repository=$_repo" --build-dep-resolver=aspcud
		;;
	*-backports)
		printf '%s\n' -d "$_sdist" -c "${_sdist%-backports}-$_sarch" "--extra-repository=$_repo" --build-dep-resolver=aspcud
		;;
	*)
		printf '%s\n' -d "$_sdist"
		;;
	esac
}

# run_sbuild <distribution> <arch-or-empty> <dsc-or-empty> [sbuild args...]
# builds from the .dsc, or from the source tree when no .dsc is given. sbuild
# runs in the .dsc's directory, because it names the build log after the .dsc
# argument and fails on a path with directories. The caller's extra args
# are passed through. The console
# goes to a scratch file and only the last $SBUILD_TAIL lines (default 250)
# are printed, because the exec link buffers everything in memory. Sets
# SBUILD_RC, SBUILD_CONSOLE, and, from the files the build wrote, SBUILD_LOG
# (the newest .build log) and SBUILD_CHANGES (the .changes next to it).
run_sbuild() {
	_rdist=$1
	_rarch=$2
	_rdsc=$3
	shift 3
	_rwd=.
	[ -z "$_rdsc" ] || _rwd=$(dirname "$_rdsc")
	[ -d "$_rwd/../build-area" ] || mkdir -p "$_rwd/../build-area"
	_rlist=$(mktemp "${TMPDIR:-/tmp}/sbuild-args.XXXXXX")
	sbuild_dist_args "$_rdist" "${_rarch:-$(dpkg --print-architecture)}" >"$_rlist"
	set -- sbuild "$@"
	[ -z "$_rarch" ] || set -- "$@" --arch "$_rarch"
	while IFS= read -r _rl; do
		set -- "$@" "$_rl"
	done <"$_rlist"
	rm -f "$_rlist"
	[ -z "$_rdsc" ] || set -- "$@" "$(basename "$_rdsc")"
	SBUILD_CONSOLE=$(mktemp "${TMPDIR:-/tmp}/sbuild-console.XXXXXX")
	register_cleanup "$SBUILD_CONSOLE"
	_rmark=$(mktemp "${TMPDIR:-/tmp}/sbuild-mark.XXXXXX")
	SBUILD_RC=0
	# The unshare backend creates its session directory under TMPDIR and then
	# enters it as an unprivileged user, so a private (mode 0700) TMPDIR such
	# as the review lanes use makes it fail with "Error creating chroot session".
	(cd "$_rwd" && unset TMPDIR && "$@") >"$SBUILD_CONSOLE" 2>&1 || SBUILD_RC=$?
	echo "=== sbuild console tail (exit $SBUILD_RC; full log kept on builder) ==="
	tail -n "${SBUILD_TAIL:-250}" "$SBUILD_CONSOLE"
	SBUILD_LOG=
	SBUILD_CHANGES=
	# sbuild leaves a <pkg>_<ver>_<arch>.build symlink next to the timestamped
	# log, so taking exactly one file keeps the warning totals single-counted.
	for _rd in "$_rwd/../build-area" "$_rwd/.." "$_rwd"; do
		# shellcheck disable=SC2012  # ls -t for newest-by-mtime; artifact names are tame
		_rlog=$(find "$_rd" -maxdepth 1 -type f -name '*.build' -newer "$_rmark" 2>/dev/null | xargs -r ls -1t 2>/dev/null | head -n 1)
		if [ -n "$_rlog" ]; then
			SBUILD_LOG=$_rlog
			# shellcheck disable=SC2012
			SBUILD_CHANGES=$(find "$_rd" -maxdepth 1 -name '*.changes' -newer "$_rmark" 2>/dev/null | xargs -r ls -1t 2>/dev/null | head -n 1)
			break
		fi
	done
	rm -f "$_rmark"
	return 0
}

changes_files() {
	awk '/^Files:/{f=1;next} f&&/^ /{print $NF;next} f{f=0}' "$1"
}
