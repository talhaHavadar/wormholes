package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestValidateBinaries(t *testing.T) {
	ok := []string{"", "archive", "salsa", "local", "local:unstable", "local:noble", "local:trixie-backports", "ppa:owner/name", "ppa:my-user/my.ppa+x", "ppa:a1/b2"}
	for _, v := range ok {
		got, err := validateBinaries(v)
		if err != nil || got != v {
			t.Errorf("validateBinaries(%q) = %q, %v; want accepted unchanged", v, got, err)
		}
	}
	bad := []string{"owner/name", "ppa:", "ppa:owner", "ppa:owner/", "ppa:/name", "ppa:o w/n", "ppa:owner/name/extra", "Archive", "debian", " archive", "ppa:~owner/name", "ppa:owner/name;id", "local:", "local:Bad Dist", "local:../x", "local:a/b", "local:-x", "Local"}
	for _, v := range bad {
		_, err := validateBinaries(v)
		if err == nil || !strings.Contains(err.Error(), "Accepted values") {
			t.Errorf("validateBinaries(%q) = %v; want an error listing the accepted values", v, err)
		}
	}
}

func TestPipelineCommandBinariesArg(t *testing.T) {
	for _, spec := range []string{"ppa:me/stuff", "archive", "salsa", "local:noble", ""} {
		cmd := pipelineCommand(reviewBody, "/home/me/pkg", 0, spec)
		if got := cmd.Argv[len(cmd.Argv)-1]; got != spec {
			t.Errorf("last argv for binaries=%q is %q", spec, got)
		}
		if len(cmd.Argv) != 10 {
			t.Errorf("want 10 argv entries (sh -c loader name script kind repo ref depth binaries), got %d: %q", len(cmd.Argv), cmd.Argv)
		}
	}
}

func TestScriptsDoNotNeedUbuntuDevTools(t *testing.T) {
	for _, body := range []string{reviewBody, lintBody} {
		if strings.Contains(body, "pull-ppa") || strings.Contains(body, "ubuntu-dev-tools") {
			t.Error("script still depends on ubuntu-dev-tools")
		}
	}
}

func TestVersionMatches(t *testing.T) {
	cases := []struct {
		bin, chg string
		want     bool
	}{
		{"1.0-1", "1.0-1", true},
		{"1.0-1+b1", "1.0-1", true},
		{"1.0-1+b12", "1.0-1", true},
		{"1:2.0-1+b3", "1:2.0-1", true},
		{"7.2.4+dfsg-1~exp1+b2", "7.2.4+dfsg-1~exp1", true},
		{"1.0-2", "1.0-1", false},
		{"1.0-1+bx", "1.0-1", false},
		{"1.0-1+b", "1.0-1", false},
		{"1.0-1+b1+b2", "1.0-1", false},
		{"10.2+dfsg-1~exp1+salsaci+20261205+35", "10.2+dfsg-1~exp1", true},
		{"1.0-1+salsaci+20261205+35", "1.0-1", true},
		{"1.0-1+salsaci+2026+", "1.0-1", false},
		{"1.0-1+salsaci++35", "1.0-1", false},
		{"1.0-1+salsaci+20261205", "1.0-1", false},
		{"1.0-1+salsaci+x+35", "1.0-1", false},
		{"1.0-2+salsaci+20261205+35", "1.0-1", false},
		{"1.0-1+deb13u1", "1.0-1", false},
		{"2.0-1", "1:2.0-1", false},
		{"1.0-1~exp1", "1.0-1", false},
	}
	dir := t.TempDir()
	for _, c := range cases {
		script := `version_matches "$1" "$2" && echo yes || echo no`
		out, _ := runShell(t, dir, "set -- '"+c.bin+"' '"+c.chg+"'\n"+script)
		got := strings.TrimSpace(out) == "yes"
		if got != c.want {
			t.Errorf("version_matches %q %q = %v, want %v", c.bin, c.chg, got, c.want)
		}
	}
}

