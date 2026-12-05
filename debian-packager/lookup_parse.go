package main

import (
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

type block struct {
	Source string
	Body   string
}

func parseBlocks(out string) map[string]block {
	blocks := map[string]block{}
	var key string
	var body []string
	var src string
	in := false
	for _, ln := range strings.Split(out, "\n") {
		switch {
		case strings.HasPrefix(ln, "ISPKG_BLOCK_BEGIN: "):
			key = strings.TrimSpace(strings.TrimPrefix(ln, "ISPKG_BLOCK_BEGIN: "))
			body, src, in = nil, "", true
		case !in:
		case ln == "ISPKG_BLOCK_END":
			blocks[key] = block{Source: src, Body: strings.TrimRight(strings.Join(body, "\n"), "\n")}
			in = false
		case strings.HasPrefix(ln, "ISPKG_BLOCK_SOURCE: ") && len(body) == 0 && src == "":
			src = strings.TrimSpace(strings.TrimPrefix(ln, "ISPKG_BLOCK_SOURCE: "))
		default:
			body = append(body, ln)
		}
	}
	return blocks
}

func parseDeb822(text string) []map[string]string {
	var stanzas []map[string]string
	cur := map[string]string{}
	last := ""
	flush := func() {
		if len(cur) > 0 {
			stanzas = append(stanzas, cur)
		}
		cur = map[string]string{}
		last = ""
	}
	for _, ln := range strings.Split(text, "\n") {
		switch {
		case strings.TrimSpace(ln) == "":
			flush()
		case (ln[0] == ' ' || ln[0] == '\t') && last != "":
			cur[last] += "\n" + strings.TrimSpace(ln)
		default:
			k, v, ok := strings.Cut(ln, ":")
			if !ok {
				continue
			}
			last = strings.TrimSpace(k)
			cur[last] = strings.TrimSpace(v)
		}
	}
	flush()
	return stanzas
}

type heading struct {
	Num      string
	Title    string
	Level    int
	Line     int
	BodyFrom int
}

type document struct {
	Lines    []string
	Headings []heading
}

const (
	styleSphinx  = "sphinx"
	styleDocbook = "docbook"
	styleRST     = "rst"
)

var docStyles = map[string]string{
	"policy":              styleSphinx,
	"upgrading-checklist": styleSphinx,
	"copyright-format":    styleDocbook,
	"fhs":                 styleDocbook,
	"perl-policy":         styleDocbook,
	"menu-policy":         styleDocbook,
	"debconf-spec":        styleDocbook,
	"autopkgtest":         styleRST,
}

var (
	numberedRE = regexp.MustCompile(`^\s*((?:Chapter|Appendix)\s+)?(\d+|[A-Z])((?:\.\d+)*)\.\s+(\S.*)$`)
	sphinxRE   = regexp.MustCompile(`^(\d+|[A-Z])((?:\.\d+)*)\.\s+(\S.*)$`)
)

func isUnderline(s string) bool {
	if len(s) < 3 || !strings.ContainsRune("=-~^\"'`#*+<>_.:", rune(s[0])) {
		return false
	}
	for i := 1; i < len(s); i++ {
		if s[i] != s[0] {
			return false
		}
	}
	return true
}

func startsUpper(s string) bool {
	r, _ := utf8.DecodeRuneInString(s)
	return !unicode.IsLower(r)
}

// parseDocument finds numbered headings in a plain-text document. Documents
// repeat headings in tables of contents, so the last occurrence of a number
// is the real one.
func parseDocument(text, style string) *document {
	text = strings.ReplaceAll(text, " ", " ")
	text = strings.ReplaceAll(text, "\r", "")
	d := &document{Lines: strings.Split(text, "\n")}
	var hs []heading
	switch style {
	case styleRST:
		hs = rstHeadings(d.Lines)
	case styleSphinx:
		// Policy numbers its appendices from 1 again after the last chapter, so
		// a top-level number that does not grow starts the appendices, cited as A1, A10.
		prevTop, appendix := 0, false
		for i := 0; i+1 < len(d.Lines); i++ {
			m := sphinxRE.FindStringSubmatch(d.Lines[i])
			if m == nil || !isUnderline(d.Lines[i+1]) {
				continue
			}
			num := m[1] + m[2]
			if m[2] == "" {
				if n, err := strconv.Atoi(m[1]); err == nil {
					if n <= prevTop {
						appendix = true
					}
					prevTop = n
				}
			}
			if appendix {
				num = "A" + num
			}
			hs = append(hs, heading{Num: num, Title: strings.TrimSpace(m[3]), Level: strings.Count(m[2], ".") + 1, Line: i, BodyFrom: i + 2})
		}
	default:
		for i, ln := range d.Lines {
			m := numberedRE.FindStringSubmatch(ln)
			if m == nil || len(m[4]) > 120 {
				continue
			}
			prefixed, sub := m[1] != "", m[3] != ""
			indent := len(ln) - len(strings.TrimLeft(ln, " "))
			switch {
			case prefixed:
			case sub:
				if !startsUpper(m[4]) {
					continue
				}
			default:
				if indent != 0 || len(m[2]) > 3 || m[2][0] < '0' || m[2][0] > '9' || !startsUpper(m[4]) {
					continue
				}
			}
			hs = append(hs, heading{Num: m[2] + m[3], Title: strings.TrimSpace(m[4]), Level: strings.Count(m[3], ".") + 1, Line: i, BodyFrom: i + 1})
		}
	}
	last := map[string]int{}
	for i, h := range hs {
		last[h.Num] = i
	}
	for i, h := range hs {
		if last[h.Num] == i {
			d.Headings = append(d.Headings, h)
		}
	}
	sort.SliceStable(d.Headings, func(a, b int) bool { return d.Headings[a].Line < d.Headings[b].Line })
	return d
}

// rstHeadings numbers reStructuredText headings by nesting, since the source
// has no section numbers. The first heading is the document title.
func rstHeadings(lines []string) []heading {
	var hs []heading
	levelOf := map[byte]int{}
	for i := 0; i+1 < len(lines); i++ {
		t := lines[i]
		if strings.TrimSpace(t) == "" || t[0] == ' ' || !isUnderline(lines[i+1]) {
			continue
		}
		if i > 0 && isUnderline(lines[i-1]) {
			continue
		}
		if utf8.RuneCountInString(lines[i+1]) < utf8.RuneCountInString(t) {
			continue
		}
		c := lines[i+1][0]
		if len(hs) == 0 {
			levelOf[c] = 0
			hs = append(hs, heading{Num: "", Title: strings.TrimSpace(t), Level: 0, Line: i, BodyFrom: i + 2})
			continue
		}
		lvl, ok := levelOf[c]
		if !ok {
			lvl = len(levelOf)
			levelOf[c] = lvl
		}
		hs = append(hs, heading{Title: strings.TrimSpace(t), Level: lvl, Line: i, BodyFrom: i + 2})
	}
	cnt := make([]int, 8)
	for i := range hs {
		l := hs[i].Level
		if l == 0 {
			continue
		}
		cnt[l]++
		for j := l + 1; j < len(cnt); j++ {
			cnt[j] = 0
		}
		parts := make([]string, l)
		for j := 1; j <= l; j++ {
			parts[j-1] = strconv.Itoa(cnt[j])
		}
		hs[i].Num = strings.Join(parts, ".")
	}
	return hs
}

func (d *document) numbered() []heading {
	var out []heading
	for _, h := range d.Headings {
		if h.Num != "" {
			out = append(out, h)
		}
	}
	return out
}

func (d *document) find(num string) (int, bool) {
	for i, h := range d.Headings {
		if strings.EqualFold(h.Num, num) {
			return i, true
		}
	}
	return 0, false
}

func (d *document) span(i int) (from, to int) {
	h := d.Headings[i]
	to = len(d.Lines)
	for _, n := range d.Headings[i+1:] {
		if n.Level <= h.Level {
			to = n.Line
			break
		}
	}
	return h.BodyFrom, to
}

func (d *document) children(i int) []heading {
	h := d.Headings[i]
	var out []heading
	for _, n := range d.Headings[i+1:] {
		if n.Level <= h.Level {
			break
		}
		if n.Level == h.Level+1 {
			out = append(out, n)
		}
	}
	return out
}

func (d *document) sectionAt(line int) *heading {
	var cur *heading
	for i := range d.Headings {
		if d.Headings[i].Line > line {
			break
		}
		if d.Headings[i].Num != "" {
			cur = &d.Headings[i]
		}
	}
	return cur
}

func cleanText(lines []string) string {
	var out []string
	blank := 0
	for _, l := range lines {
		l = strings.TrimRight(l, " \t")
		if l == "" {
			blank++
			if blank > 1 {
				continue
			}
		} else {
			blank = 0
		}
		out = append(out, l)
	}
	return strings.Trim(strings.Join(out, "\n"), "\n")
}

func (h heading) label() string {
	if h.Num == "" {
		return h.Title
	}
	return h.Num + " " + h.Title
}

type roffLine struct {
	Section string
	Text    string
}

var roffGlyphs = map[string]string{
	"em": "--", "en": "-", "aq": "'", "cq": "'", "oq": "'", "lq": `"`, "rq": `"`, "dq": `"`,
	"bu": "*", "co": "(C)", "ha": "^", "ti": "~", "ga": "`", "hy": "-", "mi": "-", "+-": "+/-",
	"->": "->", "<-": "<-", "=>": "=>", "rg": "(R)", "tm": "(TM)", "aa": "'", "sl": "/", "ba": "|",
	"ss": "ss", "ru": "_", "lB": "[", "rB": "]", "or": "|",
}

var roffStrings = map[string]string{
	`L"`: `"`, `R"`: `"`, "C`": "", "C'": "", "Aq": "'", "L": `"`, "R": `"`,
}

func roffEscapes(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] != '\\' || i+1 >= len(s) {
			b.WriteByte(s[i])
			continue
		}
		n := s[i+1]
		rest := s[i+2:]
		switch n {
		case 'f':
			switch {
			case strings.HasPrefix(rest, "("):
				i += 4
			case strings.HasPrefix(rest, "["):
				if j := strings.IndexByte(rest, ']'); j >= 0 {
					i += 2 + j + 1 - 1
				}
			default:
				i += 2
			}
		case '-':
			b.WriteByte('-')
			i++
		case '&', '|', '^', '/', ',', '%', 'c':
			i++
		case ' ', '~', '0':
			b.WriteByte(' ')
			i++
		case 'e', '\\':
			b.WriteByte('\\')
			i++
		case '\'', '`':
			b.WriteByte(n)
			i++
		case '"':
			return b.String()
		case '(':
			if len(rest) >= 2 {
				b.WriteString(roffGlyphs[rest[:2]])
				i += 3
			} else {
				i++
			}
		case '[':
			if j := strings.IndexByte(rest, ']'); j >= 0 {
				b.WriteString(roffGlyphs[rest[:j]])
				i += 2 + j
			} else {
				i++
			}
		case '*':
			switch {
			case strings.HasPrefix(rest, "(") && len(rest) >= 3:
				b.WriteString(roffStrings[rest[1:3]])
				i += 4
			case strings.HasPrefix(rest, "[") && strings.IndexByte(rest, ']') > 0:
				j := strings.IndexByte(rest, ']')
				b.WriteString(roffStrings[rest[1:j]])
				i += 2 + j
			case len(rest) >= 1:
				b.WriteString(roffStrings[rest[:1]])
				i += 2
			}
		case 'n':
			switch {
			case strings.HasPrefix(rest, "(") && len(rest) >= 3:
				i += 4
			case strings.HasPrefix(rest, "[") && strings.IndexByte(rest, ']') > 0:
				i += 2 + strings.IndexByte(rest, ']')
			default:
				i += 2
			}
		case 's':
			j := 0
			for j < len(rest) && (rest[j] == '+' || rest[j] == '-' || (rest[j] >= '0' && rest[j] <= '9')) {
				j++
			}
			i += 1 + j
		default:
			b.WriteByte(n)
			i++
		}
	}
	return b.String()
}

