# policy.sh: prints one Debian reference document as a block.
# Tool args: <doc>
# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see lookup.go)
doc=$1
dp=/usr/share/doc/debian-policy
case $doc in
policy) pkg=debian-policy file=$dp/policy.txt ;;
upgrading-checklist) pkg=debian-policy file=$dp/upgrading-checklist.txt ;;
copyright-format) pkg=debian-policy file=$dp/copyright-format-1.0.txt ;;
fhs) pkg=debian-policy file=$dp/fhs/fhs-3.0.txt ;;
perl-policy) pkg=debian-policy file=$dp/perl-policy.txt ;;
menu-policy) pkg=debian-policy file=$dp/menu-policy.txt ;;
debconf-spec) pkg=debian-policy file=$dp/debconf_specification.txt ;;
autopkgtest) pkg=autopkgtest file=/usr/share/doc/autopkgtest/README.package-tests.rst ;;
*)
	emit_error "unknown document $doc"
	exit 1
	;;
esac
lk_require_doc doc "$pkg" "$file.gz" "$file"
_RESULT=ok
