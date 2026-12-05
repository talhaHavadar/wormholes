# pkginfo.sh: prints archive, madison and NEW queue data for package names.
# Tool args: <name>...
# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see lookup.go)
apt_ok=1
if ! lk_apt_setup archive 360 "unstable experimental" "main contrib non-free non-free-firmware"; then
	emit_warning "package lists unavailable: $LK_REASON"
	apt_ok=0
fi

if [ "$apt_ok" -eq 1 ]; then
	block_begin apt "apt lists for unstable and experimental, refreshed $(date -u -r "$ISPKG_APT_DIR/updated" +%Y-%m-%dT%H:%MZ)"
	block_end
	mad=$(priv_apt apt-cache madison "$@" 2>/dev/null || true)
	found=" "
	for s in unstable experimental; do
		specs=$(printf '%s\n' "$mad" | awk -F'|' -v s="$s" -v names=" $* " '{
			a = $1; gsub(/ /, "", a)
			if (index(names, " " a " ") == 0 || (a in seen)) next
			split($3, f, " "); split(f[2], d, "/")
			if (d[1] != s) next
			seen[a] = 1; v = $2; gsub(/ /, "", v); print a "=" v
		}')
		[ -n "$specs" ] || continue
		for sp in $specs; do found="$found${sp%%=*} "; done
		block_begin "show:$s"
		# shellcheck disable=SC2086  # specs are validated name=version words
		priv_apt apt-cache show $specs 2>/dev/null || true
		block_end
	done
	for n in "$@"; do
		case $found in *" $n "*) continue ;; esac
		block_begin "virtual:$n"
		priv_apt apt-cache showpkg "$n" 2>/dev/null || true
		block_end
	done
fi

if have rmadison; then
	block_begin madison "rmadison -u debian"
	with_timeout 90 rmadison -u debian "$@" 2>/dev/null || emit_warning "rmadison failed or timed out"
	block_end
else
	emit_warning "rmadison is not installed on the builder, so the archive rows are missing"
fi

nf=$(lk_root)/new.822
if lk_stale "$nf" 60; then
	mkdir -p "$(lk_root)"
	if have curl && curl -fsSL --max-time 30 -o "$nf.part" https://ftp-master.debian.org/new.822; then
		mv "$nf.part" "$nf"
	else
		rm -f "$nf.part"
		if [ -f "$nf" ]; then
			emit_warning "could not fetch the NEW queue list, using a cached copy"
		else
			emit_warning "could not fetch the NEW queue list from ftp-master.debian.org"
		fi
	fi
fi
if [ -f "$nf" ]; then
	block_begin new "https://ftp-master.debian.org/new.822, fetched $(date -u -r "$nf" +%Y-%m-%dT%H:%MZ)"
	cat "$nf"
	block_end
fi
_RESULT=ok