func splitRequest(ln string) (string, []string) {
	body := strings.TrimLeft(ln[1:], " \t")
	name := body
	rest := ""
	if i := strings.IndexAny(body, " \t"); i >= 0 {
		name, rest = body[:i], body[i+1:]
	}
	var args []string
	var cur strings.Builder
	inQ, has := false, false
	for i := 0; i < len(rest); i++ {
		c := rest[i]
		switch {
		case c == '"' && inQ && i+1 < len(rest) && rest[i+1] == '"':
			cur.WriteByte('"')
			i++
		case c == '"':
			inQ, has = !inQ, true
		case (c == ' ' || c == '\t') && !inQ:
			if has || cur.Len() > 0 {
				args = append(args, cur.String())
			}
			cur.Reset()
			has = false
		default:
			cur.WriteByte(c)
		}
	}
	if has || cur.Len() > 0 {
		args = append(args, cur.String())
	}
	return name, args
}

// renderRoff converts man(7) source to plain text lines, each tagged with the
// section it belongs to. It does not wrap or justify, because the sources are
// already wrapped. With skipPreamble, everything before the first .SH is
// dropped (the macro definitions Pod::Man writes).
func renderRoff(raw string, skipPreamble bool) []roffLine {
	var out []roffLine
	section := ""
	started := !skipPreamble
	skipMacro := false
	prefix := ""
	emit := func(t string) { out = append(out, roffLine{section, t}) }
	blank := func() {
		if len(out) > 0 && out[len(out)-1].Text != "" {
			emit("")
		}
	}
	text := func(t string) {
		emit(prefix + t)
		prefix = ""
	}
	for _, ln := range strings.Split(raw, "\n") {
		if skipMacro {
			if ln == ".." {
				skipMacro = false
			}
			continue
		}
		if strings.HasPrefix(ln, `.\"`) || strings.HasPrefix(ln, `'\"`) {
			continue
		}
		if len(ln) > 0 && (ln[0] == '.' || ln[0] == '\'') {
			name, args := splitRequest(ln)
			clean := make([]string, len(args))
			for i, a := range args {
				clean[i] = roffEscapes(a)
			}
			switch name {
			case "de", "de1", "am":
				skipMacro = true
			case "SH", "SS":
				started = true
				section = strings.TrimSpace(strings.Join(clean, " "))
				blank()
				emit(section)
			case "PP", "P", "LP", "Sp", "sp", "TP":
				if started {
					blank()
				}
			case "IP":
				if !started {
					continue
				}
				blank()
				if len(clean) > 0 {
					tag := clean[0]
					if tag == "-" || tag == "*" || tag == "" {
						tag = "-"
					}
					prefix = tag + " "
				}
			case "B", "I", "SB", "SM":
				if started {
					text(strings.Join(clean, " "))
				}
			case "BR", "IR", "RB", "RI", "BI", "IB":
				if started {
					text(strings.Join(clean, ""))
				}
			}
			continue
		}
		if !started {
			continue
		}
		t := roffEscapes(ln)
		if strings.TrimSpace(t) == "" {
			blank()
			continue
		}
		text(t)
	}
	return out
}

