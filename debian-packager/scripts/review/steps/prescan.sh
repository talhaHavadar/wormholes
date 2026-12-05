# shellcheck shell=sh   # fragment: assembled and run via `sh -c` (see source.go)
ISPKG_DFSG_LICENSES_URL=https://dfsg-new-queue.debian.org/api/licenses

prescan_licence_db() {
	_dir=${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/debian-packager
	_db=$_dir/dfsg-licenses.json
	if [ -s "$_db" ] && [ -n "$(find "$_db" -mmin -1440 2>/dev/null)" ]; then
		echo "$_db"
		return 0
	fi
	if have curl && mkdir -p "$_dir" &&
		curl -fsSL --max-time 30 -o "$_db.tmp.$$" "$ISPKG_DFSG_LICENSES_URL"; then
		mv "$_db.tmp.$$" "$_db"
	else
		rm -f "$_db.tmp.$$"
	fi
	[ -s "$_db" ] && echo "$_db"
	return 0
}

step_prescan() {
	have perl || {
		status skipped
		summary "perl is not installed on the builder"
		notify "The builder has no perl, so review could not scan the tree for prebuilt files and non-free licence wording. Install perl in the builder image."
		return 0
	}
	db=$(prescan_licence_db)
	[ -n "$db" ] || echo "note: the DFSG licence database could not be downloaded from $ISPKG_DFSG_LICENSES_URL; licence identifiers were not checked"
	rc=0
	ISPKG_LICDB="$db" timeout 20m perl - <<'PRESCAN_PL' || rc=$?
use strict;
use warnings;
use utf8;
use File::Find ();

my $HEAD    = 8192;
my $TEXTMAX = 4 << 20;
my $MAXFILES = 200_000;
my $PERKIND = 150;
my $PERFILE = 3;

my %count;
my %hits;
my @notes;
my $files = 0;

sub clean {
    my ($s) = @_;
    $s =~ s/[\x00-\x1f\x7f]/?/g;
    $s = substr($s, 0, 250) . '...' if length($s) > 250;
    return $s;
}

sub add {
    my ($kind, $path, $what) = @_;
    $count{$kind}++;
    push @{ $hits{$kind} }, [ clean($path), clean($what) ]
        if @{ $hits{$kind} // [] } < $PERKIND;
}

my %lic;
my $licdb = $ENV{ISPKG_LICDB} // '';
if ($licdb ne '' && -s $licdb) {
    if (eval { require JSON::PP; 1 }) {
        open(my $fh, '<:raw', $licdb) or die;
        my $j = eval { local $/; JSON::PP->new->decode(<$fh>) } // {};
        for my $r (@{ $j->{licenses} // [] }) {
            next unless $r->{name} && ($r->{status} // '') =~ /^(?:compatible|unsettled|incompatible)$/;
            for my $n ($r->{name}, $r->{display_name}, map { $_->{value} } @{ $r->{aliases} // [] }) {
                next unless defined $n;
                my $k = lc($n =~ s/^\s+|\s+$//gr);
                next if $k eq '';
                $lic{$k} = $r if !$lic{$k} || $k eq lc $r->{name};
            }
        }
        push @notes, 'the licence database had no usable entries' unless %lic;
    } else {
        push @notes, 'JSON::PP is missing, so licence identifiers were not checked';
    }
}

my %zipkind = (
    jar => 'Java archive', war => 'Java archive', ear => 'Java archive',
    aar => 'Android archive', apk => 'Android package', whl => 'Python wheel',
    egg => 'Python egg', nupkg => 'NuGet package', xpi => 'browser extension',
    crx => 'browser extension',
);

sub ext { my ($b) = @_; return $b =~ /\.([^.\/]+)$/ ? lc $1 : '' }

sub zipkind {
    my ($base) = @_;
    my $w = $zipkind{ ext($base) };
    return $w ? ('binary', $w) : ('archive', 'zip archive');
}

sub identify {
    my ($base, $h) = @_;
    my $e = ext($base);
    return ('binary', 'ELF executable, library or object file') if $h =~ /^\x7fELF/;
    if ($h =~ /^MZ/ && length($h) >= 0x40) {
        my $off = unpack('V', substr($h, 0x3c, 4));
        return ('binary', 'Windows executable or DLL')
            if ($off + 4 <= length($h) && substr($h, $off, 4) eq "PE\0\0") || $e eq 'exe' || $e eq 'dll';
    }
    return ('binary', 'Mach-O executable or library') if $h =~ /^(?:\xfe\xed\xfa[\xce\xcf]|[\xce\xcf]\xfa\xed\xfe)/;
    if ($h =~ /^\xca\xfe\xba\xbe/ && length($h) >= 8) {
        return unpack('N', substr($h, 4, 4)) < 45
            ? ('binary', 'Mach-O universal executable or library')
            : ('binary', 'Java class file');
    }
    return ('binary', 'ar archive (static library or .deb)') if $h =~ /^!<arch>\n/;
    return ('binary', 'WebAssembly module') if $h =~ /^\x00asm/;
    return ('binary', 'Android Dalvik bytecode') if $h =~ /^dex\n/;
    return ('binary', 'Emacs Lisp bytecode') if $h =~ /^;ELC/;
    return ('binary', 'Lua bytecode') if $h =~ /^\x1bLua/;
    return ('binary', 'compiled gettext catalogue (.mo)') if $h =~ /^(?:\xde\x12\x04\x95|\x95\x04\x12\xde)/;
    return ('binary', 'Python bytecode') if $e eq 'pyc' || $e eq 'pyo';
    return zipkind($base) if $h =~ /^PK(?:\x03\x04|\x05\x06)/;
    return ('archive', 'gzip-compressed file') if $h =~ /^\x1f\x8b/;
    return ('archive', 'xz-compressed file') if $h =~ /^\xfd7zXZ\x00/;
    return ('archive', 'bzip2-compressed file') if $h =~ /^BZh[1-9]/;
    return ('archive', 'zstd-compressed file') if $h =~ /^\x28\xb5\x2f\xfd/;
    return ('archive', '7-Zip archive') if $h =~ /^7z\xbc\xaf\x27\x1c/;
    return ('archive', 'RAR archive') if $h =~ /^Rar!\x1a\x07/;
    return ('archive', 'tar archive') if length($h) >= 262 && substr($h, 257, 5) eq 'ustar';
    return ('document', 'PDF document') if $h =~ /^%PDF-/;
    return ();
}

sub media {
    my ($base, $h) = @_;
    my $e = ext($base);
    return 1 if $h =~ /^(?:\x89PNG\r\n\x1a\n|\xff\xd8\xff|GIF8[79]a|II\*\x00|MM\x00\*|icns|8BPS|wOFF|wOF2|ttcf|OggS|fLaC|\x89HDF\r\n\x1a\n)/;
    return 1 if $h =~ /^RIFF.{4}(?:WEBP|WAVE|AVI )/s;
    return 1 if length($h) >= 12 && substr($h, 4, 4) eq 'ftyp';
    return 1 if $h =~ /^\x00\x00\x01\x00/ && ($e eq 'ico' || $e eq 'cur');
    return 1 if $h =~ /^BM/ && $e eq 'bmp';
    return 1 if $h =~ /^(?:\x00\x01\x00\x00|OTTO|true)/ && ($e eq 'ttf' || $e eq 'otf');
    return 1 if $h =~ /^ID3/ && $e eq 'mp3';
    return 0;
}

my @phrases = (
    [ 'restricts commercial use',
      qr/\bnon-? ?commercial\b|\bnot for commercial\b|\bcommercial (?:use|purposes|distribution) (?:is|are) (?:not (?:permitted|allowed)|prohibited|forbidden)/i ],
    [ 'limits use to some purposes or users',
      qr/\bfree for (?:personal|private|non-?profit|educational|academic)\b|\bfor (?:personal|private|educational|academic|research|evaluation) (?:use|purposes) only\b|\bonly for (?:personal|private|non-?profit|educational|academic|research) (?:use|purposes)\b/i ],
    [ 'forbids modification',
      qr/\byou (?:may|must|shall) not (?:modify|alter|change)\b|\b(?:software|program|code|source|font|files?|work|library|data|documentation|contents?) (?:may|must|shall) not be (?:modified|altered|changed)\b|\bmodifications? (?:is|are) (?:not (?:permitted|allowed)|prohibited|forbidden)/i ],
    [ 'forbids distribution or sale',
      qr/\byou (?:may|must|shall) not (?:sell|resell|redistribute|distribute)\b|\b(?:software|program|code|source|font|files?|work|library|data|documentation|contents?|it) (?:may|must|shall) not be (?:sold|resold|redistributed|distributed)\b|\bnot for (?:re)?(?:sale|distribution)\b|\bnot to be (?:sold|distributed|redistributed)\b|(?-i:\bDO NOT (?:RE)?DISTRIBUTE\b)/i ],
    [ 'Creative Commons NonCommercial or NoDerivatives',
      qr/\bCC[- ]BY(?:[- ]SA)?[- ]N[CD]\b|creativecommons\.org\/licenses\/by(?:-sa)?-n[cd]/i ],
    [ 'the "Good, not Evil" clause', qr/\bgood,? not evil\b/i ],
    [ 'forbids some fields of use',
      qr/\b(?:may|must|shall) not be used (?:for|in|by)\b[^.]{0,60}\b(?:military|weapons?|evil)\b/i ],
    [ 'source-available licence',
      qr/\bcommons clause\b|\bbusiness source license\b|\bserver side public license\b|\belastic license\b|\bpolyform\b/i ],
    [ 'proprietary licence wording',
      qr/\bproprietary and confidential\b|\bconfidential and proprietary\b|\btrade secrets?\b|\bshareware\b|\bno (?:license|licence|permission) (?:is )?(?:hereby )?granted\b|\bpermission is not granted\b/i ],
);
my $keys = qr/commercial|free for|only|modif|alter|chang|sell|sold|distribut|sale|cc[- ]by|creativecommons|evil|not be used|commons clause|business source|server side public|elastic license|polyform|proprietary|confidential|trade secret|shareware|granted/i;
my $freewording = qr/allowed only for noncommercial distribution and only if you|as a consequence you may not distribute the (?:Program|Library) at all/i;

sub fold {
    my ($t) = @_;
    return $t unless $t =~ /[^\x00-\x7f]/;
    my $u = $t;
    return $t unless utf8::decode($u);
    $u =~ tr/аеорсухіјѕАВЕКМНОРСТХУІЈЅοαικνρτυχεΟΑΒΕΖΗΙΚΜΝΡΤΥΧ/aeopcyxijsABEKMHOPCTXYIJSoaikvptuxeOABEZHIKMNPTYX/;
    $u =~ s/[\x{ff01}-\x{ff5e}]/chr(ord($&) - 0xfee0)/ge;
    $u =~ s/[\x{ad}\x{200b}-\x{200d}\x{2060}\x{feff}]//g;
    $u =~ s/[\x{2010}-\x{2015}\x{2212}\x{fe63}\x{ff0d}]/-/g;
    $u =~ s/[\x{a0}\x{2000}-\x{200a}\x{202f}\x{205f}\x{3000}]/ /g;
    utf8::encode($u);
    return $u;
}

sub phrases {
    my ($rel, $text) = @_;
    return unless $text =~ $keys;
    my $joined = '';
    my @starts;
    for my $line (split /\n/, $text, -1) {
        push @starts, length $joined;
        $line =~ s/^[\s#\/*;!%'"-]*//;
        $joined .= join(' ', split ' ', $line) . ' ';
    }
    my @free;
    while ($joined =~ /$freewording/g) { push @free, [ $-[0], $+[0] ] }
    my @found;
    for my $p (@phrases) {
        my ($what, $re) = @$p;
        my $n = 0;
        while ($joined =~ /$re/g) {
            my ($s, $e) = ($-[0], $+[0]);
            next if grep { $_->[0] <= $s && $e <= $_->[1] } @free;
            push @found, [ $s, $e, $what ];
            last if ++$n >= $PERFILE;
        }
    }
    my $last = -1;
    my $kept = 0;
    for my $f (sort { $a->[0] <=> $b->[0] } @found) {
        my ($s, $e, $what) = @$f;
        my $line = 0;
        $line++ while $line + 1 < @starts && $starts[ $line + 1 ] <= $s;
        next if $line == $last;
        $last = $line;
        my $from = $s > 80 ? $s - 80 : 0;
        my $quote = substr($joined, $from, ($e - $from) + 80);
        add('phrase', $rel . ':' . ($line + 1), "$what: \"$quote\"");
        last if ++$kept >= $PERFILE;
    }
}

sub licences {
    my ($rel, $base, $text) = @_;
    return unless %lic;
    my @stated;
    while ($text =~ /SPDX-License-Identifier:\s*([^*#;"'<>\r\n]+)/g) { push @stated, [ $-[0], $1 ] }
    if ($rel eq 'debian/copyright') {
        while ($text =~ /^License:[ \t]*(\S[^\r\n]*)/mg) { push @stated, [ $-[0], $1 ] }
    }
    if ($base =~ /^(?:package\.json|Cargo\.toml|pyproject\.toml|setup\.cfg)$|\.gemspec$/) {
        while ($text =~ /^\s*(?:"license"|license|s\.license|spec\.license)\s*[:=]\s*(?:\{\s*text\s*=\s*)?["']([^"'\r\n]{1,200})["']/mgi) {
            push @stated, [ $-[0], $1 ];
        }
    }
    my %seen;
    for my $st (@stated) {
        my ($at, $expr) = @$st;
        for my $id (split /\s+(?:or|and|with)\s+|[(),|&]|\s+/i, $expr) {
            next if !defined $id || $id eq '' || length($id) > 100;
            my $r = $lic{ lc $id } or next;
            next if $r->{status} eq 'compatible' || $seen{ $r->{name} }++;
            my $line = 1 + (substr($text, 0, $at) =~ tr/\n//);
            my $note = join(' ', grep { defined && $_ ne '' } $r->{notes}, $r->{detail});
            $note = substr($note, 0, 200) . '...' if length($note) > 200;
            add('licence', "$rel:$line", "$id is $r->{status} in the DFSG licence database" . ($note ne '' ? " ($note)" : ''));
        }
    }
}

sub minified {
    my ($base, $text) = @_;
    return 0 unless ext($base) =~ /^(?:js|mjs|cjs|css)$/;
    return 1 if lc($base) =~ /\.min\./;
    return 0 if length($text) <= 2000;
    my $lines = ($text =~ tr/\n//) + 1;
    my $longest = 0;
    for (split /\n/, $text) { $longest = length if length > $longest }
    return $longest > 1000 && length($text) / $lines > 300;
}

sub blob {
    my ($text) = @_;
    return 0 if length($text) < 4096;
    for my $line (split /\n/, $text) {
        next if length($line) < 4096;
        my $numeric = ($line =~ tr/0-9a-fA-FxX, \t\\{}//);
        return 1 if $numeric / length($line) > 0.9;
    }
    return 0;
}

sub visit {
    my $path = $File::Find::name;
    my $rel = $path =~ s{^\./}{}r;
    my @st = lstat($path);
    return unless @st && -f _;
    if (++$files > $MAXFILES) {
        $File::Find::prune = 1;
        return;
    }
    my $base = $rel =~ s{.*/}{}r;
    open(my $fh, '<:raw', $path) or return;
    my $head = '';
    read($fh, $head, $HEAD);
    my ($kind, $what) = identify($base, $head);
    if (!$kind) {
        my $size = $st[7];
        if ($size >= 22) {
            my $tl = $size < 65557 ? $size : 65557;
            my $tail = '';
            seek($fh, $size - $tl, 0);
            read($fh, $tail, $tl);
            ($kind, $what) = zipkind($base) if index($tail, "PK\x05\x06") >= 0;
        }
        ($kind, $what) = ('document', 'PDF document')
            if !$kind && index(substr($head, 0, 1024), '%PDF-') >= 0;
    }
    if ($kind) {
        add($kind, $rel, $what);
        return;
    }
    my $utf16 = $head =~ /^(?:\xff\xfe|\xfe\xff)/;
    if (!$utf16 && index($head, "\0") >= 0) {
        add('data', $rel, 'binary data of a kind the scan does not recognise') unless media($base, $head);
        return;
    }
    seek($fh, 0, 0);
    my $text = '';
    read($fh, $text, $TEXTMAX);
    if ($utf16) {
        my $u = eval { require Encode; Encode::decode('UTF-16', $text) } // '';
        utf8::encode($u);
        $text = $u;
    }
    if (minified($base, $text)) {
        my $src = $base =~ s/\.min\././ir;
        my $beside = $src ne $base && -f "$File::Find::dir/$src" ? " (possible source beside it: $src)" : '';
        add('minified', $rel, "minified code$beside");
    }
    add('embedded', $rel, 'a line over 4 KiB of numeric literals, likely an embedded binary or generated data; is its source shipped?')
        if !minified($base, $text) && blob($text);
    my $plain = fold($text);
    phrases($rel, $plain);
    licences($rel, $base, $plain);
}

File::Find::find({
    wanted     => \&visit,
    no_chdir   => 1,
    preprocess => sub {
        my $top = $File::Find::dir eq '.';
        return grep { !($_ eq '.git' || $_ eq '.hg' || $_ eq '.bzr' || $_ eq '.svn' || ($top && $_ eq '.pc')) } @_;
    },
}, '.');
push @notes, "stopped after $MAXFILES files" if $files > $MAXFILES;

my @patched;
my $series = -f 'debian/patches/debian.series' ? 'debian/patches/debian.series' : 'debian/patches/series';
if (-f $series && open(my $sf, '<', $series)) {
    while (my $name = <$sf>) {
        $name =~ s/#.*//;
        ($name) = split ' ', $name;
        next unless defined $name && $name ne '' && $name !~ m{(?:^|/)\.\.(?:/|$)};
        open(my $pf, '<', "debian/patches/$name") or next;
        my ($minus, $old, $new) = (undef, 0, 0);
        while (my $l = <$pf>) {
            if ($old > 0 || $new > 0) {
                my $c = substr($l, 0, 1);
                if    ($c eq '-') { $old-- }
                elsif ($c eq '+') { $new-- }
                elsif ($c eq ' ' || $l eq "\n") { $old--; $new-- }
                next;
            }
            if ($l =~ /^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@/) {
                ($old, $new) = ($1 // 1, $2 // 1);
                next;
            }
            if ($l =~ /^--- (\S+)/) { $minus = $1; next }
            if (defined $minus && $l =~ /^\+\+\+ (\S+)/) {
                my $f = $1;
                if ($minus eq '/dev/null') {
                    $f =~ s{^[^/]+/}{};
                    push @patched, clean("$f (from $name)") if @patched < 200;
                }
                undef $minus;
            }
        }
    }
}

my %title = (
    data     => 'unrecognised binary data',
    embedded => 'embedded byte arrays in text files',
    document => 'PDFs (is the source to build them shipped?)',
    archive  => 'archives and compressed files',
    minified => 'minified JavaScript/CSS',
    licence  => 'licences the DFSG licence database does not mark compatible',
    phrase   => 'wording rare in free licences',
    binary   => 'built files (programs, libraries, bytecode)',
);
my @order = qw(data document archive minified embedded licence phrase binary);

if (@patched) {
    print "=== files created by debian/patches (not findings: debian/copyright covers them through the patch's own stanza) ===\n";
    print "$_\n" for @patched;
    print "\n";
}
print "=== note: $_ ===\n" for @notes;
for my $k (@order) {
    next unless $count{$k};
    my $shown = @{ $hits{$k} };
    printf "=== %s (%d%s) ===\n", $title{$k}, $count{$k}, $shown < $count{$k} ? ", first $shown listed" : '';
    my %bydir;
    for my $h (@{ $hits{$k} }) {
        my ($p) = $h->[0] =~ m{^(.*)/} ? ($1) : ('.');
        push @{ $bydir{$p} }, $h;
    }
    for my $d (sort keys %bydir) {
        my @hs = @{ $bydir{$d} };
        if (@hs > 4 && $k ne 'phrase' && $k ne 'licence') {
            my @names = map { $_->[0] =~ s{.*/}{}r } @hs[0 .. 2];
            printf "%s/: %d files, e.g. %s\n", $d, scalar @hs, join(', ', @names);
        } else {
            print "$_->[0]: $_->[1]\n" for @hs;
        }
    }
    print "\n";
}
my $total = 0;
$total += $count{$_} // 0 for @order;
print "=== totals ===\n", join(' ', map { "$_=" . ($count{$_} // 0) } reverse @order), " patched=" . scalar(@patched) . "\n";
exit($total ? 3 : 0);
PRESCAN_PL
	case "$rc" in
	0)
		status ok
		summary "prescan found no built files, embedded byte arrays, minified code, archives or non-free licence wording"
		;;
	3)
		status warn
		summary "prescan flagged files to classify (counts in the totals line at the end)"
		hint "agent: the scan points, it does not decide. For each flagged file, say what it is: a built file or minified code whose source the package lacks, or wording that makes a file non-free, is a blocker; otherwise state why it is fine (source at <path>, test data, the wording is about something else). Files created by debian/patches are covered by the debian/* stanza; do not report them as missing from debian/copyright"
		;;
	124)
		status warn
		summary "prescan timed out after 20m; results above are partial"
		;;
	*)
		status fail
		summary "prescan exited $rc"
		return 1
		;;
	esac
	return 0
}
