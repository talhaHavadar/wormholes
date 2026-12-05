package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/talhaHavadar/interstellar/pkg/wormhole"
)

var (
	//go:embed scripts/lookup/common.sh
	lookupCommonScript string
	//go:embed scripts/lookup/policy.sh
	policyBody string
	//go:embed scripts/lookup/compat.sh
	compatBody string
	//go:embed scripts/lookup/pkginfo.sh
	pkginfoBody string
)

const (
	maxResultBytes   = 28000
	maxSectionBytes  = 12 * 1024
	maxSearchMatches = 40
	maxLineLen       = 240
	maxNames         = 30
)

var (
	policyDocs   = []string{"policy", "upgrading-checklist", "copyright-format", "fhs", "autopkgtest", "perl-policy", "menu-policy", "debconf-spec"}
	sectionRE    = regexp.MustCompile(`^([0-9]{1,3}|[A-Za-z][0-9]{0,3})(\.[0-9]{1,3}){0,4}$`)
	searchRE     = regexp.MustCompile(`^[A-Za-z0-9_.:/+ -]{1,60}$`)
	dhCommandRE  = regexp.MustCompile(`^dh(_[a-z0-9_]{1,40})?$`)
	pkgNameRE    = regexp.MustCompile(`^[a-z0-9][a-z0-9+.-]{0,99}$`)
	compatLineRE = regexp.MustCompile(`(?i)compat|\blevel\b|\bv[0-9]{1,2}\b`)
)

func lookupCommand(body string, args ...string) wormhole.Command {
	argv := []string{"sh", "-c", preludeScript + "\n" + lookupCommonScript + "\n" + body, "debian-packager"}
	return wormhole.Command{Argv: append(argv, args...)}
}

type policyInput struct {
	Doc     string `json:"doc" jsonschema:"which document: policy, upgrading-checklist, copyright-format, fhs, autopkgtest, perl-policy, menu-policy or debconf-spec"`
	Section string `json:"section,omitempty" jsonschema:"section number such as 2.3, 4.9.1 or A10. Returns that section's text, or its subsection list when the text is long"`
	Search  string `json:"search,omitempty" jsonschema:"case-insensitive word or short phrase (max 60 chars, letters digits space and -_.:/+). Returns matching lines with their section numbers. Combined with section, searches only that section"`
}

type compatInput struct {
	Level   int    `json:"level" jsonschema:"the package's debhelper compat level, 5 to 20"`
	Command string `json:"command,omitempty" jsonschema:"optional debhelper command such as dh_auto_test or dh_installsystemd. Adds the lines of its man page that mention compat levels"`
	Search  string `json:"search,omitempty" jsonschema:"optional word. Returns only the changes and man page lines that contain it"`
}

type packageInfoInput struct {
	Names []string `json:"names" jsonschema:"1 to 30 binary or source package names to check"`
}

type policyArgs struct {
	Doc, Section, Search string
}

func validatePolicyInput(in policyInput) (policyArgs, error) {
	a := policyArgs{Doc: in.Doc, Section: strings.TrimSpace(in.Section), Search: strings.TrimSpace(in.Search)}
	ok := false
	for _, d := range policyDocs {
		ok = ok || d == a.Doc
	}
	if !ok {
		return a, fmt.Errorf("doc=%q is not valid. Accepted values: %s", in.Doc, strings.Join(policyDocs, ", "))
	}
	if a.Section != "" && !sectionRE.MatchString(a.Section) {
		return a, fmt.Errorf("section=%q is not valid. Use a number like 2.3, 4.9.1 or A10", in.Section)
	}
	if in.Search != "" && !searchRE.MatchString(a.Search) {
		return a, fmt.Errorf("search=%q is not valid. Use up to 60 letters, digits, spaces or -_.:/+", in.Search)
	}
	a.Section = strings.ToUpper(a.Section)
	return a, nil
}

type compatArgs struct {
	Level           int
	Command, Search string
}

func validateCompatInput(in compatInput) (compatArgs, error) {
	a := compatArgs{Level: in.Level, Command: in.Command, Search: strings.TrimSpace(in.Search)}
	if in.Level < 5 || in.Level > 20 {
		return a, fmt.Errorf("level=%d is not valid. Use an integer from 5 to 20", in.Level)
	}
	if in.Command != "" && !dhCommandRE.MatchString(in.Command) {
		return a, fmt.Errorf("command=%q is not valid. Use dh or a name like dh_auto_test", in.Command)
	}
	if in.Search != "" && !searchRE.MatchString(a.Search) {
		return a, fmt.Errorf("search=%q is not valid. Use up to 60 letters, digits, spaces or -_.:/+", in.Search)
	}
	return a, nil
}