func roffPlain(lines []roffLine) string {
	t := make([]string, len(lines))
	for i, l := range lines {
		t[i] = l.Text
	}
	return cleanText(t)
}

type checklistLevel struct {
	Level   int
	Intro   string
	Changes []string
}

var (
	levelIPRE     = regexp.MustCompile(`^\.IP "?v(\d+)"?(\s|$)`)
	itemIPRE      = regexp.MustCompile(`^\.IP "?(\\-|\\\(bu|\\\(\*\*)"?(\s|$)`)
	changesRE     = regexp.MustCompile(`^Changes from v\d+ are:$`)
	roffSectionRE = regexp.MustCompile(`^\.SH\b`)
)

func parseChecklist(raw string) []checklistLevel {
	type piece struct {
		level  int
		change bool
		lines  []string
	}
	var pieces []piece
	started := false
	for _, ln := range strings.Split(raw, "\n") {
		if m := levelIPRE.FindStringSubmatch(ln); m != nil {
			n, _ := strconv.Atoi(m[1])
			pieces = append(pieces, piece{level: n})
			started = true
			continue
		}
		if !started {
			continue
		}
		if roffSectionRE.MatchString(ln) {
			started = false
			continue
		}
		last := &pieces[len(pieces)-1]
		if itemIPRE.MatchString(ln) {
			pieces = append(pieces, piece{level: last.level, change: true})
			continue
		}
		last.lines = append(last.lines, ln)
	}
	var out []checklistLevel
	for _, p := range pieces {
		txt := roffPlain(renderRoff(strings.Join(p.lines, "\n"), false))
		if !p.change {
			var keep []string
			for _, l := range strings.Split(txt, "\n") {
				if !changesRE.MatchString(strings.TrimSpace(l)) {
					keep = append(keep, l)
				}
			}
			out = append(out, checklistLevel{Level: p.level, Intro: cleanText(keep)})
		} else if txt != "" {
			out[len(out)-1].Changes = append(out[len(out)-1].Changes, txt)
		}
	}
	return out
}

