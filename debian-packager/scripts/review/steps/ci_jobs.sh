# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
step_ci_jobs() {
	if [ "$binaries" != salsa ]; then
		status skipped
		summary "only binaries=salsa has CI jobs to report"
		return 0
	fi
	_jobs="$ISPKG_PAR_ROOT/binaries/salsa-jobs.json"
	if [ ! -s "$_jobs" ]; then
		status skipped
		summary "no Salsa pipeline was found, see binaries_fetch"
		return 0
	fi
	_pl=$(cat "$ISPKG_PAR_ROOT/binaries/salsa-pipeline" 2>/dev/null) || _pl=
	echo "pipeline: ${_pl:-unknown}"
	echo "name | status | failure_reason | duration | url"
	salsa_jobs_report "$_jobs"
	_failed=$(salsa_jobs_names_where "$_jobs" failed)
	_pending=$(salsa_jobs_names_where "$_jobs" pending)
	if [ -n "$_failed" ]; then
		status warn
		summary "Salsa CI jobs failed: $_failed${_pending:+ (still running: $_pending)}"
		hint "agent: Salsa CI already ran these checks on the built binaries. A failed lintian, piuparts, autopkgtest or blhc job is a review finding. Job logs need a Salsa login, so give the user the job web_url from the report"
		return 0
	fi
	status ok
	summary "no failed Salsa CI jobs${_pending:+ (still running: $_pending)}"
	[ -z "$_pending" ] || hint "agent: some CI jobs were still running when this report was made ($_pending). Their results are not in it"
}
