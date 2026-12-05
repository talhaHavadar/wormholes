package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const wcChangelog = "foo (%s) unstable; urgency=medium\n\n  * x\n\n -- A <a@example.org>  Mon, 01 Jan 2024 00:00:00 +0000\n"

func wcTree(t *testing.T, version string, files map[string]string) string {
	t.Helper()
	dir := t.TempDir()
	base := map[string]string{"debian/changelog": strings.Replace(wcChangelog, "%s", version, 1)}
	for k, v := range files {
		base[k] = v
	}
	writeFiles(t, dir, base)
	return dir
}

func runWatchConsistency(t *testing.T, dir string) string {
	t.Helper()
	out, _ := runShell(t, dir, "set +e\n"+stepScript(t, "watch_consistency")+"\nstep_watch_consistency")
	return out
}

func wcExpect(t *testing.T, out string, want ...string) {
	t.Helper()
	for _, w := range want {
		if !strings.Contains(out, w) {
			t.Errorf("output lacks %q:\n%s", w, out)
		}
	}
}

func wcCheck(t *testing.T, out, check, want string) {
	t.Helper()
	i := strings.LastIndex(out, "=== watch_consistency ===")
	if i < 0 || !strings.Contains(out[i:], "\n"+check+": "+want+"\n") {
		t.Errorf("summary block lacks %q:\n%s", check+": "+want, out)
	}
}

func wcStatus(t *testing.T, out, want string) {
	t.Helper()
	wcExpect(t, out, "ISPKG_STEP_STATUS: "+want)
}

const wcV4 = "version=4\nopts=\"pgpmode=auto\" https://github.com/foo/bar/tags .*/v?(\\d\\S+)\\.tar\\.gz\n"

