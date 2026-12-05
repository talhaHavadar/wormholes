package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func absPath(t *testing.T, p string) string {
	t.Helper()
	a, err := filepath.Abs(p)
	if err != nil {
		t.Fatal(err)
	}
	return a
}

func TestSalsaProjectFromURL(t *testing.T) {
	cases := []struct{ in, want string }{
		{"https://salsa.debian.org/rocm-team/rocr-runtime.git", "rocm-team/rocr-runtime"},
		{"https://salsa.debian.org/rocm-team/rocr-runtime", "rocm-team/rocr-runtime"},
		{"git@salsa.debian.org:rocm-team/rocr-runtime.git", "rocm-team/rocr-runtime"},
		{"ssh://git@salsa.debian.org/rocm-team/rocr-runtime.git", "rocm-team/rocr-runtime"},
		{"https://salsa.debian.org/a/b/c/pkg.git", "a/b/c/pkg"},
		{"git@salsa.debian.org:a/b/pkg", "a/b/pkg"},
		{"https://salsa.debian.org/rocm-team/rocr-runtime.git -b debian/experimental", "rocm-team/rocr-runtime"},
		{"https://github.com/x/y.git", ""},
		{"https://salsa.debian.org.evil.example/x/y.git", ""},
		{"https://salsa.debian.org/onlyone", ""},
		{"https://salsa.debian.org/a/../b", ""},
		{"https://salsa.debian.org/a/b;id", ""},
		{"/home/me/pkg", ""},
	}
	dir := t.TempDir()
	for _, c := range cases {
		out, _ := runShell(t, dir, "salsa_project_from_url '"+c.in+"' || true")
		if got := strings.TrimSpace(out); got != c.want {
			t.Errorf("salsa_project_from_url %q = %q, want %q", c.in, got, c.want)
		}
	}
}

func TestSalsaProjectCandidates(t *testing.T) {
	const control = "Source: demo\nVcs-Git: https://salsa.debian.org/grp/sub/demo.git -b debian/experimental\n\nPackage: demo\n"
	cases := []struct {
		name, control, origin, want string
	}{
		{"fork origin then team Vcs-Git", control, "git@salsa.debian.org:me/demo.git", "me/demo grp/sub/demo"},
		{"same project twice", control, "https://salsa.debian.org/grp/sub/demo", "grp/sub/demo"},
		{"only Vcs-Git", control, "", "grp/sub/demo"},
		{"non-salsa origin", control, "https://github.com/x/y.git", "grp/sub/demo"},
		{"only origin", "Source: demo\n", "git@salsa.debian.org:me/demo.git", "me/demo"},
		{"neither", "Source: demo\nVcs-Git: https://github.com/x/y.git\n", "https://github.com/x/y.git", ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			writeFiles(t, dir, map[string]string{"debian/control": c.control})
			script := "git init -q .\n"
			if c.origin != "" {
				script += "git remote add origin '" + c.origin + "'\n"
			}
			out, code := runShell(t, dir, script+"salsa_project_candidates | paste -sd' ' -")
			if code != 0 {
				t.Fatalf("exit %d: %s", code, out)
			}
			if got := strings.TrimSpace(out); got != c.want {
				t.Errorf("candidates = %q, want %q", got, c.want)
			}
		})
	}
}

func TestSalsaClassify(t *testing.T) {
	cases := []struct{ status, reason, want string }{
		{"success", "none", "success"},
		{"failed", "script_failure", "failed"},
		{"failed", "job_execution_timeout", "timeout"},
		{"failed", "stuck_or_timeout_failure", "timeout"},
		{"running", "none", "pending"},
		{"pending", "none", "pending"},
		{"created", "none", "pending"},
		{"waiting_for_resource", "none", "pending"},
		{"canceled", "none", "stopped"},
		{"skipped", "none", "stopped"},
		{"manual", "none", "stopped"},
	}
	dir := t.TempDir()
	for _, c := range cases {
		out, _ := runShell(t, dir, "salsa_classify "+c.status+" "+c.reason)
		if got := strings.TrimSpace(out); got != c.want {
			t.Errorf("salsa_classify %s %s = %q, want %q", c.status, c.reason, got, c.want)
		}
	}
}