func TestDebVersionMatchUsesSourceField(t *testing.T) {
	dir := t.TempDir()
	if _, code := runShell(t, dir, "have dpkg-deb || exit 77"); code == 77 {
		t.Skip("dpkg-deb not available")
	}
	script := `
mk() { # <dir> <package> <version> [source]
	mkdir -p "$1/DEBIAN"
	{ echo "Package: $2"; echo "Version: $3"; echo "Architecture: all"; echo "Maintainer: a <a@b.c>"; echo "Description: x"; [ -z "${4:-}" ] || echo "Source: $4"; } >"$1/DEBIAN/control"
	dpkg-deb --build "$1" "$1.deb" >/dev/null
}
mk plain demo 1.0-1
mk nmu demo 1.0-1+b2 "demo (1.0-1)"
mk odd demo 9.9-1 "demo (1.0-1)"
mk other demo 2.0-1
deb_matches_version plain.deb 1.0-1 && echo plain-ok
deb_matches_version nmu.deb 1.0-1 && echo nmu-ok
deb_matches_version odd.deb 1.0-1 && echo odd-source-ok
deb_matches_version other.deb 1.0-1 || echo other-no
mkdir mixed; cp plain.deb nmu.deb other.deb mixed/
echo "mismatch: $(debs_version_mismatches mixed 1.0-1 || echo rc1)"
`
	out, code := runShell(t, dir, script)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, out)
	}
	for _, want := range []string{"plain-ok", "nmu-ok", "odd-source-ok", "other-no", "mismatch: 2.0-1\nrc1"} {
		if !strings.Contains(out, want) {
			t.Errorf("output missing %q:\n%s", want, out)
		}
	}
}

func TestRmadisonSuites(t *testing.T) {
	dir := t.TempDir()
	fixture, err := filepath.Abs("testdata/binaries/rmadison.txt")
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		version string
		want    string
	}{
		{"7.2.4+dfsg-1~exp1", "experimental"},
		{"6.4.3+dfsg-5", "testing,unstable"},
		{"7.0.1-2", "trixie,unstable,trixie-security"},
		{"10.2+dfsg-1~exp1", ""},
		{"5.2.3-3", "oldstable"},
	}
	for _, c := range cases {
		out, code := runShell(t, dir, "rmadison_suites '"+c.version+"' <"+fixture+" | paste -sd, -")
		if code != 0 {
			t.Fatalf("exit %d: %s", code, out)
		}
		if got := strings.TrimSpace(out); got != c.want {
			t.Errorf("rmadison_suites %s = %q, want %q", c.version, got, c.want)
		}
	}
}

func TestControlBinaryPackages(t *testing.T) {
	needTools(t, "dpkg-architecture")
	dir := t.TempDir()
	ctl, err := filepath.Abs("testdata/binaries/control")
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		arch string
		want string
	}{
		{"amd64", "libdemo1 amd64,libdemo-dev amd64,demo-doc all,demo-linux amd64,demo-amd64 amd64"},
		{"i386", "libdemo1 i386,libdemo-dev i386,demo-doc all,demo-x86 i386,demo-linux i386"},
		{"hurd-i386", "libdemo1 hurd-i386,libdemo-dev hurd-i386,demo-doc all,demo-hurd hurd-i386"},
		{"arm64", "libdemo1 arm64,libdemo-dev arm64,demo-doc all,demo-linux arm64,demo-amd64 arm64"},
	}
	for _, c := range cases {
		out, code := runShell(t, dir, "control_binary_packages "+c.arch+" "+ctl+" | paste -sd, -")
		if code != 0 {
			t.Fatalf("exit %d: %s", code, out)
		}
		if got := strings.TrimSpace(out); got != c.want {
			t.Errorf("control_binary_packages %s:\n got %q\nwant %q", c.arch, got, c.want)
		}
	}
}

func TestAptPickVersion(t *testing.T) {
	dir := t.TempDir()
	fixture, err := filepath.Abs("testdata/binaries/apt-show.txt")
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		srcname, srcver, want string
	}{
		{"rocr-runtime", "7.2.4+dfsg-1~exp1", "7.2.4+dfsg-1~exp1"},
		{"rocr-runtime", "6.4.3+dfsg-5", "6.4.3+dfsg-5"},
		{"rocr-runtime", "1.0-1", ""},
		{"other-source", "7.2.4+dfsg-1~exp1", "7.2.4+dfsg-1~exp1"},
	}
	for _, c := range cases {
		out, _ := runShell(t, dir, "apt_pick_version '"+c.srcname+"' '"+c.srcver+"' <"+fixture)
		if got := strings.TrimSpace(out); got != c.want {
			t.Errorf("apt_pick_version %s %s = %q, want %q", c.srcname, c.srcver, got, c.want)
		}
	}
	data, _ := os.ReadFile(fixture)
	var kept []string
	for _, stanza := range strings.Split(string(data), "\n\n") {
		if !strings.Contains(stanza, "Version: 7.2.4+dfsg-1~exp1\n") {
			kept = append(kept, stanza)
		}
	}
	nmu := filepath.Join(dir, "nmu.txt")
	if err := os.WriteFile(nmu, []byte(strings.Join(kept, "\n\n")+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	out, _ := runShell(t, dir, "apt_pick_version rocr-runtime 7.2.4+dfsg-1~exp1 <"+nmu)
	if got := strings.TrimSpace(out); got != "7.2.4+dfsg-1~exp1+b10" {
		t.Errorf("binNMU pick = %q, want 7.2.4+dfsg-1~exp1+b10", got)
	}
}