func TestWatchConsistencyFormat(t *testing.T) {
	t.Run("v5 ok", func(t *testing.T) {
		out := runWatchConsistency(t, wcTree(t, "1.0-1", map[string]string{
			"debian/watch": "Version: 5\n\nSource: https://example.org/dl/\nMatching-Pattern: foo-(\\d+)\\.tar\\.gz\n",
		}))
		wcStatus(t, out, "ok")
		wcExpect(t, out, "format: version 5", "=== watch_consistency ===")
	})
	t.Run("untrackable", func(t *testing.T) {
		out := runWatchConsistency(t, wcTree(t, "1.0-1", map[string]string{
			"debian/watch": "Version: 5\n\nUntrackable: upstream has no releases\n",
		}))
		wcStatus(t, out, "ok")
		wcExpect(t, out, "Untrackable: upstream has no releases", "signing: skipped")
	})
	t.Run("v4 warns and converts with a stub uscan", func(t *testing.T) {
		bin := t.TempDir()
		stub := "#!/bin/sh\nwhile [ $# -gt 0 ]; do [ \"$1\" = --watchfile ] && f=$2; shift; done\nprintf 'Version: 5\\n\\nTemplate: Github\\n' >\"$f\"\nexit 1\n"
		if err := os.WriteFile(filepath.Join(bin, "uscan"), []byte(stub), 0o755); err != nil {
			t.Fatal(err)
		}
		dir := wcTree(t, "1.0-1", map[string]string{"debian/watch": wcV4})
		out, _ := runShell(t, dir, "set +e\nPATH="+bin+":$PATH\n"+stepScript(t, "watch_consistency")+"\nstep_watch_consistency")
		wcStatus(t, out, "warn")
		wcExpect(t, out, "format: old format, version 4", "Template: Github", "debian/watch is version 4", "minor")
		b, _ := os.ReadFile(filepath.Join(dir, "debian/watch"))
		if string(b) != wcV4 {
			t.Errorf("debian/watch was modified: %q", b)
		}
	})
	t.Run("conversion unavailable", func(t *testing.T) {
		bin := t.TempDir()
		if err := os.WriteFile(filepath.Join(bin, "uscan"), []byte("#!/bin/sh\nexit 1\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		dir := wcTree(t, "1.0-1", map[string]string{"debian/watch": "version=3\nhttps://example.org/ foo-(.*)\\.tar\\.gz\n"})
		out, _ := runShell(t, dir, "set +e\nPATH="+bin+":$PATH\n"+stepScript(t, "watch_consistency")+"\nstep_watch_consistency")
		wcExpect(t, out, "version 3", "could not convert")
	})
	t.Run("unsafe watch is not given to uscan", func(t *testing.T) {
		bin, rec := t.TempDir(), filepath.Join(t.TempDir(), "called")
		stub := "#!/bin/sh\necho called >>" + rec + "\nexit 1\n"
		if err := os.WriteFile(filepath.Join(bin, "uscan"), []byte(stub), 0o755); err != nil {
			t.Fatal(err)
		}
		dir := wcTree(t, "1.0-1", map[string]string{"debian/watch": "version=4\nopts=ctype=\"system(id)\" https://example.org/ x\n"})
		out, _ := runShell(t, dir, "set +e\nPATH="+bin+":$PATH\n"+stepScript(t, "watch_consistency")+"\nstep_watch_consistency")
		wcExpect(t, out, "conversion: skipped", "unsafe")
		if _, err := os.Stat(rec); err == nil {
			t.Error("uscan was called on an unsafe watch file")
		}
	})
}

func TestWatchConsistencyRepack(t *testing.T) {
	needTools(t, "dpkg-parsechangelog")
	cr := func(fe string) string {
		return "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\nSource: https://github.com/foo/bar\n" + fe + "\nFiles: *\nCopyright: x\nLicense: MIT\n"
	}
	tests := []struct {
		name    string
		version string
		fe      string
		watch   string
		status  string
		want    []string
	}{
		{"excluded without suffix", "1.0-1", "Files-Excluded: vendor\n", wcV4, "warn", []string{"has no repack suffix"}},
		{"suffix without repacksuffix", "1.0+dfsg-1", "Files-Excluded: vendor\n", wcV4, "warn", []string{"lacks repacksuffix"}},
		{"suffix with repacksuffix", "1.0+dfsg1-1", "Files-Excluded: vendor\n", "version=4\nopts=\"repacksuffix=+dfsg1\" https://github.com/foo/bar/tags .*\n", "ok", []string{"watch file handles the suffix"}},
		{"suffix with dversionmangle auto", "1:1.0~ds2-1", "Files-Excluded: vendor\n", "version=4\nopts=\"dversionmangle=auto\" https://github.com/foo/bar/tags .*\n", "ok", []string{"handles the suffix"}},
		{"suffix with explicit dversionmangle", "1.0+repack-1", "Files-Excluded: vendor\n", "version=4\nopts=\"dversionmangle=s/\\+repack//\" https://github.com/foo/bar/tags .*\n", "ok", []string{"handles the suffix"}},
		{"v5 Repack-Suffix", "10.2+dfsg-1", "Files-Excluded: vendor\n", "Version: 5\n\nTemplate: GitHub\nOwner: foo\nProject: bar\nRepack-Suffix: +dfsg\n", "ok", []string{"handles the suffix"}},
		{"v5 Dversion_Mangle", "10.2+dfsg-1", "Files-Excluded: vendor\n", "Version: 5\n\nTemplate: GitHub\nOwner: foo\nProject: bar\nDversion_Mangle: auto\n", "ok", []string{"handles the suffix"}},
		{"suffix without excluded", "1.0+ds-1", "", wcV4, "warn", []string{"README.source", "no Files-Excluded"}},
		{"debian only", "1.0-1", "Files-Excluded: debian\n", wcV4, "ok", []string{"only removes upstream debian/"}},
		{"debian glob", "1.0-1", "Files-Excluded: ./debian/*\n", wcV4, "ok", []string{"only removes upstream debian/"}},
		{"debian only with suffix", "1.0+dfsg-1", "Files-Excluded: debian/*\n", wcV4, "warn", []string{"no Files-Excluded"}},
		{"godeps", "1.0+dfsg-1", "Files-Excluded: Godeps/_workspace\n", "version=4\nopts=\"repacksuffix=+dfsg\" https://github.com/foo/bar/tags .*\n", "warn", []string{"stale Godeps/_workspace", "minor"}},
		{"multi-line excluded", "1.0+dfsg-1", "Files-Excluded: a\n b\n", "version=4\nopts=\"repacksuffix=+dfsg\" https://github.com/foo/bar/tags .*\n", "ok", []string{"entries 2"}},
		{"native", "1.0", "", wcV4, "skipped", []string{"repack: skipped"}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			out := runWatchConsistency(t, wcTree(t, tc.version, map[string]string{
				"debian/watch": tc.watch, "debian/copyright": cr(tc.fe),
				"debian/upstream/signing-key.asc": "k",
			}))
			wcCheck(t, out, "repack", tc.status)
			wcExpect(t, out, tc.want...)
		})
	}
}

func TestWatchConsistencySigning(t *testing.T) {
	plain := "version=4\nhttps://github.com/foo/bar/tags .*\n"
	tests := []struct {
		name   string
		watch  string
		files  map[string]string
		status string
		want   []string
	}{
		{"enabled, key missing", wcV4, nil, "warn", []string{"signing-key.asc is missing", "uscan will fail to verify"}},
		{"enabled, key present", wcV4, map[string]string{"debian/upstream/signing-key.asc": "k"}, "ok", []string{"a signing key is present"}},
		{"enabled, pgp key", wcV4, map[string]string{"debian/upstream/signing-key.pgp": "k"}, "ok", []string{"a signing key is present"}},
		{"sigurlmangle", "version=4\nopts=pgpsigurlmangle=s/$/.asc/ https://example.org/x.tar.gz\n", nil, "warn", []string{"signing-key.asc is missing"}},
		{"pgpmode none", "version=4\nopts=pgpmode=none https://example.org/x .*\n", nil, "ok", []string{"does not check signatures"}},
		{"disabled", plain, nil, "ok", []string{"does not check signatures", "add pgpmode=auto or pgpsigurlmangle", "not an issue"}},
		{"v5 Pgp-Mode", "Version: 5\n\nTemplate: GitHub\nOwner: foo\nProject: bar\nPgp-Mode: auto\n", nil, "warn", []string{"signing-key.asc is missing"}},
		{"v5 Pgp-Sig-Url-Mangle", "Version: 5\n\nSource: https://example.org/\nPgp-Sig-Url-Mangle: s/$/.asc/\n", nil, "warn", []string{"signing-key.asc is missing"}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			files := map[string]string{"debian/watch": tc.watch}
			for k, v := range tc.files {
				files[k] = v
			}
			out := runWatchConsistency(t, wcTree(t, "1.0-1", files))
			wcCheck(t, out, "signing", tc.status)
			wcExpect(t, out, tc.want...)
		})
	}
}