func validatePackageNames(names []string) ([]string, error) {
	if len(names) == 0 {
		return nil, fmt.Errorf("names is required: give 1 to %d package names", maxNames)
	}
	if len(names) > maxNames {
		return nil, fmt.Errorf("names has %d entries, the limit is %d", len(names), maxNames)
	}
	var out []string
	seen := map[string]bool{}
	for _, n := range names {
		if !pkgNameRE.MatchString(n) {
			return nil, fmt.Errorf("name %q is not a valid package name (lowercase letters, digits, + . -, starting with a letter or digit)", n)
		}
		if !seen[n] {
			seen[n] = true
			out = append(out, n)
		}
	}
	return out, nil
}

func runLookup(ctx context.Context, call *wormhole.Call, label string, cmd wormhole.Command) (map[string]block, []string, error) {
	r, err := runnerFor(call, "builder")
	if err != nil {
		return nil, nil, err
	}
	defer r.Close()
	call.Progress(-1, label)
	stop := startHeartbeat(call, label, heartbeatInterval)
	res, err := r.Run(ctx, cmd)
	stop()
	if err != nil {
		return nil, nil, err
	}
	out := combine(res)
	if e := relayError(out); e != nil {
		return nil, nil, e
	}
	blocks := parseBlocks(string(res.Stdout))
	if res.ExitCode != 0 && len(blocks) == 0 {
		return nil, nil, fmt.Errorf("%s failed (exit %d): %s", label, res.ExitCode, tail(out, 15))
	}
	return blocks, warningMarkers(out), nil
}

func policyLookup(ctx context.Context, call *wormhole.Call, in policyInput) (any, error) {
	a, err := validatePolicyInput(in)
	if err != nil {
		return nil, err
	}
	blocks, warns, err := runLookup(ctx, call, "policy lookup", lookupCommand(policyBody, a.Doc))
	if err != nil {
		return nil, err
	}
	return buildPolicyResult(a, blocks["doc"], warns)
}

func debhelperAtCompat(ctx context.Context, call *wormhole.Call, in compatInput) (any, error) {
	a, err := validateCompatInput(in)
	if err != nil {
		return nil, err
	}
	args := []string{strconv.Itoa(a.Level)}
	if a.Command != "" {
		args = append(args, a.Command)
	}
	blocks, warns, err := runLookup(ctx, call, "debhelper compat lookup", lookupCommand(compatBody, args...))
	if err != nil {
		return nil, err
	}
	return buildCompatResult(a, blocks, warns)
}

func packageInfo(ctx context.Context, call *wormhole.Call, in packageInfoInput) (any, error) {
	names, err := validatePackageNames(in.Names)
	if err != nil {
		return nil, err
	}
	blocks, warns, err := runLookup(ctx, call, "package lookup", lookupCommand(pkginfoBody, names...))
	if err != nil {
		return nil, err
	}
	return buildPackageInfoResult(names, blocks, warns), nil
}

type policyMatch struct {
	Section string `json:"section,omitempty"`
	Text    string `json:"text"`
}

type policyResult struct {
	Doc              string        `json:"doc"`
	Source           string        `json:"source"`
	Version          string        `json:"version,omitempty"`
	PolicyVersion    string        `json:"policy_version,omitempty"`
	StandardsVersion string        `json:"standards_version,omitempty"`
	Note             string        `json:"note,omitempty"`
	Section          string        `json:"section,omitempty"`
	Title            string        `json:"title,omitempty"`
	Content          string        `json:"content,omitempty"`
	Subsections      []string      `json:"subsections,omitempty"`
	Matches          []policyMatch `json:"matches,omitempty"`
	TOC              []string      `json:"toc,omitempty"`
	Truncated        bool          `json:"truncated"`
}

var (
	sourceVerRE    = regexp.MustCompile(`^(?:installed|fetched) \S+ (\S+)$`)
	policyVersion  = regexp.MustCompile(`This is Debian Policy version ([0-9.]+), released on (\S+?)\.?$`)
	autopkgtestMsg = "taken from the autopkgtest package's current README.package-tests, not the older copy that debian-policy ships. Section numbers are assigned by this tool from the heading nesting, because the source has none"
)

func clip(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n] + "..."
}

