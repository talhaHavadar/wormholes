package main

import (
	"os/exec"
	"strings"
	"testing"
)

func allBodies() map[string]func(args ...string) []string {
	pipe := func(body string) func(args ...string) []string {
		return func(args ...string) []string {
			return pipelineCommand(body, "https://example.org/x.git@main", 1, args...).Argv
		}
	}
	look := func(body string) func(args ...string) []string {
		return func(args ...string) []string { return lookupCommand(body, args...).Argv }
	}
	return map[string]func(args ...string) []string{
		"review": pipe(reviewBody), "build-binary": pipe(buildBinaryBody),
		"build-source": pipe(buildSourceBody), "lint": pipe(lintBody),
		"check-watch": pipe(checkWatchBody), "policy": look(policyBody),
		"compat": look(compatBody), "pkginfo": look(pkginfoBody),
	}
}

func TestArgvElementsStayBelowLimit(t *testing.T) {
	const limit = 64 * 1024
	for name, build := range allBodies() {
		for i, a := range build("x") {
			if len(a) >= limit {
				t.Errorf("%s: argv[%d] is %d bytes, limit %d", name, i, len(a), limit)
			}
		}
		t.Logf("%s: largest argv element %d bytes", name, len(build("x")[4]))
	}
}

func TestLoaderPassesPositionalParameters(t *testing.T) {
	for _, tool := range []string{"sh", "base64", "gzip"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not available", tool)
		}
	}
	script := "printf '[%s]' \"$#\" \"$1\" \"$2\" \"$3\" \"$4\" \"$5\" \"$6\"; exit 3"
	argv := append(shellCommand(script), "git", "", "it's a \"ref\"", "0", "two words", "$HOME `x`")
	cmd := exec.Command(argv[0], argv[1:]...)
	out, err := cmd.Output()
	if ee, ok := err.(*exec.ExitError); !ok || ee.ExitCode() != 3 {
		t.Fatalf("want exit 3, got %v", err)
	}
	want := "[6][git][][it's a \"ref\"][0][two words][$HOME `x`]"
	if strings.TrimSpace(string(out)) != want {
		t.Fatalf("got %q, want %q", out, want)
	}
}

func TestLoaderKeepsStdin(t *testing.T) {
	if _, err := exec.LookPath("gzip"); err != nil {
		t.Skip("gzip not available")
	}
	argv := shellCommand("cat")
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Stdin = strings.NewReader("hello")
	out, err := cmd.Output()
	if err != nil || string(out) != "hello" {
		t.Fatalf("got %q, %v", out, err)
	}
}

func TestLoaderErrorsCarryShortPrefix(t *testing.T) {
	for _, tool := range []string{"sh", "base64", "gzip"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not available", tool)
		}
	}
	argv := shellCommand("nosuchcommand_ispkg")
	out, _ := exec.Command(argv[0], argv[1:]...).CombinedOutput()
	line := strings.TrimSpace(string(out))
	if !strings.HasPrefix(line, "debian-packager:") || len(line) >= 200 {
		t.Fatalf("error line %q (%d bytes)", line, len(line))
	}
}

func TestLoaderRejectsBadBlob(t *testing.T) {
	if _, err := exec.LookPath("gzip"); err != nil {
		t.Skip("gzip not available")
	}
	out, err := exec.Command("sh", "-c", loaderScript, "debian-packager", "!!notbase64!!").CombinedOutput()
	if err == nil || !strings.Contains(string(out), "debian-packager: cannot decode") {
		t.Fatalf("got %q, %v", out, err)
	}
}
