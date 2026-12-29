#!/bin/sh
# Checks what `blood check` must refuse of a secret's bytes (`src/secret.blood`) and of what the window records of itself
# (`src/trace.blood`), then searches the sources for what it accepts.
#
# Each `*.blood` here is one mistake. It is checked alone, as one more file of a copy of this package, and must be
# refused exactly once: with the kind its first line ends on and, when its second line is `/// expect: TEXT`, with
# TEXT in the refusal. The copy is checked without any of them before and after, and must be accepted both times, so
# a refusal is the fixture's own. `package.blood` keeps these files out of the package (`unloaded`).
#
# There are ways to those bytes that the compiler accepts. The text of every `.blood` file that Blood loads from this
# package is searched for the ones that are known: `@rules` below has each, with the files that may hold it. Files named
# `*_tests.blood` and unloaded live E2E probe files under `e2e/*.blood`, which no build takes, are held to the first two
# rules alone. This says where such code is written. It
# does not say that there is no other way, nor what the files that may hold it do with the bytes. Whether a job is of a
# preview's key is known only when its answer is read: `ravine.presenter.read` refuses that one then, and
# `src/secret_tests.blood` checks that it does.
#
#   ui-blood/refusals/check.sh [path/to/blood]
set -u
unset CDPATH BLOOD_DB
BLOOD_DAEMON=0
export BLOOD_DAEMON
script_dir=$(dirname -- "$0") || exit 1
here=$(cd -- "$script_dir" && pwd -P) || exit 1
pkg=$(cd -- "$here/.." && pwd -P) || exit 1
tmp=$(mktemp -d) || exit 1
[ -n "$tmp" ] || exit 1
cleanup() { [ -n "${tmp:-}" ] && rm -rf -- "$tmp"; }
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT
trap 'cleanup; trap - EXIT; exit 143' TERM

# The copy: the manifest, the lock, the sources, and the fixtures where the manifest leaves them out. Tests are not
# copied: no fixture reads them.
ws="$tmp/ravine"
probe="$ws/src/zz_refusal_probe.blood"
mkdir -p -- "$ws/src" "$ws/refusals" "$ws/e2e" || exit 1
cp -- "$pkg/package.blood" "$pkg/package.lock" "$ws/" || exit 1
cp -- "$here"/*.blood "$ws/refusals/" || exit 1
if [ -d "$pkg/e2e" ]; then
    cp -- "$pkg/e2e"/*.blood "$ws/e2e/" || exit 1
fi
for f in "$pkg"/src/*.blood; do
    case "$f" in
        *_tests.blood | */zz_refusal_probe.blood) continue ;;
    esac
    cp -- "$f" "$ws/src/" || exit 1
done

fail=0
checked=0

blood=$(BLOOD="${1:-${BLOOD:-}}" "$pkg/../tools/ci/install-blood.sh" --prepare "$tmp" --print-blood) || exit 2
export BLOOD_STD_STORE="$tmp/std-store" BLOOD_PKG_CACHE="$tmp/pkg-cache"

# Runs `blood check` on the copy: sets `out` and `rc`.
check_copy() {
    rc=0
    out=$(cd -- "$ws" && "$blood" --db "$tmp/db" --color never check . 2>&1) || rc=$?
}

# The copy as it is must be accepted. $1 says when.
accepted() {
    check_copy
    if [ "$rc" -ne 0 ]; then
        printf 'FAIL: the package is refused %s\n' "$1"
        printf '%s\n' "$out" | head -n 8
        fail=1
        return 1
    fi
}

