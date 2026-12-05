# common.sh: cache and block helpers shared by the reference lookup tools
# (policy_lookup, debhelper_at_compat, package_info). Prepended after the prelude.
# Output blocks the Go side parses from stdout:
#   ISPKG_BLOCK_BEGIN: <key>
#   ISPKG_BLOCK_SOURCE: <where the text came from>   (optional)
#   ...body...
#   ISPKG_BLOCK_END
# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see lookup.go)

lk_root() { printf '%s\n' "${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/debian-packager"; }

# lk_stale <file> <minutes>: true when the file is missing or older.
lk_stale() {
	[ -f "$1" ] || return 0
	[ -z "$(find "$1" -mmin "-$2" 2>/dev/null)" ]
}

block_begin() {
	printf 'ISPKG_BLOCK_BEGIN: %s\n' "$1"
	[ -z "${2:-}" ] || printf 'ISPKG_BLOCK_SOURCE: %s\n' "$2"
}
block_end() { printf '\nISPKG_BLOCK_END\n'; }

lk_cat() {
	case $1 in
	*.gz) gzip -dc "$1" ;;
	*) cat "$1" ;;
	esac
}

# lk_apt_setup <name> <max-age-minutes> <suites> <components>: a private apt
# configuration kept in the cache, refreshed when older than the max age.
# Sets ISPKG_APT_DIR for priv_apt, or LK_REASON on failure.
lk_apt_setup() {
	_kr=/usr/share/keyrings/debian-archive-keyring.pgp
	[ -f "$_kr" ] || _kr=/usr/share/keyrings/debian-archive-keyring.gpg
	if [ ! -f "$_kr" ]; then
		LK_REASON="no Debian archive keyring on the builder"
		return 1
	fi
	ISPKG_APT_DIR=$(lk_root)/apt-$1
	if ! mkdir -p "$ISPKG_APT_DIR/lists/partial" "$ISPKG_APT_DIR/cache/archives/partial"; then
		LK_REASON="cannot create $ISPKG_APT_DIR"
		return 1
	fi
	: >"$ISPKG_APT_DIR/sources.list"
	for _s in $3; do
		echo "deb [signed-by=$_kr] $ISPKG_DEBIAN_MIRROR $_s $4" >>"$ISPKG_APT_DIR/sources.list"
	done
	lk_stale "$ISPKG_APT_DIR/updated" "$2" || return 0
	if priv_apt apt-get -q update >"$ISPKG_APT_DIR/update.log" 2>&1; then
		touch "$ISPKG_APT_DIR/updated"
		return 0
	fi
	LK_REASON="apt-get update failed, network or mirror problem: $(tail -n 2 "$ISPKG_APT_DIR/update.log" | tr '\n' ' ')"
	return 1
}