func editJobs(t *testing.T, src, dst, status, reason string) {
	t.Helper()
	b, err := os.ReadFile(src)
	if err != nil {
		t.Fatal(err)
	}
	var jobs []map[string]any
	if err := json.Unmarshal(b, &jobs); err != nil {
		t.Fatal(err)
	}
	for _, j := range jobs {
		if j["name"] == "build" {
			j["status"] = status
			if reason == "" {
				j["failure_reason"] = nil
			} else {
				j["failure_reason"] = reason
			}
		}
	}
	out, _ := json.Marshal(jobs)
	if err := os.WriteFile(dst, out, 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestSalsaPickJobAndClassify(t *testing.T) {
	dir := t.TempDir()
	ok := absPath(t, "testdata/salsa/jobs-success.json")
	failed := absPath(t, "testdata/salsa/jobs-failed.json")
	timeout := filepath.Join(dir, "timeout.json")
	running := filepath.Join(dir, "running.json")
	editJobs(t, failed, timeout, "failed", "job_execution_timeout")
	editJobs(t, ok, running, "running", "")
	cases := []struct{ file, want string }{
		{ok, "success"},
		{failed, "failed"},
		{timeout, "timeout"},
		{running, "pending"},
	}
	for _, c := range cases {
		out, code := runShell(t, dir, `set -- $(salsa_pick_job `+c.file+` build); salsa_classify "$2" "$3"`)
		if code != 0 || strings.TrimSpace(out) != c.want {
			t.Errorf("%s: classify = %q (exit %d), want %q", filepath.Base(c.file), out, code, c.want)
		}
	}
	out, _ := runShell(t, dir, "salsa_pick_job "+ok+" build")
	if !strings.HasPrefix(out, "10781384 success none https://") && !strings.Contains(out, " success none ") {
		t.Errorf("pick_job output unexpected: %q", out)
	}
	out, _ = runShell(t, dir, "salsa_pick_job "+ok+" nosuchjob; echo end")
	if strings.TrimSpace(out) != "end" {
		t.Errorf("a missing job should print nothing, got %q", out)
	}
	out, _ = runShell(t, dir, "salsa_job_names "+ok)
	if !strings.Contains(out, "build source") || !strings.Contains(out, "lintian") {
		t.Errorf("job names = %q", out)
	}
}

func TestSalsaCIJobsReport(t *testing.T) {
	dir := t.TempDir()
	ok := absPath(t, "testdata/salsa/jobs-success.json")
	failed := absPath(t, "testdata/salsa/jobs-failed.json")
	running := filepath.Join(dir, "running.json")
	editJobs(t, ok, running, "running", "")

	out, _ := runShell(t, dir, "salsa_jobs_report "+failed)
	if !strings.Contains(out, "build | failed | script_failure |") {
		t.Errorf("report misses the failed build job:\n%s", out)
	}
	for _, c := range []struct{ file, mode, want string }{
		{ok, "failed", ""},
		{ok, "pending", ""},
		{failed, "failed", "build build source test-build-any"},
		{running, "pending", "build"},
	} {
		out, _ := runShell(t, dir, "salsa_jobs_names_where "+c.file+" "+c.mode+` | tr ' ' '\n' | sort | paste -sd' ' -`)
		want := c.want
		if c.file == failed {
			want = "build build source test-build-any"
		}
		if got := strings.TrimSpace(out); got != want {
			t.Errorf("names_where %s %s = %q, want %q", filepath.Base(c.file), c.mode, got, want)
		}
	}
}

func runCIJobs(t *testing.T, jobs string) string {
	t.Helper()
	dir := t.TempDir()
	root := filepath.Join(dir, "par")
	if err := os.MkdirAll(filepath.Join(root, "binaries"), 0o755); err != nil {
		t.Fatal(err)
	}
	if jobs != "" {
		b, err := os.ReadFile(jobs)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, "binaries", "salsa-jobs.json"), b, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	step, err := os.ReadFile("scripts/review/steps/ci_jobs.sh")
	if err != nil {
		t.Fatal(err)
	}
	out, code := runShell(t, dir, "ISPKG_PAR_ROOT="+root+"\nbinaries=salsa\n"+string(step)+"\nstep_ci_jobs")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, out)
	}
	return out
}