# One fixture's verdict: $1 its name, $2 the kind, $3 the text expected or nothing.
verdict() {
    if [ "$rc" -eq 0 ]; then
        printf 'FAIL %s: accepted\n' "$1"
        return 1
    fi
    if [ "$rc" -ne 1 ]; then
        printf 'FAIL %s: the compiler exited %s\n' "$1" "$rc"
        printf '%s\n' "$out" | head -n 5
        return 1
    fi
    if printf '%s\n' "$out" | grep -q '^blood trap:'; then
        printf 'FAIL %s: the compiler trapped\n' "$1"
        printf '%s\n' "$out" | grep '^blood trap:'
        return 1
    fi
    stages=$(printf '%s\n' "$out" | grep -E '^\[[a-z_][a-z_]*\] ')
    errors=$(printf '%s\n' "$out" | grep '^error:' | grep -Fxv 'error: 1 definition(s) refused')
    if [ -n "$errors" ]; then
        printf 'FAIL %s: an error that is no refusal\n' "$1"
        printf '%s\n' "$errors"
        return 1
    fi
    count=$(printf '%s\n' "$stages" | grep -c .)
    if [ "$count" -ne 1 ]; then
        printf 'FAIL %s: expected 1 refusal, got %s\n' "$1" "$count"
        printf '%s\n' "$stages"
        return 1
    fi
    if ! printf '%s\n' "$stages" | grep -Eq "^\[[a-z_][a-z_]*\] rejected $2([^a-z0-9_]|\$)"; then
        printf 'FAIL %s: wanted %s\n' "$1" "$2"
        printf '%s\n' "$stages"
        return 1
    fi
    if [ -n "$3" ] && ! printf '%s\n' "$stages" | grep -Fq -- "$3"; then
        printf "FAIL %s: wanted a refusal that says '%s'\n" "$1" "$3"
        printf '%s\n' "$stages"
        return 1
    fi
    printf 'ok   %s: %s\n' "$1" "$2"
}

