#!/usr/bin/env bash
# Checks that every non-merge commit in BASE..HEAD carries a valid DCO Signed-off-by trailer.
#
#   tools/ci/dco.sh BASE HEAD
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <base-rev> <head-rev>" >&2
  exit 2
fi

base=$1
head=$2

git log --no-merges -z --format='%h %s%x0a%(trailers:key=Signed-off-by,valueonly)' "${base}..${head}" | perl -0 -e '
  use strict;
  use warnings;
  my $base = shift @ARGV;
  my $pat = qr/^[^<>\s][^<>]*\s+<[^\s<>@]+@[^\s<>@]+\.[^\s<>@]+>$/;
  my $total = 0;
  my @missing;
  while (defined(my $rec = <STDIN>)) {
    chomp $rec;
    next if $rec eq "";
    $total++;
    my ($head_line, @trailers) = split /\n/, $rec;
    my $ok = 0;
    for my $val (@trailers) {
      $val =~ s/^\s+//;
      $val =~ s/\s+$//;
      if ($val =~ $pat) {
        $ok = 1;
        last;
      }
    }
    push @missing, "  $head_line" unless $ok;
  }
  if (@missing) {
    my $m = scalar(@missing);
    print STDERR "DCO check failed: $m of $total commit(s) missing a valid Signed-off-by trailer.\n\n";
    print STDERR "$_\n" for @missing;
    print STDERR "\nSign off each commit to certify the Developer Certificate of Origin (https://developercertificate.org/):\n";
    print STDERR "  git rebase --signoff $base\n";
    print STDERR "  git push --force-with-lease\n";
    exit 1;
  }
  print "DCO check ok: $total non-merge commit(s) signed off.\n";
' "$base"
