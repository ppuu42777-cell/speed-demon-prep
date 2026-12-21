#!/usr/bin/env perl
# Speed Demon II — Track 1: Ingest (Perl 5, stock core only)
# Workload: ~310k HTTP log lines -> per-(hour, endpoint) count, p50, p95, p99, 5xx rate
#
# Invocation (file arg(s) OR stdin):
#   perl tracks/ingest.pl logs.txt
#   perl tracks/ingest.pl < logs.txt
#
# Input format:
#   <ISO8601_timestamp> <method> <path[?query]> <status> <latency_ms>
#   Example: 2027-01-29T14:23:05Z GET /api/v1/orders?limit=50 200 42
#
# Output (TSV, sorted by hour ASC, endpoint ASC):
#   hour	endpoint	count	p50	p95	p99	5xx_rate
#
# Optimizations:
#   - Zero-regex C-opcode `split` parsing (automatically handles spaces & CRLF)
#   - Single-hash tuple layout (%grp: key -> [cnt, err5xx, dense_hist, overflow])
#     minimizes hash lookups to 1 per log line
#   - Hybrid counting sort: compact dense histogram [0..MAX_HIST] covers the body
#     in O(1) per sample, while sparse outliers (> MAX_HIST) sort in a tiny tail
#   - Exact integer nearest-rank percentiles (no float rounding drift)

use strict;
use warnings;

# --- Spec-adaptation knobs (update on Jan 27 spec release) ---
use constant MAX_HIST    => 512; # Dense counting-sort ceiling (ms); >MAX_HIST goes to overflow
use constant STRIP_QUERY => 1;   # 1 = strip ?query from endpoint, 0 = keep raw path

# %grp: "$hour\t$endpoint" => [ $count, $err5xx, \@hist, \@overflow ]
my %grp;

sub process_fh {
    my ($fh) = @_;
    while (<$fh>) {
        # Skip comments ('#' == 35) and empty/CRLF-only lines without substring allocs
        my $b = ord($_);
        next if $b == 35 || $b == 10 || $b == 13;

        # Fast C-opcode whitespace split (strips trailing \r\n automatically)
        my ($ts, undef, $ep, $status, $lat) = split;
        next unless defined $lat;

        if (STRIP_QUERY) {
            my $q = index($ep, '?');
            $ep = substr($ep, 0, $q) if $q >= 0;
        }

        my $g = ($grp{ substr($ts, 0, 13) . "\t" . $ep } //= [0, 0, [], []]);
        $g->[0]++;
        $g->[1]++ if $status >= 500 && $status <= 599;

        $lat = int($lat);
        $lat = 0 if $lat < 0;
        if ($lat <= MAX_HIST) {
            $g->[2][$lat]++;
        } else {
            push @{ $g->[3] }, $lat;
        }
    }
}

# Read from file argument(s) or STDIN
if (@ARGV) {
    for my $path (@ARGV) {
        if ($path eq '-') {
            process_fh(\*STDIN);
        } else {
            open(my $fh, '<', $path) or die "Cannot open $path: $!\n";
            process_fh($fh);
            close($fh);
        }
    }
} else {
    process_fh(\*STDIN);
}

# Compute exact nearest-rank percentiles and emit sorted TSV
my @out = ("hour\tendpoint\tcount\tp50\tp95\tp99\t5xx_rate\n");

for my $key (sort keys %grp) {
    my $g = $grp{$key};
    my $n = $g->[0];

    # Exact integer nearest-rank targets (1-indexed): ceil(p * n / 100)
    my $t50 = int((50 * $n + 99) / 100);
    my $t95 = int((95 * $n + 99) / 100);
    my $t99 = int((99 * $n + 99) / 100);

    my ($p50, $p95, $p99);
    my $cum  = 0;
    my $hist = $g->[2];
    my $hi   = $#$hist;

    # Single linear counting-sort scan over dense histogram [0..$hi]
    for (my $v = 0; $v <= $hi; $v++) {
        my $c = $hist->[$v] or next;
        $cum += $c;
        $p50 = $v if !defined $p50 && $cum >= $t50;
        $p95 = $v if !defined $p95 && $cum >= $t95;
        if (!defined $p99 && $cum >= $t99) {
            $p99 = $v;
            last;
        }
    }

    # Resolve any percentiles falling in the sorted overflow tail (> MAX_HIST)
    if (!defined $p99) {
        my @ovf = sort { $a <=> $b } @{ $g->[3] };
        $p50 = $ovf[$t50 - $cum - 1] if !defined $p50;
        $p95 = $ovf[$t95 - $cum - 1] if !defined $p95;
        $p99 = $ovf[$t99 - $cum - 1] if !defined $p99;
    }

    my $rate = sprintf('%.4f', $g->[1] / $n);
    push @out, "$key\t$n\t$p50\t$p95\t$p99\t$rate\n";
}

print join('', @out);
