package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func fixture(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "lookup", name))
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestValidatePolicyInput(t *testing.T) {
	good := []policyInput{
		{Doc: "policy"},
		{Doc: "policy", Section: "2.3"},
		{Doc: "policy", Section: "4.9.1"},
		{Doc: "policy", Section: "A10"},
		{Doc: "copyright-format", Section: "6.9"},
		{Doc: "autopkgtest", Search: "Restrictions"},
		{Doc: "policy", Search: "Built-Using"},
		{Doc: "fhs", Search: "/usr/lib/x86_64-linux-gnu"},
		{Doc: "debconf-spec", Search: "a b_c.d:e+f"},
	}
	for _, in := range good {
		if _, err := validatePolicyInput(in); err != nil {
			t.Errorf("%+v rejected: %v", in, err)
		}
	}
	bad := []policyInput{
		{Doc: ""},
		{Doc: "../x"},
		{Doc: "policy; id"},
		{Doc: "POLICY"},
		{Doc: "policy", Section: "2.3; rm -rf /"},
		{Doc: "policy", Section: "--help"},
		{Doc: "policy", Section: "../x"},
		{Doc: "policy", Section: "2.3.4.5.6.7"},
		{Doc: "policy", Section: "$(id)"},
		{Doc: "policy", Search: "a;b"},
		{Doc: "policy", Search: "`id`"},
		{Doc: "policy", Search: "$(id)"},
		{Doc: "policy", Search: "a|b"},
		{Doc: "policy", Search: strings.Repeat("a", 61)},
		{Doc: "policy", Search: "x\ny"},
	}
	for _, in := range bad {
		if _, err := validatePolicyInput(in); err == nil {
			t.Errorf("%+v accepted", in)
		}
	}
	a, _ := validatePolicyInput(policyInput{Doc: "policy", Section: "a10"})
	if a.Section != "A10" {
		t.Errorf("section not normalised: %q", a.Section)
	}
}

func TestValidateCompatInput(t *testing.T) {
	good := []compatInput{
		{Level: 5}, {Level: 13, Command: "dh_auto_test"}, {Level: 20, Command: "dh"}, {Level: 14, Search: "substvar"},
		{Level: 12, Command: "dh_installsystemd", Search: "no-start"},
	}
	for _, in := range good {
		if _, err := validateCompatInput(in); err != nil {
			t.Errorf("%+v rejected: %v", in, err)
		}
	}
	bad := []compatInput{
		{Level: 4}, {Level: 21}, {Level: 0}, {Level: -1},
		{Level: 13, Command: "--help"}, {Level: 13, Command: "../x"}, {Level: 13, Command: "dh_x; rm -rf /"},
		{Level: 13, Command: "DH_AUTO_TEST"}, {Level: 13, Command: "dh_"}, {Level: 13, Command: "ls"},
		{Level: 13, Command: "dh_" + strings.Repeat("a", 41)},
		{Level: 13, Search: "$(id)"}, {Level: 13, Search: "a;b"},
	}
	for _, in := range bad {
		if _, err := validateCompatInput(in); err == nil {
			t.Errorf("%+v accepted", in)
		}
	}
}

func TestValidatePackageNames(t *testing.T) {
	got, err := validatePackageNames([]string{"rocm-cmake", "libhsa-runtime64-1", "g++", "libstdc++6", "python3.13", "rocm-cmake"})
	if err != nil || len(got) != 5 {
		t.Fatalf("got %v, %v", got, err)
	}
	many := make([]string, 31)
	for i := range many {
		many[i] = "pkg" + strings.Repeat("a", i+1)
	}
	bad := [][]string{
		nil, {}, many, {""}, {"Foo"}, {"-rf"}, {"--help"}, {"../x"}, {"a b"}, {"a;id"}, {"$(id)"},
		{"a", "x\ny"}, {"a_b"}, {"." + "a"}, {strings.Repeat("a", 101)},
	}
	for _, names := range bad {
		if _, err := validatePackageNames(names); err == nil {
			t.Errorf("%q accepted", names)
		}
	}
}