func TestWatchConsistencyUpstream(t *testing.T) {
	cr := func(src string) string {
		return "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\n" + src + "\nFiles: *\nCopyright: x\nLicense: MIT\n"
	}
	tests := []struct {
		name   string
		files  map[string]string
		status string
		want   []string
	}{
		{"agree", map[string]string{
			"debian/watch":             "version=4\nhttps://github.com/Foo/Bar/tags .*\n",
			"debian/copyright":         cr("Source: https://github.com/foo/bar.git"),
			"debian/upstream/metadata": "Repository: https://github.com/foo/bar/\nRepository-Browse: https://github.com/foo/bar\n",
		}, "ok", []string{"sources agree on github.com/foo/bar"}},
		{"github template v5 agrees", map[string]string{
			"debian/watch":             "Version: 5\n\nTemplate: GitHub\nOwner: foo\nProject: bar\n",
			"debian/copyright":         cr("Source: https://github.com/foo/bar/releases"),
			"debian/upstream/metadata": "Repository: git@github.com:foo/bar.git\n",
		}, "ok", []string{"sources agree on github.com/foo/bar"}},
		{"v5 Source with api url and query", map[string]string{
			"debian/watch":     "Version: 5\n\nSource: https://api.github.com/repos/ROCm/rocm-systems/releases?per_page=100\nMatching-Pattern: x\n",
			"debian/copyright": cr("Source: https://github.com/ROCm/rocm-systems"),
		}, "ok", []string{"watch=github.com/rocm/rocm-systems", "sources agree"}},
		{"api url agrees", map[string]string{
			"debian/watch":     "version=4\nopts=\"mode=git\" https://api.github.com/repos/foo/bar/releases .*\n",
			"debian/copyright": cr("Source: https://github.com/foo/bar"),
		}, "ok", []string{"sources agree on github.com/foo/bar"}},
		{"gitlab subgroup", map[string]string{
			"debian/watch":     "version=4\nhttps://gitlab.com/grp/sub/proj/-/tags .*\n",
			"debian/copyright": cr("Source: https://gitlab.com/grp/sub/proj.git"),
		}, "ok", []string{"gitlab.com/grp/sub/proj"}},
		{"disagree", map[string]string{
			"debian/watch":             "version=4\nhttps://github.com/foo/bar/tags .*\n",
			"debian/copyright":         cr("Source: https://github.com/foo/baz"),
			"debian/upstream/metadata": "Repository: https://github.com/other/bar\n",
		}, "warn", []string{"projects differ", "watch=github.com/foo/bar", "copyright=github.com/foo/baz", "metadata=github.com/other/bar", "renamed or relocated"}},
		{"missing source named", map[string]string{
			"debian/watch":     "version=4\nhttps://github.com/foo/bar/tags .*\n",
			"debian/copyright": cr("Source: https://github.com/foo/bar"),
		}, "ok", []string{"no forge project from metadata"}},
		{"non forge watch", map[string]string{
			"debian/watch":     "version=4\nhttps://download.example.org/foo/ .*\n",
			"debian/copyright": cr("Source: https://github.com/foo/bar"),
		}, "ok", []string{"watch (not a known forge: download.example.org/foo)", "nothing to compare"}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			out := runWatchConsistency(t, wcTree(t, "1.0-1", tc.files))
			wcExpect(t, out, tc.want...)
			wcCheck(t, out, "upstream", tc.status)
		})
	}
}

func TestWatchConsistencyNoWatch(t *testing.T) {
	out := runWatchConsistency(t, wcTree(t, "1.0-1", nil))
	wcStatus(t, out, "ok")
	wcExpect(t, out, "no debian/watch")
}
