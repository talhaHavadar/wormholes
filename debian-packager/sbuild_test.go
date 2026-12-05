package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSbuildDistArgs(t *testing.T) {
	const repo = "--extra-repository=deb http://deb.debian.org/debian "
	cases := []struct {
		dist string
		want string
	}{
		{"unstable", "-d|unstable"},
		{"UNRELEASED", "-d|unstable"},
		{"noble", "-d|noble"},
		{"experimental", "-d|experimental|-c|unstable-amd64|" + repo + "experimental main|--build-dep-resolver=aspcud"},
		{"rc-buggy", "-d|rc-buggy|-c|unstable-amd64|" + repo + "rc-buggy main|--build-dep-resolver=aspcud"},
		{"trixie-backports", "-d|trixie-backports|-c|trixie-amd64|" + repo + "trixie-backports main|--build-dep-resolver=aspcud"},
		{"unstable UNRELEASED", "-d|unstable"},
	}
	dir := t.TempDir()
	for _, c := range cases {
		out, code := runShell(t, dir, "sbuild_dist_args '"+c.dist+"' amd64 | paste -sd'|' -")
		if code != 0 || strings.TrimSpace(out) != c.want {
			t.Errorf("sbuild_dist_args %q = %q (exit %d), want %q", c.dist, strings.TrimSpace(out), code, c.want)
		}
	}
}

func fakeSbuild(t *testing.T, dir string, exit int, logFile string) (binDir, rec string) {
	t.Helper()
	logCmd := "echo log >../build-area/demo_1.0_amd64.build"
	if logFile != "" {
		logCmd = "cp " + logFile + " ../build-area/demo_1.0_amd64.build"
	}
	binDir = filepath.Join(dir, "bin")
	rec = filepath.Join(dir, "argv.txt")
	writeFiles(t, dir, map[string]string{"bin/sbuild": `#!/bin/sh
printf '%s\n' "$@" >"` + rec + `"
sleep 0.05
echo "fake console line"
` + logCmd + `
printf 'Files:\n abc 1 x y demo_1.0_amd64.deb\n' >../build-area/demo_1.0_amd64.changes
exit ` + itoa(exit) + `
`})
	if err := os.Chmod(filepath.Join(binDir, "sbuild"), 0o755); err != nil {
		t.Fatal(err)
	}
	return binDir, rec
}

func itoa(n int) string { return string(rune(48 + n)) }

func TestRunSbuildArgs(t *testing.T) {
	cases := []struct {
		name, call, want string
	}{
		{"tree build", `run_sbuild unstable "" "" --no-clean-source`, "--no-clean-source|-d|unstable"},
		{"build-binary style has no check flags", `run_sbuild unstable "" ""`, "-d|unstable"},
		{"arch and dsc", `run_sbuild noble arm64 $ROOT/dsc/demo_1.0.dsc --no-run-lintian --no-run-autopkgtest --no-run-piuparts --arch-all`, "--no-run-lintian|--no-run-autopkgtest|--no-run-piuparts|--arch-all|--arch|arm64|-d|noble|demo_1.0.dsc"},
		{"unreleased", `run_sbuild UNRELEASED "" ""`, "-d|unstable"},
		{"experimental", `run_sbuild experimental amd64 ""`, "--arch|amd64|-d|experimental|-c|unstable-amd64|--extra-repository=deb http://deb.debian.org/debian experimental main|--build-dep-resolver=aspcud"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			root := t.TempDir()
			tree := filepath.Join(root, "tree")
			if err := os.MkdirAll(tree, 0o755); err != nil {
				t.Fatal(err)
			}
			binDir, rec := fakeSbuild(t, root, 0, "")
			script := "ROOT=" + root + "\nPATH=" + binDir + ":$PATH\n" + c.call + `
echo "rc=$SBUILD_RC log=${SBUILD_LOG##*/} changes=${SBUILD_CHANGES##*/}"
paste -sd'|' ` + rec
			out, code := runShell(t, tree, script)
			if code != 0 {
				t.Fatalf("exit %d: %s", code, out)
			}
			if !strings.Contains(out, "rc=0 log=demo_1.0_amd64.build changes=demo_1.0_amd64.changes") {
				t.Errorf("results not found:\n%s", out)
			}
			if !strings.Contains(out, "fake console line") {
				t.Errorf("console tail missing:\n%s", out)
			}
			if !strings.HasSuffix(strings.TrimSpace(out), c.want) {
				t.Errorf("argv:\n got %q\nwant suffix %q", out, c.want)
			}
		})
	}
}