accepted 'before any fixture' || exit 1
for f in "$here"/*.blood; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    name=$(basename -- "$f" .blood) || exit 1
    checked=$((checked + 1))
    kind=$(sed -n '1s/.*: \([a-z0-9_][a-z0-9_]*\)\.$/\1/p' "$f")
    if [ -z "$kind" ]; then
        printf 'FAIL %s: first line names no refusal kind\n' "$name"
        fail=1
        continue
    fi
    expect=$(sed -n '2s|^/// expect: \(.*\)$|\1|p' "$f")
    cp -- "$f" "$probe" || exit 1
    check_copy
    rm -f -- "$probe"
    verdict "$name" "$kind" "$expect" || fail=1
done
if [ "$checked" -eq 0 ]; then
    echo 'FAIL: no refusal fixtures found'
    fail=1
fi
accepted 'after the fixtures' || true

# What the compiler accepts, searched for in the sources. A rule is a name, what its text is, whether tests may hold it,
# and the files that may. The mistakes after the rules are searched first: each must be found, by the rule it is for alone.
perl - "$pkg" <<'EOF' || fail=1
use strict;
use warnings;
use File::Find;

# A name goes on over the end of a line and past a comment, and `r#` may stand before a word of it.
my $gap = qr{(?:\s|//[^\n]*(?:\n|\z))*};
my $dot = qr{$gap\.$gap(?:r\#)?};
my $secret_ns = qr{\b(?:r\#)?ravine${dot}secret\b};
my $items = qr{\b(?:fn|layer|trait|service|struct|enum|bundle|const|type)\b};
my ($app, $fakes, $jobs, $main, $presenter, $secret, $trace) = map { "src/$_.blood" } qw(app fakes jobs main presenter secret trace);
my @rules = (
    # It alone opens and makes a `SecretBytes`. A definition is of it by its own full name too, in any namespace.
    ['namespace ravine.secret', qr{\bnamespace\b$gap$secret_ns(?!\.)}, 0, $secret],
    ['definition in ravine.secret', qr{$items$gap$secret_ns$dot}, 0, $secret],
    # Its boxes take a linear value and are plain numbers: one that is forgotten is a secret that nothing wipes.
    ['std.hot', qr{\bstd${dot}hot\b}, 1],
    ['plain bytes of a secret', qr{\b(?:secret_take|read_preview_key|preview_open)\b}, 1, $presenter, $fakes, $secret],
    # The text of any answer, a job's among them.
    ['raw answer', qr{\bread_into\b|\bjob_result\b}, 1, $presenter, $fakes],
    ['JobResult', qr{\bJobResult\b}, 1, $presenter, $fakes, $jobs],
    # The C functions under the services, and any that a file declares for itself.
    ['C functions', qr{\b(?:PresenterSys|MacSys|HotSys)\b}, 1, $presenter],
    ['extern', qr{\bextern\b}, 1, $presenter],
    # The bytes given with an action may be a secret's. `%no_secret` has the files that may give none.
    ['secret of an action', qr{(?:\b(?:presenter|PresenterApi|PresenterSys)$dot|(?<![\w.]))act$gap(?=(?:\)$gap)*\()}, 1, $presenter, $fakes, $secret],
    # The recorder takes any bytes. `ravine.trace` alone writes them, from events that hold no text.
    ['bytes to the recorder', qr{\btrace_(?:event|state)\b}, 1, $presenter, $fakes, $trace],
    # A fixed array copies, so the compiler takes one in an event, and numbers in a row hold a text as well as a `str`
    # does. The two tables of what is broken are of its own closed kinds.
    ['fixed array in a trace', qr{\[(?!\s*(?:InvariantTag|Judged)\b)[^\[\]]*;}, 0],
    # What is kept for a dump need not copy, so the compiler takes a text there. Only what is written out is one, `out`.
    ['text in a trace', qr{\bstr\b|\b(?!out\b)\w+\s*:[^,;(){}=\n]*\bBytes\b|\bVec\s*<\s*(?:[iuf][0-9]+|[iu]size|bool|char)\b}, 0],
);
# A rule that is about the code of one file alone: neither its comments nor its texts are searched.
my %only = ('fixed array in a trace' => $trace, 'text in a trace' => $trace);
my %no_secret = map { $_ => 1 } $app, $jobs;
my $arguments = qr{(?<given>\((?:[^()]++|(?&given))*\))};
my $binds_none = qr{\bfor\b$gap(?:mut\b$gap)?(?:\([^)]*?\b)?(?:r\#)?none\b};
my $other_none = qr{\bnone$gap(?::(?!\s*\[u8; 0\]\s*=\s*\[\])|=)|$binds_none};

# `$text` with its texts and its comments blank, and everything else where it was.
sub bare {
    my ($text) = @_;
    $text =~ s{"(?:[^"\\]|\\.)*"|//[^\n]*}{$& =~ s/[^\n]/ /gr}ges;
    return $text;
}

# Each place of `$text`, the file `$path`, that breaks a rule: the rule, the line and the words.
sub broken {
    my ($path, $written) = @_;
    (my $text = $written) =~ s/\\u\{([0-9a-fA-F]{1,6})\}/chr(hex($1))/ge;
    my @found;
    for my $rule (@rules) {
        my ($name, $what, $tests_may, @may) = @$rule;
        # main wires the services into the host. Only presenter can call their methods.
        $what = qr{\b(?:PresenterSys|MacSys|HotSys)$dot} if $path eq $main && $name eq 'C functions';
        next if $only{$name} && $path ne $only{$name};
        next if ($tests_may && ($path =~ /_tests\.blood\z/ || $path =~ m{\Ae2e/})) || grep { $_ eq $path } @may;
        my $source = $only{$name} ? $written : $text;
        my $searched = $only{$name} ? bare($source) : $source;
        while ($searched =~ /$what/g) {
            my ($from, $to) = ($-[0], $+[0]);
            if ($name eq 'secret of an action' && $no_secret{$path} && $searched !~ $other_none) {
                pos($searched) = $to;
                my $gives_none = $searched =~ /\G$arguments/gc && $+{given} =~ /,\s*mut none\s*\)\z/;
                pos($searched) = $to;
                next if $gives_none;
            }
            my $words = substr($source, $from, $to - $from) =~ s/\s+/ /gr;
            push @found, [$name, 1 + (substr($source, 0, $from) =~ tr/\n//), $words];
        }
    }
    return @found;
}

my $failed = 0;
my $peek = "SecretBytes.peek(move s: ravine.secret.SecretBytes)";
my @mistakes = (
    ['namespace ravine.secret', 'src/a.blood', "namespace ravine.secret\n"],
    ['namespace ravine.secret', 'extra/a.blood', "namespace ravine.attack; namespace ravine.secret\n"],
    ['namespace ravine.secret', 'a.blood', "namespace // of\n  ravine\n  .r#secret\n"],
    ['namespace ravine.secret', 'src/secret_tests.blood', "namespace ravine.secret\n"],
    ['definition in ravine.secret', 'dist/a.blood', "namespace ravine.attack\npub fn ravine.secret.$peek {}\n"],
    ['definition in ravine.secret', 'src/a_tests.blood', "pub layer ravine.secret.Peek: Service {}\n"],
    ['std.hot', 'src/app.blood', "match std.hot.try_box_new(move s) {}\n"],
    ['std.hot', 'src/secret.blood', "std\n    .r#hot.try_box_new(move s)\n"],
    ['plain bytes of a secret', 'src/app.blood', "ravine.presenter.MacShellApi.secret_take(host, mut out)\n"],
    ['plain bytes of a secret', 'extra/a.blood', "ravine.presenter.read_preview_key (job, mut key, mut scratch)\n"],
    ['raw answer', 'src/jobs.blood', "ravine.presenter.PresenterApi.read_into(query, mut scratch)\n"],
    ['raw answer', 'src/reads.blood', "let query = \"{\\\"kind\\\":\\\"job_result\\\"}\"\n"],
    ['JobResult', 'src/reads.blood', "got<ravine.presenter.JobResult>(query, mut scratch)\n"],
    ['JobResult', 'src/app.blood', "got<Mine>(.JobResult(ravine.presenter.JobQuery { id }), mut scratch)\n"],
    ['C functions', 'src/jobs.blood', "ravine.presenter.PresenterSys.read(p, query, mut out, mut len)\n"],
    ['C functions', 'src/jobs.blood', "ravine.presenter.HotSys.poll_cmd()\n"],
    ['extern', 'src/fakes.blood', "pub extern service Mine { fn take(host: u64) = \"ravine_\\u{6d}ac_secret_take\" }\n"],
    ['secret of an action', 'src/panels.blood', "ravine.presenter.act(action, mut none)\n"],
    ['secret of an action', 'src/a.blood', "namespace ravine.presenter\npub fn send(mut s: [u8]) { act(it, mut s) }\n"],
    ['secret of an action', 'src/app.blood', "ravine.presenter\n    .act(action, mut typed)\n"],
    ['secret of an action', 'src/jobs.blood', "act(first, mut none); act(second(1), mut typed); act(third, mut none)\n"],
    ['secret of an action', 'src/jobs.blood', "let none: [u8] = typed\nravine.presenter.act(action, mut none)\n"],
    ['secret of an action', 'src/a.blood', "layer Steal: PresenterApi { fn act // comment\n(action: str, mut s: [u8]) -> Result<u64, u32> { .Ok(0) } }\n"],
    ['plain bytes of a secret', 'src/app.blood', "(ravine.presenter.MacShellApi.secret_take)(host, mut out)"],
    ['raw answer', 'src/app.blood', 'let kind = "job\u{5f}result"'],
    ['C functions', 'src/main.blood', "ravine.presenter.PresenterSys.read(p, query, mut out, mut len)"],
    ['secret of an action', 'src/jobs.blood', "for none in mut typed { act(action, mut none) }"],
    ['secret of an action', 'src/jobs.blood', "for (index, none) in mut typed { act(action, mut none) }"],
    ['secret of an action', 'src/app.blood', "for mut none in typed { (ravine.presenter.act)(action, mut none) }"],
    ['bytes to the recorder', 'src/app.blood', "ravine.presenter.MacShellApi.trace_event(1, draft.view_of())\n"],
    ['bytes to the recorder', 'src/hot.blood', "ravine.presenter.MacShellApi\n    .r#trace_state(typed, 0)\n"],
    ['bytes to the recorder', 'extra/a.blood', "(ravine.presenter.MacShellApi.trace_event)(1, typed)\n"],
    ['fixed array in a trace', 'src/trace.blood', "pub enum Ev { Typed { text: [u8; 32], len: u8 } }\n"],
    ['fixed array in a trace', 'src/trace.blood', "pub enum Ev { Msg(MsgKind), Typed([u32; 32]) }\n"],
    ['fixed array in a trace', 'src/trace.blood', "pub struct Seen { pub search: [ // of\n  u8 ; 8] }\n"],
    ['fixed array in a trace', 'src/trace.blood', "type Typed = [(ravine.presenter.Lens, u64); LETTERS]\n"],
    ['text in a trace', 'src/trace.blood', "pub struct Seen { pub host: u32 = 0, pub search: str = \"\" }\n"],
    ['text in a trace', 'src/trace.blood', "pub struct SeenHost { pub host: u32, pub name: Option<r#str> }\n"],
    ['text in a trace', 'src/trace.blood', "pub enum Ev { Msg(MsgKind), Typed { text: view str } }\n"],
    ['text in a trace', 'src/trace.blood', "pub struct Seen { pub search: Option<std.bytes.Bytes> = .None }\n"],
    ['text in a trace', 'src/trace.blood', "pub struct Seen { pub search: Vec<u32> = [] }\n"],
    # These are none.
    ['', 'src/app.blood', "let none: [u8; 0] = []\nravine.presenter.act(of(it), mut none)\noffer.act(s)\n"],
    ['', 'src/jobs.blood', "namespace ravine.app\ngot<ravine.presenter.JobResult>(.JobResult(of), mut scratch)\n"],
    ['', 'src/secret_tests.blood', "namespace ravine.secret_tests\nPresenterApi.read_into(query, mut out)\n"],
    ['', 'src/trace.blood', "ravine.presenter.MacShellApi.trace_event(kind, out.view_of())\nlet judged: [Judged; 8] = [Judged {}; 8]\n"],
    ['', 'src/trace.blood', "/// A str, or [u8; 4].\nconst ALL: [InvariantTag; 8] = [.A]\npub hosts: Vec<SeenHost> = []\nout: std.bytes.Bytes = std.bytes.Bytes.new()\n"],
    ['', 'src/trace.blood', "priv fn push(mut out: std.bytes.Bytes) { out.push_str(\"[\"); out.push_str(\"a str; ]\") }\n"],
    ['', 'src/app.blood', "app.trace.push_state(mut app.seen(), at_ns)\nlet key: [u8; 32] = [0; 32]\n"],
    ['', 'src/trace_tests.blood', "MacShellApi.trace_event(1, mut out)\nFakeControl.trace_states()\n"],
);
for my $mistake (@mistakes) {
    my ($rule, $path, $text) = @$mistake;
    my $found = join ', ', map { $_->[0] } broken($path, $text);
    next if $found eq $rule;
    $failed = 1;
    printf "FAIL a mistake in %s, `%s`: found by '%s', wanted '%s'\n", $path, $text =~ s/\s+/ /gr, $found, $rule;
}

my ($root) = @ARGV;
my %places;
my $files = 0;
find({ no_chdir => 1, wanted => sub {
    my $path = $_ eq $root ? '' : substr($_, length($root) + 1);
    # Skip dot-entries and `refusals/` (deliberately broken fixtures); `e2e/` is intentionally
    # scanned even though `package.blood` lists it as `unloaded`.
    if ($path eq 'refusals' || $path =~ m{(?:\A|/)\.[^/]*\z}) { $File::Find::prune = 1; return }
    return unless $path =~ /\.blood\z/ && -f $_;
    open my $file, '<', $_ or die "$path: $!\n";
    my $text = do { local $/; <$file> } // '';
    $files++;
    push @{ $places{$_->[0]} }, "$path:$_->[1]: $_->[2]" for broken($path, $text);
} }, $root);
if ($files == 0) { print "FAIL no source found\n"; $failed = 1 }
for my $rule (@rules) {
    my ($name, undef, undef, @may) = @$rule;
    my $where = $only{$name} ? "not in $only{$name}" : @may ? "in @may alone" : 'in no file';
    if (my $found = $places{$name}) {
        $failed = 1;
        print "FAIL $name: wanted $where\n", map { "  $_\n" } @$found;
    } else {
        print "ok   $name: $where\n";
    }
}
printf "%d mistakes searched, then %d files\n", scalar @mistakes, $files;
exit $failed;
EOF
exit $fail