# lk_download <package> <version>: extracts that exact version into the cache.
# Sets LK_REASON on failure.
lk_download() {
	_dir=$(lk_root)/docs
	_tmp=$(mktemp -d "$_dir/tmp.XXXXXX")
	if ! (cd "$_tmp" && priv_apt apt-get -q download "$1=$2" >dl.log 2>&1); then
		LK_REASON="apt-get download failed: $(tail -n 2 "$_tmp/dl.log" | tr '\n' ' ')"
		rm -rf "$_tmp"
		return 1
	fi
	mkdir "$_tmp/x"
	if ! dpkg-deb -x "$_tmp"/*.deb "$_tmp/x"; then
		LK_REASON="dpkg-deb could not extract $1 $2"
		rm -rf "$_tmp"
		return 1
	fi
	rm -rf "$_dir/$1_$2"
	mv "$_tmp/x" "$_dir/$1_$2"
	rm -rf "$_tmp"
}

# lk_fetch_pkg <package>: extracts the package into the cache. An installed
# package is fetched at exactly its installed version, so the text matches
# what the builder runs; when the archive no longer has that version, or the
# package is not installed, the newest unstable version is used. The archive
# is checked for a newer version at most once a day. Sets LK_ROOT and LK_VER,
# or LK_REASON on failure.
lk_fetch_pkg() {
	_dir=$(lk_root)/docs
	if ! mkdir -p "$_dir"; then
		LK_REASON="cannot create $_dir"
		return 1
	fi
	_inst=$(dpkg-query -W -f='${db:Status-Abbrev} ${Version}\n' "$1" 2>/dev/null | awk '$1 == "ii" {print $2; exit}')
	if [ -n "$_inst" ] && [ -d "$_dir/$1_$_inst" ]; then
		LK_ROOT=$_dir/$1_$_inst
		LK_VER=$_inst
		return 0
	fi
	_cur=$_dir/$1.current
	_have=$(cat "$_cur" 2>/dev/null || true)
	if [ -z "$_inst" ] && [ -n "$_have" ] && [ -d "$_dir/$1_$_have" ] && ! lk_stale "$_cur" 1440; then
		LK_ROOT=$_dir/$1_$_have
		LK_VER=$_have
		return 0
	fi
	if ! lk_apt_setup docs 1440 unstable main; then
		if [ -n "$_have" ] && [ -d "$_dir/$1_$_have" ]; then
			emit_warning "could not check the archive for a newer $1 ($LK_REASON); using cached $_have"
			LK_ROOT=$_dir/$1_$_have
			LK_VER=$_have
			return 0
		fi
		return 1
	fi
	if [ -n "$_inst" ] && lk_download "$1" "$_inst"; then
		LK_ROOT=$_dir/$1_$_inst
		LK_VER=$_inst
		return 0
	fi
	_new=$(priv_apt apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/{print $2; exit}')
	if [ -z "$_new" ] || [ "$_new" = "(none)" ]; then
		LK_REASON="package $1 not found in unstable main"
		return 1
	fi
	if [ ! -d "$_dir/$1_$_new" ]; then
		lk_download "$1" "$_new" || return 1
		for _o in "$_dir/$1"_*; do
			[ "$_o" = "$_dir/$1_$_new" ] || [ "$_o" = "$_dir/$1_$_inst" ] || rm -rf "$_o"
		done
	fi
	echo "$_new" >"$_cur"
	if [ -n "$_inst" ]; then
		emit_warning "the text is from $1 $_new, the builder runs $1 $_inst, which the Debian archive no longer has"
	fi
	LK_ROOT=$_dir/$1_$_new
	LK_VER=$_new
}

# lk_find_doc <package> <path>...: the first path present on the builder, else
# the same path inside the fetched package. Sets LK_FILE, LK_SOURCE and LK_VER.
# Returns 2 when the package could not be fetched, 1 when it lacks the file.
lk_find_doc() {
	_pkg=$1
	shift
	LK_FILE=
	LK_SOURCE=
	LK_VER=
	LK_REASON=
	for _p in "$@"; do
		if [ -f "$_p" ]; then
			LK_FILE=$_p
			LK_VER=$(dpkg-query -W -f='${Version}' "$_pkg" 2>/dev/null || true)
			LK_SOURCE="installed $_pkg ${LK_VER:-unknown version}"
			return 0
		fi
	done
	lk_fetch_pkg "$_pkg" || return 2
	for _p in "$@"; do
		if [ -f "$LK_ROOT$_p" ]; then
			LK_FILE=$LK_ROOT$_p
			LK_SOURCE="fetched $_pkg $LK_VER"
			return 0
		fi
	done
	LK_REASON="$_pkg $LK_VER has no $1"
	return 1
}

# lk_emit_doc <key> <package> <path>...: prints the document as a block.
# Emits the fetch error itself; the caller decides what a missing file means.
lk_emit_doc() {
	_bk=$1
	shift
	_rc=0
	lk_find_doc "$@" || _rc=$?
	if [ "$_rc" -eq 2 ]; then
		emit_error "could not fetch $1 from the Debian archive: $LK_REASON"
		return 2
	fi
	[ "$_rc" -eq 0 ] || return 1
	block_begin "$_bk" "$LK_SOURCE"
	lk_cat "$LK_FILE"
	block_end
}

# lk_require_doc <key> <package> <path>...: like lk_emit_doc but exits on failure.
lk_require_doc() {
	_rc=0
	lk_emit_doc "$@" || _rc=$?
	[ "$_rc" -ne 1 ] || emit_error "$LK_REASON"
	[ "$_rc" -eq 0 ] || exit 1
}