func TestLookupCommandKeepsArgsSeparate(t *testing.T) {
	c := lookupCommand(pkginfoBody, "a", "b")
	if len(c.Argv) != 6 || c.Argv[0] != "sh" || c.Argv[1] != "-c" || c.Argv[4] != "a" || c.Argv[5] != "b" || c.Dir != "" {
		t.Fatalf("unexpected argv shape: %q", c.Argv[:2])
	}
	if strings.Contains(lookupCommonScript+"\n"+pkginfoBody, "acquire_source \"$1\"") {
		t.Error("lookup body must not acquire a source tree")
	}
	for name, body := range map[string]string{"policy": policyBody, "compat": compatBody, "pkginfo": pkginfoBody} {
		script := preludeScript + "\n" + lookupCommonScript + "\n" + body
		cmd := exec.Command("sh", "-n", "-c", script)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Errorf("%s: sh -n failed: %v\n%s", name, err, out)
		}
	}
}

func TestParseBlocks(t *testing.T) {
	out := "noise\nISPKG_BLOCK_BEGIN: doc\nISPKG_BLOCK_SOURCE: installed debian-policy 4.7.4.1\nline1\n\nline2\n\nISPKG_BLOCK_END\nISPKG_BLOCK_BEGIN: empty\n\nISPKG_BLOCK_END\n"
	b := parseBlocks(out)
	if b["doc"].Source != "installed debian-policy 4.7.4.1" || b["doc"].Body != "line1\n\nline2" {
		t.Errorf("doc block: %+v", b["doc"])
	}
	if _, ok := b["empty"]; !ok {
		t.Error("empty block missing")
	}
}

func TestLookupShellEmitsInstalledDocument(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "doc.txt")
	if err := os.WriteFile(f, []byte("hello\nworld"), 0o644); err != nil {
		t.Fatal(err)
	}
	out, code := runShell(t, dir, lookupCommonScript+"\nlk_emit_doc doc nosuchpkg-xyz /nonexistent.gz "+f)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, out)
	}
	b := parseBlocks(out)["doc"]
	if b.Source != "installed nosuchpkg-xyz unknown version" || b.Body != "hello\nworld" {
		t.Errorf("block %+v", b)
	}
}

func TestLookupShellStale(t *testing.T) {
	dir := t.TempDir()
	writeFiles(t, dir, map[string]string{"fresh": "x"})
	_, code := runShell(t, dir, lookupCommonScript+"\nlk_stale fresh 60")
	if code == 0 {
		t.Error("a fresh file reported stale")
	}
	_, code = runShell(t, dir, lookupCommonScript+"\nlk_stale missing 60")
	if code != 0 {
		t.Error("a missing file reported fresh")
	}
}

func asPolicy(t *testing.T, a policyArgs, fixtureName, source string) policyResult {
	t.Helper()
	res, err := buildPolicyResult(a, block{Source: source, Body: fixture(t, fixtureName)}, nil)
	if err != nil {
		t.Fatal(err)
	}
	return res.(policyResult)
}

func TestPolicyTOCAndVersion(t *testing.T) {
	r := asPolicy(t, policyArgs{Doc: "policy"}, "policy.txt", "installed debian-policy 4.7.4.1")
	if r.Version != "4.7.4.1" || !strings.Contains(r.PolicyVersion, "4.7.4.1") || r.StandardsVersion != "4.7.4" {
		t.Errorf("versions: %+v", r)
	}
	want := []string{"1 About this manual", "1.1 Scope", "2 The Debian Archive", "2.3 Copyright considerations", "A10 Upgrading checklist", "A10.1 About the checklist"}
	for _, w := range want {
		found := false
		for _, e := range r.TOC {
			found = found || e == w
		}
		if !found {
			t.Errorf("toc lacks %q: %v", w, r.TOC)
		}
	}
	b, _ := json.Marshal(r)
	if !strings.HasPrefix(string(b), `{"doc":"policy","source":"installed debian-policy 4.7.4.1","version":"4.7.4.1","policy_version":`) {
		t.Errorf("version is not first: %.200s", b)
	}
}

