# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_autopkgtest_present() {
	if [ -f debian/tests/control ]; then
		cat debian/tests/control
		lines=$(wc -l <debian/tests/control)
		status ok
		summary "debian/tests/control exists ($lines lines)"
		hint "agent: read debian/tests/control and the scripts under debian/tests/ and check the tests exercise real functionality and are wired correctly (Tests:, Test-Command:, Depends:, Restrictions:). autopkgtest splits Tests/Restrictions/Features on commas and/or whitespace, so trailing commas are fine; do not judge it by Policy's old copy of the spec"
		return 0
	fi
	autodep8=$(grep -iE '^Testsuite:.*autopkgtest-pkg-' debian/control 2>/dev/null || true)
	if [ -n "$autodep8" ]; then
		echo "$autodep8"
		status ok
		summary "no debian/tests/control, but autodep8 generates tests ($autodep8)"
		return 0
	fi
	status warn
	summary "no autopkgtest (no debian/tests/control, no autodep8 Testsuite). It is recommended, not required by Policy, so minor"
	hint "agent: report as minor at most; propose an autodep8 Testsuite if one fits the package type, else a minimal debian/tests/control exercising its main entry points"
}