func TestCIJobsStep(t *testing.T) {
	out := runCIJobs(t, absPath(t, "testdata/salsa/jobs-success.json"))
	if !strings.Contains(out, "ISPKG_STEP_STATUS: ok") || !strings.Contains(out, "no failed Salsa CI jobs") {
		t.Errorf("success fixture:\n%s", out)
	}
	out = runCIJobs(t, absPath(t, "testdata/salsa/jobs-failed.json"))
	if !strings.Contains(out, "ISPKG_STEP_STATUS: warn") || !strings.Contains(out, "Salsa CI jobs failed:") || !strings.Contains(out, "test-build-any") {
		t.Errorf("failed fixture:\n%s", out)
	}
	dir := t.TempDir()
	running := filepath.Join(dir, "r.json")
	editJobs(t, absPath(t, "testdata/salsa/jobs-success.json"), running, "running", "")
	out = runCIJobs(t, running)
	if !strings.Contains(out, "ISPKG_STEP_STATUS: ok") || !strings.Contains(out, "still running: build") {
		t.Errorf("running fixture:\n%s", out)
	}
	out = runCIJobs(t, "")
	if !strings.Contains(out, "ISPKG_STEP_STATUS: skipped") {
		t.Errorf("no jobs file should skip:\n%s", out)
	}
}

func TestSalsaExtractMemberSafety(t *testing.T) {
	dir := t.TempDir()
	if _, code := runShell(t, dir, "have python3 || exit 77"); code == 77 {
		t.Skip("python3 not available")
	}
	mk := `
python3 -I -c '
import zipfile
with zipfile.ZipFile("a.zip", "w") as z:
    for n, d in [
        ("debian/output/good_1.0_amd64.deb", b"deb"),
        ("debian/output/good-doc_1.0_all.deb", b"deb"),
        ("debian/output/good-dbgsym_1.0_amd64.deb", b"dbg"),
        ("debian/output/other_1.0_arm64.deb", b"deb"),
        ("debian/output/../../evil_1.0_amd64.deb", b"x"),
        ("debian/output/sub/nested_1.0_amd64.deb", b"x"),
        ("debian/output/.hidden_1.0_amd64.deb", b"x"),
        ("../escape_1.0_amd64.deb", b"x"),
        ("/abs_1.0_amd64.deb", b"x"),
        ("other/dir_1.0_amd64.deb", b"x"),
        ("debian/output/small.build", b"s"),
        ("debian/output/pkg_amd64-2026.build", b"the real log"),
        ("debian/output/pkg.dsc", b"dsc"),
    ]:
        z.writestr(n, d)
'
mkdir debs logs
salsa_extract a.zip "$PWD/debs" "$PWD/logs" amd64 2>err.txt | sort
echo "--- debs"; ls debs
echo "--- logs"; ls logs
echo "--- escaped"; ls .. | grep -c evil || true
`
	out, code := runShell(t, dir, mk)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, out)
	}
	debs := out[strings.Index(out, "--- debs"):strings.Index(out, "--- logs")]
	if debs != "--- debs\ngood-doc_1.0_all.deb\ngood_1.0_amd64.deb\n" {
		t.Errorf("extracted debs = %q", debs)
	}
	logs := out[strings.Index(out, "--- logs"):strings.Index(out, "--- escaped")]
	if logs != "--- logs\npkg_amd64-2026.build\n" {
		t.Errorf("extracted logs = %q", logs)
	}
	if strings.Contains(out, "--- escaped\n1") {
		t.Error("a member escaped the target directory")
	}
	if _, err := os.Stat(filepath.Join(dir, "..", "escape_1.0_amd64.deb")); err == nil {
		t.Error("../escape member was written")
	}
}

func TestLPFileURLsNameSafety(t *testing.T) {
	dir := t.TempDir()
	writeFiles(t, dir, map[string]string{
		"urls.json": `["https://x/a%2F..%2Fevil.deb", "https://x/.hidden.deb", "https://x/good_1.0_all.deb", "https://x/good_1.0.ddeb", "https://x/"]`,
	})
	out, _ := runShell(t, dir, "lp_file_urls urls.json .deb 2>err.txt; echo '--- err'; cat err.txt")
	if !strings.HasPrefix(out, "https://x/good_1.0_all.deb good_1.0_all.deb\n--- err\n") {
		t.Fatalf("stdout should list only the good file:\n%s", out)
	}
	if strings.Count(out, "skipped unsafe file name") != 3 {
		t.Errorf("want 3 skip notes:\n%s", out)
	}
}