func TestPolicySection(t *testing.T) {
	r := asPolicy(t, policyArgs{Doc: "policy", Section: "2.3"}, "policy.txt", "fetched debian-policy 4.7.4.1")
	if r.Title != "Copyright considerations" || !strings.Contains(r.Content, "verbatim copy of its") {
		t.Errorf("%+v", r)
	}
	if strings.Contains(r.Content, "2.4. Sections") {
		t.Error("section text runs into the next section")
	}
	r = asPolicy(t, policyArgs{Doc: "policy", Section: "A10"}, "policy.txt", "x")
	if r.Title != "Upgrading checklist" {
		t.Errorf("appendix A10: %+v", r)
	}
	_, err := buildPolicyResult(policyArgs{Doc: "policy", Section: "9.9"}, block{Body: fixture(t, "policy.txt")}, nil)
	if err == nil || !strings.Contains(err.Error(), "Top-level sections: 1, 2, A1, A10") {
		t.Errorf("missing section error: %v", err)
	}
}

func TestPolicyLongSectionListsSubsections(t *testing.T) {
	var b strings.Builder
	b.WriteString("Title\n*****\n\n5. Big chapter\n**************\n\n")
	b.WriteString(strings.Repeat("filler text for the chapter\n", 600))
	b.WriteString("\n5.1. First\n==========\n\nalpha\n\n5.2. Second\n===========\n\nbeta\n\n6. Next\n*******\n\nx\n")
	res, err := buildPolicyResult(policyArgs{Doc: "policy", Section: "5"}, block{Body: b.String()}, nil)
	if err != nil {
		t.Fatal(err)
	}
	r := res.(policyResult)
	if r.Content != "" || len(r.Subsections) != 2 || r.Subsections[0] != "5.1 First" || !strings.Contains(r.Note, "subsections") {
		t.Errorf("%+v", r)
	}
	res, _ = buildPolicyResult(policyArgs{Doc: "policy", Section: "5.1"}, block{Body: b.String()}, nil)
	if got := res.(policyResult).Content; !strings.HasPrefix(got, "alpha") || strings.Contains(got, "beta") {
		t.Errorf("subsection text: %q", got)
	}
}

func TestPolicySearch(t *testing.T) {
	r := asPolicy(t, policyArgs{Doc: "policy", Search: "VERBATIM"}, "policy.txt", "x")
	if len(r.Matches) == 0 || r.Matches[0].Section != "2.3 Copyright considerations" {
		t.Errorf("%+v", r.Matches)
	}
	r = asPolicy(t, policyArgs{Doc: "policy", Section: "2.3", Search: "no-such-text"}, "policy.txt", "x")
	if len(r.Matches) != 0 || !strings.Contains(r.Note, "No line matches") {
		t.Errorf("%+v", r)
	}
	big := "T\n*\n\n1. A\n****\n\n" + strings.Repeat("needle line\n", 100)
	res, _ := buildPolicyResult(policyArgs{Doc: "policy", Search: "needle"}, block{Body: big}, nil)
	if r := res.(policyResult); len(r.Matches) != maxSearchMatches || !r.Truncated {
		t.Errorf("cap: %d truncated=%v", len(r.Matches), r.Truncated)
	}
}

func TestDocbookHeadingsUseLastOccurrence(t *testing.T) {
	r := asPolicy(t, policyArgs{Doc: "copyright-format"}, "copyright-format.txt", "installed debian-policy 4.7.4.1")
	count := 0
	for _, e := range r.TOC {
		if e == "6.9 Files" {
			count++
		}
	}
	if count != 1 {
		t.Errorf("6.9 appears %d times in %v", count, r.TOC)
	}
	r = asPolicy(t, policyArgs{Doc: "copyright-format", Section: "6.9"}, "copyright-format.txt", "x")
	if !strings.Contains(r.Content, "Whitespace-separated list") && !strings.Contains(r.Content, "Copyright 2009") {
		t.Errorf("6.9 text: %q", r.Content)
	}
	if r.Title != "Files" {
		t.Errorf("title %q", r.Title)
	}
}

func TestRSTSectionsAreNumbered(t *testing.T) {
	r := asPolicy(t, policyArgs{Doc: "autopkgtest"}, "autopkgtest.rst", "fetched autopkgtest 5.50")
	if !strings.Contains(r.Note, "autopkgtest package's current") {
		t.Errorf("note: %q", r.Note)
	}
	if len(r.TOC) < 3 || r.TOC[0] != "1 Overview" || r.TOC[1] != "2 Defined restrictions" {
		t.Errorf("toc %v", r.TOC)
	}
	r = asPolicy(t, policyArgs{Doc: "autopkgtest", Search: "Restrictions"}, "autopkgtest.rst", "x")
	if len(r.Matches) == 0 || r.Matches[0].Section == "" {
		t.Errorf("%+v", r.Matches)
	}
}