func TestLocalProviderDistOverrideAndFailure(t *testing.T) {
	root := t.TempDir()
	tree := filepath.Join(root, "tree")
	writeFiles(t, tree, map[string]string{
		"debian/changelog": "demo (1.0-1) UNRELEASED; urgency=low\n\n  * x\n\n -- A <a@b.c>  Mon, 01 Jan 2024 00:00:00 +0000\n",
	})
	binDir, rec := fakeSbuild(t, root, 3, "")
	script := "PATH=" + binDir + ":$PATH\n" + `
BIN_PKG=demo BIN_VER=1.0-1 BIN_ARCH=amd64 BIN_DEBS=$PWD/debs BIN_LOGS=$PWD/logs BIN_SRC=
mkdir -p debs logs
fetch_binaries_local local:noble || echo "failed: $BIN_STATUS $BIN_REASON"
echo "NOTIFY=$BIN_NOTIFY"
ls logs
paste -sd'|' ` + rec
	out, code := runShell(t, tree, script)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, out)
	}
	if !strings.Contains(out, "failed: fail local sbuild failed (exit 3)") {
		t.Errorf("failure not reported:\n%s", out)
	}
	if !strings.Contains(out, "demo_1.0_amd64.build") {
		t.Errorf("the build log should be saved on failure:\n%s", out)
	}
	if !strings.HasSuffix(strings.TrimSpace(out), "-d|noble") {
		t.Errorf("local:noble should select noble:\n%s", out)
	}
	if !strings.Contains(out, "--no-run-lintian|--no-run-autopkgtest|--no-run-piuparts|--arch-all") {
		t.Errorf("the local provider must turn off sbuild's own checks:\n%s", out)
	}
	if !strings.Contains(out, "NOTIFY=\n") {
		t.Errorf("an unrelated failure must not notify:\n%s", out)
	}
}

func TestRunnerLaneSelection(t *testing.T) {
	i := strings.Index(reviewRunnerScript, "select_lanes() {")
	j := strings.Index(reviewRunnerScript, "\nselect_lanes\n")
	if i < 0 || j < 0 {
		t.Fatal("select_lanes not found in runner.sh")
	}
	fn := reviewRunnerScript[i:j]
	cases := []struct {
		binaries, snapshot, build, bin string
	}{
		{"salsa", "no", "lintian_source", "binaries_fetch ci_jobs lintian_binary build_warnings"},
		{"archive", "no", "lintian_source", "binaries_fetch ci_jobs lintian_binary build_warnings"},
		{"", "no", "lintian_source", "binaries_fetch ci_jobs lintian_binary build_warnings"},
		{"local", "no", "lintian_source binaries_fetch lintian_binary build_warnings", ""},
		{"local:noble", "no", "lintian_source binaries_fetch lintian_binary build_warnings", ""},
		{"local", "yes", "watch lintian_source binaries_fetch lintian_binary build_warnings", ""},
		{"salsa", "yes", "watch lintian_source", "binaries_fetch ci_jobs lintian_binary build_warnings"},
	}
	dir := t.TempDir()
	for _, c := range cases {
		script := "is_snapshot_package() { [ " + c.snapshot + " = yes ]; }\nbinaries='" + c.binaries + "'\n" + fn +
			"\nselect_lanes\necho \"build=$BUILD_LANE\"\necho \"bin=$BINARIES_LANE\""
		out, _ := runShell(t, dir, script)
		want := "build=" + c.build + "\nbin=" + c.bin
		if strings.TrimSpace(out) != want {
			t.Errorf("binaries=%q snapshot=%s:\n got %q\nwant %q", c.binaries, c.snapshot, strings.TrimSpace(out), want)
		}
	}
}

func TestLocalProviderMissingChrootNotify(t *testing.T) {
	needTools(t, "dpkg-parsechangelog")
	root := t.TempDir()
	tree := filepath.Join(root, "tree")
	writeFiles(t, tree, map[string]string{
		"debian/changelog": "demo (1.0-1) nosuchdist; urgency=low\n\n  * x\n\n -- A <a@b.c>  Mon, 01 Jan 2024 00:00:00 +0000\n",
	})
	fixture := absPath(t, "testdata/sbuild/missing-chroot.build")
	binDir, _ := fakeSbuild(t, root, 1, fixture)
	script := "PATH=" + binDir + ":$PATH\n" + `
BIN_PKG=demo BIN_VER=1.0-1 BIN_ARCH=amd64 BIN_DEBS=$PWD/debs BIN_LOGS=$PWD/logs BIN_SRC=
mkdir -p debs logs
fetch_binaries_local local || true
echo "NOTIFY=$BIN_NOTIFY"
`
	out, code := runShell(t, tree, script)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, out)
	}
	if !strings.Contains(out, "NOTIFY=sbuild has no chroot for nosuchdist on amd64 and could not create one") {
		t.Errorf("missing-chroot log should notify:\n%s", out)
	}
}
