# compat.sh: prints the debhelper compat checklist, the optional man page of one
# command and the compat levels dh_assistant reports, as blocks.
# Tool args: <level> [command]
# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see lookup.go)
level=$1
cmd=${2:-}
m7=/usr/share/man/man7
lk_require_doc checklist debhelper "$m7/debhelper-compat-upgrade-checklist.7.gz" "$m7/debhelper-compat-upgrade-checklist.7"
block_begin version
echo "$LK_VER"
block_end
if [ "$level" -lt 8 ]; then
	lk_emit_doc obsolete debhelper "$m7/debhelper-obsolete-compat.7.gz" "$m7/debhelper-obsolete-compat.7" || true
fi
if [ -n "$cmd" ]; then
	lk_emit_doc command debhelper "/usr/share/man/man1/$cmd.1.gz" "/usr/share/man/man1/$cmd.1" || true
fi
if have dh_assistant; then
	block_begin levels "dh_assistant supported-compat-levels on the builder"
	dh_assistant supported-compat-levels 2>/dev/null || true
	block_end
fi
_RESULT=ok