func TestRoffEscapes(t *testing.T) {
	cases := map[string]string{
		`\fB\-\-no\-start\fR`:          "--no-start",
		`\&\fIdebian/control\fR`:       "debian/control",
		`a\(emb \(en c`:                "a--b - c",
		`\*(L"quoted\*(R" \*(Aqx\*(Aq`: `"quoted" 'x'`,
		`\*(C` + "`" + `code\*(C'`:     "code",
		`\fB\-\-\fR\|(1)`:              "--(1)",
		`debhelper\ options`:           "debhelper options",
		`x \" a comment`:               "x ",
		`\f(CWmono\fP and \f[BI]z\f[]`: "mono and z",
	}
	for in, want := range cases {
		if got := roffEscapes(in); got != want {
			t.Errorf("roffEscapes(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestRenderRoff(t *testing.T) {
	lines := renderRoff(fixture(t, "dh_installsystemd.1"), true)
	text := roffPlain(lines)
	if !strings.Contains(text, "dh_installsystemd - install systemd unit files") {
		t.Errorf("name line missing:\n%s", text)
	}
	if strings.Contains(text, `\f`) || strings.Contains(text, ".IX") || strings.Contains(text, "mode: troff") {
		t.Errorf("markup left in output:\n%s", text)
	}
	var found *roffLine
	for i := range lines {
		if strings.Contains(lines[i].Text, "default behaviour in compat 10") {
			found = &lines[i]
		}
	}
	if found == nil || found.Section != "DESCRIPTION" {
		t.Errorf("compat line or section context: %+v", found)
	}
	if !strings.Contains(text, "- ") && !strings.Contains(text, "--restart-after-upgrade") {
		t.Errorf("item tag missing:\n%s", text)
	}
}

func TestParseChecklist(t *testing.T) {
	ls := parseChecklist(fixture(t, "checklist.7"))
	byLevel := map[int]checklistLevel{}
	for _, l := range ls {
		byLevel[l.Level] = l
	}
	if len(byLevel[15].Changes) != 3 {
		t.Errorf("v15 changes: %d", len(byLevel[15].Changes))
	}
	if !strings.Contains(byLevel[15].Intro, "still open for development") || strings.Contains(byLevel[15].Intro, "Changes from") {
		t.Errorf("v15 intro: %q", byLevel[15].Intro)
	}
	if !strings.Contains(byLevel[14].Intro, "recommended mode") {
		t.Errorf("v14 intro: %q", byLevel[14].Intro)
	}
	if !strings.Contains(byLevel[15].Changes[0], "single-binary") || strings.Contains(byLevel[15].Changes[0], `\f`) {
		t.Errorf("v15 change 0: %q", byLevel[15].Changes[0])
	}
	if !strings.Contains(byLevel[15].Changes[2], "override_dh_installsystemd:") {
		t.Errorf("verbatim block lost: %q", byLevel[15].Changes[2])
	}
	if !strings.Contains(byLevel[11].Intro, "discouraged") {
		t.Errorf("v11 intro: %q", byLevel[11].Intro)
	}
	if !strings.Contains(byLevel[7].Intro, "deprecated") {
		t.Errorf("v7 intro: %q", byLevel[7].Intro)
	}
	for _, l := range ls {
		for _, c := range l.Changes {
			if strings.Contains(c, "obsolete compatibility level") {
				t.Errorf("SEE ALSO text leaked into level %d", l.Level)
			}
		}
	}
}

const levelsJSON = `{"MIN_COMPAT_LEVEL_NOT_SCHEDULED_FOR_REMOVAL":7,"MAX_COMPAT_LEVEL":15,"HIGHEST_STABLE_COMPAT_LEVEL":14,"LOWEST_VIRTUAL_DEBHELPER_COMPAT_LEVEL":9,"LOWEST_NON_DEPRECATED_COMPAT_LEVEL":10,"MIN_COMPAT_LEVEL":7}`

func TestCompatStatus(t *testing.T) {
	c := parseCompatLevels(levelsJSON)
	if c == nil {
		t.Fatal("levels not parsed")
	}
	cases := []struct {
		level int
		intro string
		want  string
	}{
		{6, "", "obsolete"}, {7, "This mode is deprecated.", "deprecated"}, {9, "", "deprecated"}, {10, "", "supported"},
		{11, "This mode is discouraged.", "discouraged"}, {13, "", "supported"}, {14, "This is the recommended mode of operation.", "recommended"},
		{15, "still open for development", "experimental"}, {16, "", "unknown"},
	}
	for _, tc := range cases {
		if got := compatStatus(tc.level, c, tc.intro); got != tc.want {
			t.Errorf("level %d: %s, want %s", tc.level, got, tc.want)
		}
	}
	if compatStatus(14, nil, "This is the recommended mode of operation.") != "recommended" {
		t.Error("fallback without dh_assistant")
	}
	if parseCompatLevels("not json") != nil {
		t.Error("bad json parsed")
	}
}

func TestBuildCompatResult(t *testing.T) {
	blocks := map[string]block{
		"checklist": {Source: "fetched debhelper 14.5", Body: fixture(t, "checklist.7")},
		"version":   {Body: "14.5\n"},
		"levels":    {Source: "dh_assistant", Body: levelsJSON},
		"command":   {Source: "fetched debhelper 14.5", Body: fixture(t, "dh_installsystemd.1")},
	}
	res, err := buildCompatResult(compatArgs{Level: 14, Command: "dh_installsystemd"}, blocks, nil)
	if err != nil {
		t.Fatal(err)
	}
	r := res.(compatResult)
	if r.DebhelperVersion != "14.5" || r.LevelStatus != "recommended" || r.Source != "fetched debhelper 14.5" {
		t.Errorf("%+v", r)
	}
	for _, c := range r.Changes {
		if c.Applies != (c.Level <= 14) {
			t.Errorf("applies wrong for level %d", c.Level)
		}
		if !c.Applies && len(c.Text) > 165 {
			t.Errorf("later change not shortened: %d", len(c.Text))
		}
	}
	if len(r.Changes) == 0 || !r.Changes[0].Applies {
		t.Error("applying changes must come first")
	}
	if len(r.CommandLines) == 0 || r.CommandLines[0].Section == "" || !strings.Contains(r.CommandLines[0].Text, "compat") {
		t.Errorf("command lines %+v", r.CommandLines)
	}

	res, _ = buildCompatResult(compatArgs{Level: 13, Search: "single-binary"}, blocks, nil)
	r = res.(compatResult)
	if len(r.Changes) != 1 || r.Changes[0].Applies {
		t.Errorf("search at level 13: %+v", r.Changes)
	}

	delete(blocks, "command")
	res, _ = buildCompatResult(compatArgs{Level: 13, Command: "dh_nothing"}, blocks, nil)
	if n := strings.Join(res.(compatResult).Notes, "|"); !strings.Contains(n, "no man page for dh_nothing") {
		t.Errorf("notes: %s", n)
	}
	delete(blocks, "levels")
	res, _ = buildCompatResult(compatArgs{Level: 14}, blocks, nil)
	if n := strings.Join(res.(compatResult).Notes, "|"); !strings.Contains(n, "dh_assistant is not available") {
		t.Errorf("notes: %s", n)
	}
	if _, err := buildCompatResult(compatArgs{Level: 14}, map[string]block{}, nil); err == nil {
		t.Error("missing checklist must fail")
	}
}

func TestNewQueue(t *testing.T) {
	st := parseDeb822(fixture(t, "new.822"))
	if len(st) < 3 || st[0]["Source"] != "openbor" || st[0]["Binary"] != "openbor, openbor-dbgsym" {
		t.Fatalf("stanzas: %d %v", len(st), st[0])
	}
	if m := newQueueMatches(st, "openbor"); len(m) != 1 || m[0].Version != "4.0~b7533+dfsg.1-1" || m[0].Queue != "new" {
		t.Errorf("source match: %+v", m)
	}
	if m := newQueueMatches(st, "libta-lib1"); len(m) != 1 || m[0].Source != "ta-lib" {
		t.Errorf("binary match: %+v", m)
	}
	if m := newQueueMatches(st, "lib"); len(m) != 0 {
		t.Errorf("partial name matched: %+v", m)
	}
}

func TestParseMadisonAndProvides(t *testing.T) {
	rows := parseMadison(" rocm-cmake | 6.4.3-2 | unstable   | source, all\n rocm-cmake | 5.0-1 | trixie | all\n")
	if len(rows["rocm-cmake"]) != 2 || rows["rocm-cmake"][0].Suite != "unstable" || rows["rocm-cmake"][0].Architectures != "source, all" {
		t.Errorf("%+v", rows)
	}
	pv := parseReverseProvides("Package: awk\nVersions: \n\nReverse Depends: \n  x,awk\nDependencies: \nProvides: \nReverse Provides: \nmawk 1.3.4\ngawk 1:5.2\nmawk 1.3.5\n\n")
	if len(pv) != 2 || pv[0] != "mawk" || pv[1] != "gawk" {
		t.Errorf("%v", pv)
	}
}

func TestBuildPackageInfoResult(t *testing.T) {
	show := "Package: rocm-cmake\nVersion: 6.4.3-2\nArchitecture: all\nMulti-Arch: foreign\nDepends: cmake,\n pkgconf\nSource: rocm-cmake-src (6.4.3-1)\nProvides: x"
	blocks := map[string]block{
		"apt":            {Source: "apt lists"},
		"show:unstable":  {Body: show},
		"virtual:awk":    {Body: "Reverse Provides: \nmawk 1\n\n"},
		"virtual:newpkg": {Body: "Package: newpkg\n"},
		"virtual:nosuch": {},
		"madison":        {Source: "rmadison", Body: " rocm-cmake | 6.4.3-2 | unstable | all\n openbor | 4.0 | new | source\n"},
		"new":            {Source: "new", Body: fixture(t, "new.822")},
	}
	res := buildPackageInfoResult([]string{"rocm-cmake", "awk", "ta-lib", "nosuch"}, blocks, []string{"w"})
	got := map[string]packageEntry{}
	for _, p := range res.Packages {
		got[p.Name] = p
	}
	rc := got["rocm-cmake"]
	if rc.Status != "in-archive" || len(rc.Suites) != 1 || rc.Suites[0].Source != "rocm-cmake-src" || rc.Suites[0].Depends != "cmake, pkgconf" || rc.Suites[0].MultiArch != "foreign" {
		t.Errorf("%+v", rc)
	}
	if got["awk"].Status != "virtual" || got["awk"].ProvidedBy[0] != "mawk" {
		t.Errorf("%+v", got["awk"])
	}
	if got["ta-lib"].Status != "in-new" || got["ta-lib"].New[0].Source != "ta-lib" {
		t.Errorf("%+v", got["ta-lib"])
	}
	if m := buildPackageInfoResult([]string{"zzz-only-in-new"}, map[string]block{"madison": {Body: " zzz-only-in-new | 1 | new | source\n"}}, nil); m.Packages[0].Status != "in-new" {
		t.Errorf("madison new row: %+v", m.Packages[0])
	}
	if got["nosuch"].Status != "not-found" || got["nosuch"].Hint != notFoundHint {
		t.Errorf("%+v", got["nosuch"])
	}
	if res.Source != "apt lists; rmadison; new" || len(res.Warnings) != 1 {
		t.Errorf("source %q warnings %v", res.Source, res.Warnings)
	}
}

func TestPackageInfoSizeLimit(t *testing.T) {
	blocks := map[string]block{}
	var names []string
	var show strings.Builder
	for i := 0; i < 30; i++ {
		n := "pkg" + strings.Repeat("a", i+1)
		names = append(names, n)
		show.WriteString("Package: " + n + "\nVersion: 1\nDepends: " + strings.Repeat("libfoo (>= 1), ", 200) + "\n\n")
	}
	blocks["show:unstable"] = block{Body: show.String()}
	res := buildPackageInfoResult(names, blocks, nil)
	if n := sizeOf(res); n > maxResultBytes || !res.Truncated {
		t.Errorf("size %d truncated=%v", n, res.Truncated)
	}
}

func TestPolicySearchSkipsTableOfContents(t *testing.T) {
	r := asPolicy(t, policyArgs{Doc: "policy", Search: "About this manual"}, "policy.txt", "x")
	if len(r.Matches) == 0 {
		t.Fatal("no matches")
	}
	for _, m := range r.Matches {
		if m.Section == "" {
			t.Errorf("match without a section: %+v", m)
		}
	}
}

func stubTool(t *testing.T, bin, name, script string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(bin, name), []byte("#!/bin/sh\n"+script), 0o755); err != nil {
		t.Fatal(err)
	}
}

func fetchChoice(t *testing.T, installed, candidate, available string) (string, string) {
	t.Helper()
	if _, err := os.Stat("/usr/share/keyrings/debian-archive-keyring.pgp"); err != nil {
		if _, err := os.Stat("/usr/share/keyrings/debian-archive-keyring.gpg"); err != nil {
			t.Skip("no Debian archive keyring on this machine")
		}
	}
	dir := t.TempDir()
	bin := filepath.Join(dir, "bin")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	stubTool(t, bin, "apt-get", `case " $* " in
*" update "*) exit 0 ;;
*" download "*)
	for a in "$@"; do case $a in stubpkg=*) spec=$a ;; esac; done
	ver=${spec#stubpkg=}
	case " $STUB_AVAILABLE " in *" $ver "*) echo "$ver" > "stubpkg_${ver}_all.deb"; exit 0 ;; esac
	echo "E: Can not find version $ver" >&2; exit 100 ;;
esac
`)
	stubTool(t, bin, "apt-cache", `echo "stubpkg:"; echo "  Candidate: $STUB_CANDIDATE"`)
	stubTool(t, bin, "dpkg-deb", `mkdir -p "$3/usr/share/doc/stubpkg"; cp "$2" "$3/usr/share/doc/stubpkg/x.txt"`)
	stubTool(t, bin, "dpkg-query", `[ -n "$STUB_INSTALLED" ] || exit 1
case "$*" in *Status-Abbrev*) echo "ii  $STUB_INSTALLED" ;; *) echo "$STUB_INSTALLED" ;; esac`)
	script := preludeScript + "\n_RESULT=ok\n" + lookupCommonScript + "\nlk_find_doc stubpkg /usr/share/doc/stubpkg/x.txt || { echo \"FAILED: $LK_REASON\"; exit 1; }\necho \"SOURCE=$LK_SOURCE\"\ncat \"$LK_FILE\"\n"
	cmd := exec.Command("sh", "-c", script)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "PATH="+bin+":"+os.Getenv("PATH"), "XDG_CACHE_HOME="+filepath.Join(dir, "cache"),
		"STUB_INSTALLED="+installed, "STUB_CANDIDATE="+candidate, "STUB_AVAILABLE="+available)
	var stdout, stderr strings.Builder
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		t.Fatalf("%v\n%s%s", err, stdout.String(), stderr.String())
	}
	var src string
	for _, l := range strings.Split(stdout.String(), "\n") {
		if strings.HasPrefix(l, "SOURCE=") {
			src = strings.TrimPrefix(l, "SOURCE=")
		}
	}
	if body := stdout.String(); !strings.Contains(body, "\n"+strings.Fields(src)[len(strings.Fields(src))-1]) {
		t.Errorf("extracted file does not carry the chosen version: %q", body)
	}
	return src, stderr.String()
}

func TestFetchVersionChoice(t *testing.T) {
	src, warn := fetchChoice(t, "1.0", "2.0", "1.0 2.0")
	if src != "fetched stubpkg 1.0" || strings.Contains(warn, "ISPKG_WARNING") {
		t.Errorf("installed and in the archive: %q %q", src, warn)
	}
	src, warn = fetchChoice(t, "1.0", "2.0", "2.0")
	if src != "fetched stubpkg 2.0" || !strings.Contains(warn, "the text is from stubpkg 2.0, the builder runs stubpkg 1.0") {
		t.Errorf("installed but gone from the archive: %q %q", src, warn)
	}
	src, warn = fetchChoice(t, "", "2.0", "1.0 2.0")
	if src != "fetched stubpkg 2.0" || strings.Contains(warn, "ISPKG_WARNING") {
		t.Errorf("not installed: %q %q", src, warn)
	}
}