func buildPolicyResult(a policyArgs, b block, warns []string) (any, error) {
	if b.Body == "" {
		return nil, fmt.Errorf("the lookup script returned no text for %s", a.Doc)
	}
	d := parseDocument(b.Body, docStyles[a.Doc])
	res := policyResult{Doc: a.Doc, Source: b.Source, Note: strings.Join(warns, ". ")}
	if m := sourceVerRE.FindStringSubmatch(b.Source); m != nil {
		res.Version = m[1]
	}
	if a.Doc == "autopkgtest" {
		res.Note = strings.TrimSpace(autopkgtestMsg + ". " + res.Note)
	}
	if a.Doc == "policy" {
		for _, ln := range d.Lines[:min(len(d.Lines), 40)] {
			if m := policyVersion.FindStringSubmatch(strings.TrimSpace(ln)); m != nil {
				res.PolicyVersion = strings.TrimSpace(ln)
				parts := strings.Split(m[1], ".")
				res.StandardsVersion = strings.Join(parts[:min(3, len(parts))], ".")
			}
		}
	}
	from, to := 0, len(d.Lines)
	if a.Section != "" {
		i, ok := d.find(a.Section)
		if !ok {
			var tops []string
			for _, h := range d.numbered() {
				if h.Level == 1 {
					tops = append(tops, h.Num)
				}
			}
			return nil, fmt.Errorf("section %s not found in %s. Top-level sections: %s. Call without section for the table of contents", a.Section, a.Doc, strings.Join(tops, ", "))
		}
		h := d.Headings[i]
		res.Section, res.Title = h.Num, h.Title
		from, to = d.span(i)
		if a.Search == "" {
			text := cleanText(d.Lines[from:to])
			if len(text) > maxSectionBytes {
				if kids := d.children(i); len(kids) > 0 {
					for _, k := range kids {
						res.Subsections = append(res.Subsections, k.label())
					}
					res.Note = strings.TrimSpace(res.Note + " The section text is over 12 KB, so its subsections are listed. Ask for one of them by number.")
					return res, nil
				}
				text = clip(text, maxSectionBytes)
				res.Truncated = true
			}
			res.Content = text
			return res, nil
		}
	}
	if a.Search != "" {
		needle := strings.ToLower(a.Search)
		for i := from; i < to && i < len(d.Lines); i++ {
			if !strings.Contains(strings.ToLower(d.Lines[i]), needle) {
				continue
			}
			h := d.sectionAt(i)
			if h == nil {
				continue
			}
			if len(res.Matches) >= maxSearchMatches {
				res.Truncated = true
				break
			}
			res.Matches = append(res.Matches, policyMatch{Section: h.label(), Text: clip(d.Lines[i], maxLineLen)})
		}
		if len(res.Matches) == 0 {
			res.Note = strings.TrimSpace(res.Note + " No line matches the search.")
		}
		return res, nil
	}
	for _, h := range d.numbered() {
		res.TOC = append(res.TOC, h.label())
	}
	for len(res.TOC) > 0 && sizeOf(res) > maxResultBytes {
		res.TOC = res.TOC[:len(res.TOC)-1]
		res.Truncated = true
	}
	return res, nil
}

func sizeOf(v any) int {
	b, _ := json.Marshal(v)
	return len(b)
}

type levelStatus struct {
	Level  int    `json:"level"`
	Status string `json:"status"`
	Note   string `json:"note,omitempty"`
}

type compatChange struct {
	Level   int    `json:"level"`
	Applies bool   `json:"applies"`
	Text    string `json:"text"`
}

type commandLine struct {
	Section string `json:"section,omitempty"`
	Text    string `json:"text"`
}

type compatResult struct {
	Source           string         `json:"source"`
	DebhelperVersion string         `json:"debhelper_version,omitempty"`
	Level            int            `json:"level"`
	LevelStatus      string         `json:"level_status,omitempty"`
	Levels           []levelStatus  `json:"levels"`
	Changes          []compatChange `json:"changes"`
	Command          string         `json:"command,omitempty"`
	CommandSource    string         `json:"command_source,omitempty"`
	CommandLines     []commandLine  `json:"command_lines,omitempty"`
	Notes            []string       `json:"notes,omitempty"`
	Truncated        bool           `json:"truncated"`
}

type compatLevels struct {
	Min, Max, HighestStable, LowestNonDeprecated int
}

func parseCompatLevels(js string) *compatLevels {
	var m map[string]int
	if json.Unmarshal([]byte(js), &m) != nil || m["MAX_COMPAT_LEVEL"] == 0 {
		return nil
	}
	return &compatLevels{Min: m["MIN_COMPAT_LEVEL"], Max: m["MAX_COMPAT_LEVEL"], HighestStable: m["HIGHEST_STABLE_COMPAT_LEVEL"], LowestNonDeprecated: m["LOWEST_NON_DEPRECATED_COMPAT_LEVEL"]}
}