type newEntry struct {
	Source        string `json:"source"`
	Binaries      string `json:"binaries,omitempty"`
	Version       string `json:"version"`
	Architectures string `json:"architectures,omitempty"`
	Queue         string `json:"queue,omitempty"`
	Age           string `json:"age,omitempty"`
	Distribution  string `json:"distribution,omitempty"`
}

func newQueueMatches(stanzas []map[string]string, name string) []newEntry {
	var out []newEntry
	for _, s := range stanzas {
		hit := s["Source"] == name
		for _, b := range strings.Split(s["Binary"], ",") {
			if strings.TrimSpace(b) == name {
				hit = true
			}
		}
		if hit {
			out = append(out, newEntry{
				Source: s["Source"], Binaries: strings.Join(strings.Fields(strings.ReplaceAll(s["Binary"], "\n", " ")), " "),
				Version: s["Version"], Architectures: s["Architectures"], Queue: s["Queue"],
				Age: s["Age"], Distribution: s["Distribution"],
			})
		}
	}
	return out
}

type madisonRow struct {
	Package       string `json:"package"`
	Version       string `json:"version"`
	Suite         string `json:"suite"`
	Architectures string `json:"architectures"`
}

func parseMadison(text string) map[string][]madisonRow {
	rows := map[string][]madisonRow{}
	for _, ln := range strings.Split(text, "\n") {
		f := strings.Split(ln, "|")
		if len(f) < 4 {
			continue
		}
		r := madisonRow{strings.TrimSpace(f[0]), strings.TrimSpace(f[1]), strings.TrimSpace(f[2]), strings.TrimSpace(f[3])}
		rows[r.Package] = append(rows[r.Package], r)
	}
	return rows
}

func parseReverseProvides(text string) []string {
	var out []string
	seen := map[string]bool{}
	in := false
	for _, ln := range strings.Split(text, "\n") {
		switch {
		case strings.HasPrefix(ln, "Reverse Provides:"):
			in = true
		case !in:
		case strings.TrimSpace(ln) == "":
			return out
		default:
			if f := strings.Fields(ln); len(f) > 0 && !seen[f[0]] {
				seen[f[0]] = true
				out = append(out, f[0])
			}
		}
	}
	return out
}
