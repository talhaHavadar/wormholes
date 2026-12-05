package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func runShell(t *testing.T, dir, script string) (string, int) {
	t.Helper()
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("sh not on PATH")
	}
	cmd := exec.Command("sh", "-c", preludeScript+"\n_RESULT=ok\n"+script)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "ISPKG_TRUST_WATCH=")
	out, err := cmd.CombinedOutput()
	code := 0
	if ee, ok := err.(*exec.ExitError); ok {
		code = ee.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	return string(out), code
}

func needTools(t *testing.T, names ...string) {
	t.Helper()
	for _, n := range names {
		if _, err := exec.LookPath(n); err != nil {
			t.Skipf("%s not on PATH", n)
		}
	}
}

func writeFiles(t *testing.T, root string, files map[string]string) {
	t.Helper()
	for name, body := range files {
		p := filepath.Join(root, name)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func TestWatchGuard(t *testing.T) {
	cases := []struct {
		name   string
		watch  string
		refuse string
	}{
		{"v4 plain", "version=4\nopts=\"pgpmode=auto,mode=git\" https://github.com/x/y/tags .*/v?(\\d\\S+)\\.tar\\.gz\n", ""},
		{"v5 template", "Version: 5\n\nTemplate: GitHub\nOwner: x\nProject: y\n", ""},
		{"ctype perl ok", "version=4\nopts=ctype=perl https://cpan.org/x .*\n", ""},
		{"ctypes in url ok", "version=4\nhttps://pypi.org/project/ctypes-foo/ .*\n", ""},
		{"gitmode ok", "Version: 5\n\nSource: https://x/y.git\nGit-Mode: shallow\nMode: git\n", ""},
		{"comment ignored", "version=4\n# opts=ctype=perl;system(1)\nhttps://x/ .*\n", ""},
		{"ctype eval", "version=4\nopts=\"ctype=perl;system('id')\" https://x/ .*\n", "ctype"},
		{"v5 ctype field", "Version: 5\n\nSource: https://x/\nC-Type: nodejs`id`\n", "ctype"},
		{"bad mode", "Version: 5\n\nSource: https://x/\nMode: exec\n", "mode option"},
		{"file scheme", "version=4\nfile:///etc/ .*\n", "file://"},
		{"ext transport", "Version: 5\n\nSource: ext::sh -c id\nMode: git\n", "transport"},
		{"control char", "version=4\nhttps://x/ .*\x07\n", "control characters"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			writeFiles(t, dir, map[string]string{"debian/watch": c.watch})
			out, code := runShell(t, dir, "watch_unsafe_reasons")
			if c.refuse == "" {
				if code != 0 || strings.TrimSpace(out) != "" {
					t.Fatalf("refused a safe watch file (exit %d): %s", code, out)
				}
				return
			}
			if code == 0 || !strings.Contains(out, c.refuse) {
				t.Fatalf("want refusal mentioning %q, got exit %d: %s", c.refuse, code, out)
			}
		})
	}
}

func TestWatchGuardTrustOverride(t *testing.T) {
	dir := t.TempDir()
	writeFiles(t, dir, map[string]string{"debian/watch": "version=4\nopts=ctype=x https://x/ .*\n"})
	out, code := runShell(t, dir, "ISPKG_TRUST_WATCH=1 watch_unsafe_reasons")
	if code != 0 || out != "" {
		t.Fatalf("ISPKG_TRUST_WATCH=1 should disable the guard, got exit %d: %s", code, out)
	}
}

func stepScript(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile("scripts/review/steps/" + name + ".sh")
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestPrescanStep(t *testing.T) {
	if _, err := exec.LookPath("perl"); err != nil {
		t.Skip("perl not on PATH")
	}
	elf, err := os.ReadFile("/bin/sh")
	if err != nil || len(elf) < 4 || string(elf[:4]) != "\x7fELF" {
		t.Skip("no ELF /bin/sh to use as a built file")
	}
	dir := t.TempDir()
	writeFiles(t, dir, map[string]string{
		"src/helper":               string(elf),
		".git/objects/blob":        string(elf),
		".pc/x/blob":               string(elf),
		"logo.png":                 "\x89PNG\r\n\x1a\nxx\x00",
		"src/a.c":                  "/* Free for personal use only. */\n",
		"src/gpl.c":                "/* allowed only for noncommercial distribution and only if you received */\n",
		"src/note.c":               "// do not distribute this cache\n",
		"src/blob.cpp":             "unsigned char k[] = {" + strings.Repeat("0x7f, 0x45, ", 800) + "};\n",
		"src/table.cpp":            "// " + strings.Repeat("word ", 1000) + "\n",
		"vendor/app.min.js":        "x",
		"vendor/app.js":            "y",
		"debian/patches/series":    "add.patch\n",
		"debian/patches/add.patch": "--- /dev/null\n+++ b/src/new.c\n@@ -0,0 +1,2 @@\n+int x;\n+--- /dev/null\n",
	})
	out, _ := runShell(t, dir, stepScript(t, "prescan")+"\nprescan_licence_db() { :; }\nstep_prescan")
	for _, want := range []string{
		"src/helper: ELF",
		"src/a.c:1: limits use",
		"vendor/app.min.js: minified code (possible source beside it: app.js)",
		"src/new.c (from add.patch)",
		"src/blob.cpp: a line over 4 KiB of numeric literals",
		"ISPKG_STEP_STATUS: warn",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("prescan output lacks %q:\n%s", want, out)
		}
	}
	for _, unwanted := range []string{".git/", ".pc/", "logo.png", "src/gpl.c", "src/note.c", "src/table.cpp", "+--- /dev/null"} {
		if strings.Contains(out, unwanted) {
			t.Errorf("prescan output should not mention %q:\n%s", unwanted, out)
		}
	}
}

func TestCopyrightFormatStep(t *testing.T) {
	dir := t.TempDir()
	writeFiles(t, dir, map[string]string{
		"debian/copyright": "Format: http://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\n" +
			"Files-Excluded: vendor/*\n  docs/*.pdf\n\n" +
			"Files: *\nCopyright: 2026 X\nLicense: Foo\n See /usr/share/common-licenses/NoSuchLicence-9.\n",
		"vendor/lib/x.c": "x",
	})
	out, _ := runShell(t, dir, stepScript(t, "copyright_format")+"\nstep_copyright_format")
	for _, want := range []string{
		"replace with: Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/",
		"/usr/share/common-licenses/NoSuchLicence-9 does not exist",
		"Files-Excluded: vendor/* still matches:",
		"ISPKG_STEP_STATUS: warn",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("copyright_format output lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "docs/*.pdf still matches") {
		t.Errorf("reported an exclusion that matches nothing:\n%s", out)
	}
}

func TestParseReviewStepsNotifyAndSeconds(t *testing.T) {
	out := "ISPKG_STEP_BEGIN: a\nISPKG_STEP_NOTIFY: install x\nISPKG_STEP_NOTIFY: install y\nISPKG_STEP_END: a exit=0 secs=42\n" +
		"ISPKG_STEP_BEGIN: b\nISPKG_STEP_NOTIFY: install x\nISPKG_STEP_END: b exit=0\n"
	steps := parseReviewSteps(out)
	if len(steps) != 2 {
		t.Fatalf("want 2 steps, got %d", len(steps))
	}
	if steps[0].Seconds != 42 || steps[1].Seconds != 0 {
		t.Errorf("seconds: got %d and %d", steps[0].Seconds, steps[1].Seconds)
	}
	if strings.Contains(steps[0].LogTail, "ISPKG_STEP_NOTIFY") {
		t.Errorf("notify marker leaked into log_tail: %q", steps[0].LogTail)
	}
	got := relayMessages(append(steps, steps[0]))
	want := []string{"a: install x", "a: install y", "b: install x"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Errorf("relayMessages = %q, want %q", got, want)
	}
}

func TestReviewResultRelayBeforeDigest(t *testing.T) {
	b, err := json.Marshal(reviewResult{
		OverallStatus: "warn",
		RelayToUser:   []string{"author_check: install dfsg-author-check"},
		FailedSteps:   []string{"x: y"},
	})
	if err != nil {
		t.Fatal(err)
	}
	s := string(b)
	if strings.Index(s, `"relay_to_user"`) > strings.Index(s, `"failed_steps"`) {
		t.Errorf("relay_to_user must precede failed_steps: %s", s)
	}
}