func compatStatus(level int, c *compatLevels, intro string) string {
	low := strings.ToLower(intro)
	switch {
	case c != nil && level < c.Min:
		return "obsolete"
	case strings.Contains(low, "discouraged"):
		return "discouraged"
	case c != nil && level > c.Max:
		return "unknown"
	case c != nil && level > c.HighestStable, strings.Contains(low, "open for development"):
		return "experimental"
	case c != nil && level == c.HighestStable, strings.Contains(low, "recommended"):
		return "recommended"
	case c != nil && level < c.LowestNonDeprecated, strings.Contains(low, "deprecated"):
		return "deprecated"
	}
	return "supported"
}

func buildCompatResult(a compatArgs, blocks map[string]block, warns []string) (any, error) {
	cl, ok := blocks["checklist"]
	if !ok || cl.Body == "" {
		return nil, fmt.Errorf("the lookup script returned no compat checklist")
	}
	res := compatResult{Source: cl.Source, Level: a.Level, DebhelperVersion: strings.TrimSpace(blocks["version"].Body)}
	res.Notes = append(res.Notes, warns...)
	levels := parseChecklist(cl.Body)
	if ob, ok := blocks["obsolete"]; ok {
		levels = append(levels, parseChecklist(ob.Body)...)
		res.Source += "; " + ob.Source + " (obsolete levels)"
	}
	sort.SliceStable(levels, func(i, j int) bool { return levels[i].Level > levels[j].Level })
	if len(levels) == 0 {
		return nil, fmt.Errorf("could not find any compat levels in the checklist from %s", cl.Source)
	}
	var cs *compatLevels
	if lv, ok := blocks["levels"]; ok {
		cs = parseCompatLevels(lv.Body)
	}
	if cs == nil {
		res.Notes = append(res.Notes, "dh_assistant is not available on the builder, so level statuses come from the checklist wording only")
	} else {
		res.Notes = append(res.Notes, "level statuses come from dh_assistant supported-compat-levels on the builder, and discouraged from the checklist wording")
	}
	needle := strings.ToLower(a.Search)
	var applying, later []compatChange
	for _, l := range levels {
		st := compatStatus(l.Level, cs, l.Intro)
		res.Levels = append(res.Levels, levelStatus{Level: l.Level, Status: st, Note: clip(l.Intro, 300)})
		if l.Level == a.Level {
			res.LevelStatus = st
		}
		for _, c := range l.Changes {
			if needle != "" && !strings.Contains(strings.ToLower(c), needle) {
				continue
			}
			if l.Level <= a.Level {
				applying = append(applying, compatChange{l.Level, true, clip(c, 1500)})
			} else {
				later = append(later, compatChange{l.Level, false, clip(c, 160)})
			}
		}
	}
	sort.SliceStable(later, func(i, j int) bool { return later[i].Level < later[j].Level })
	res.Changes = append(applying, later...)
	if res.LevelStatus == "" {
		res.Notes = append(res.Notes, fmt.Sprintf("the checklist has no entry for level %d", a.Level))
	}
	if a.Command != "" {
		res.Command = a.Command
		cmd, ok := blocks["command"]
		if !ok {
			res.Notes = append(res.Notes, fmt.Sprintf("debhelper has no man page for %s", a.Command))
		} else {
			res.CommandSource = cmd.Source
			for _, l := range renderRoff(cmd.Body, true) {
				t := strings.TrimSpace(l.Text)
				hit := compatLineRE.MatchString(t)
				if needle != "" {
					hit = strings.Contains(strings.ToLower(t), needle)
				}
				if !hit || t == "" || t == l.Section {
					continue
				}
				if len(res.CommandLines) >= 40 {
					res.Truncated = true
					break
				}
				res.CommandLines = append(res.CommandLines, commandLine{Section: l.Section, Text: clip(t, maxLineLen)})
			}
			if len(res.CommandLines) == 0 {
				res.Notes = append(res.Notes, fmt.Sprintf("the %s man page has no matching lines", a.Command))
			}
		}
	}
	for len(res.Changes) > 0 && sizeOf(res) > maxResultBytes {
		res.Changes = res.Changes[:len(res.Changes)-1]
		res.Truncated = true
	}
	if needle == "" {
		res.Notes = append(res.Notes, "changes at levels above the requested one have applies=false and are shortened")
	}
	return res, nil
}

type suiteInfo struct {
	Suite        string `json:"suite"`
	Version      string `json:"version"`
	Source       string `json:"source,omitempty"`
	Architecture string `json:"architecture,omitempty"`
	Depends      string `json:"depends,omitempty"`
	Provides     string `json:"provides,omitempty"`
	MultiArch    string `json:"multi_arch,omitempty"`
}

type packageEntry struct {
	Name       string       `json:"name"`
	Status     string       `json:"status"`
	Suites     []suiteInfo  `json:"suites,omitempty"`
	ProvidedBy []string     `json:"provided_by,omitempty"`
	Madison    []madisonRow `json:"madison,omitempty"`
	New        []newEntry   `json:"new,omitempty"`
	Hint       string       `json:"hint,omitempty"`
}

type packageInfoResult struct {
	Source    string         `json:"source"`
	Packages  []packageEntry `json:"packages"`
	Warnings  []string       `json:"warnings,omitempty"`
	Truncated bool           `json:"truncated"`
}

const notFoundHint = "not in unstable/experimental lists, madison or NEW; check for a misspelling before reporting a missing dependency"

func oneLine(s string) string { return strings.Join(strings.Fields(s), " ") }

func buildPackageInfoResult(names []string, blocks map[string]block, warns []string) packageInfoResult {
	res := packageInfoResult{Warnings: warns}
	var srcs []string
	if b, ok := blocks["apt"]; ok {
		srcs = append(srcs, b.Source)
	}
	if b, ok := blocks["madison"]; ok {
		srcs = append(srcs, b.Source)
	}
	var queue []map[string]string
	if b, ok := blocks["new"]; ok {
		srcs = append(srcs, b.Source)
		queue = parseDeb822(b.Body)
	}
	res.Source = strings.Join(srcs, "; ")
	madison := parseMadison(blocks["madison"].Body)
	showStanzas := map[string]map[string]map[string]string{}
	for _, s := range []string{"unstable", "experimental"} {
		showStanzas[s] = map[string]map[string]string{}
		for _, f := range parseDeb822(blocks["show:"+s].Body) {
			if _, dup := showStanzas[s][f["Package"]]; !dup {
				showStanzas[s][f["Package"]] = f
			}
		}
	}
	for _, n := range names {
		e := packageEntry{Name: n, Madison: madison[n], New: newQueueMatches(queue, n)}
		for _, s := range []string{"unstable", "experimental"} {
			f := showStanzas[s][n]
			if f == nil {
				continue
			}
			src := f["Source"]
			if i := strings.Index(src, " "); i > 0 {
				src = src[:i]
			}
			if src == "" {
				src = n
			}
			e.Suites = append(e.Suites, suiteInfo{Suite: s, Version: f["Version"], Source: src, Architecture: f["Architecture"],
				Depends: oneLine(f["Depends"]), Provides: oneLine(f["Provides"]), MultiArch: f["Multi-Arch"]})
		}
		if v, ok := blocks["virtual:"+n]; ok {
			e.ProvidedBy = parseReverseProvides(v.Body)
		}
		inArchive, inNew := len(e.Suites) > 0, len(e.New) > 0
		for _, r := range e.Madison {
			if r.Suite == "new" {
				inNew = true
			} else {
				inArchive = true
			}
		}
		switch {
		case inArchive:
			e.Status = "in-archive"
		case len(e.ProvidedBy) > 0:
			e.Status = "virtual"
		case inNew:
			e.Status = "in-new"
		default:
			e.Status = "not-found"
			e.Hint = notFoundHint
		}
		res.Packages = append(res.Packages, e)
	}
	limitPackageInfo(&res)
	return res
}

func limitPackageInfo(res *packageInfoResult) {
	steps := []struct{ rows, deps, provided int }{{20, 400, 20}, {8, 150, 10}, {3, 0, 5}}
	for _, s := range steps {
		if sizeOf(res) <= maxResultBytes {
			return
		}
		res.Truncated = true
		for i := range res.Packages {
			p := &res.Packages[i]
			if len(p.Madison) > s.rows {
				p.Madison = p.Madison[:s.rows]
			}
			if len(p.ProvidedBy) > s.provided {
				p.ProvidedBy = p.ProvidedBy[:s.provided]
			}
			for j := range p.Suites {
				p.Suites[j].Depends = clip(p.Suites[j].Depends, s.deps)
				if s.deps == 0 {
					p.Suites[j].Depends = ""
				}
			}
		}
	}
}
