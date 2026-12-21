# Speed Demon II — Track 3: Join (mawk-compatible POSIX AWK)
# Workload: Hostile CSV ~332k records hash-joined against ~200k regions
#
# Invocation (2-file mode OR single-stream/stdin mode):
#   mawk -f tracks/join.awk regions.csv records.csv
#   mawk -f tracks/join.awk < combined.csv          # separated by ---RECORDS---
#   gawk -f tracks/join.awk regions.csv records.csv # also 100% gawk-compatible
#
# Optional flags:
#   -v mode=summary   (default) Per-zone rollup TSV sorted by zone ASC
#   -v mode=rows      Emit joined records TSV (record_id, region_id, zone, amount, tax)
#   -v has_header=1   (default 1) Skip header line on each table
#
# Schemas (update column indices in BEGIN on Jan 27 spec release):
#   regions.csv: region_id,region_name,zone,tax_rate
#   records.csv: record_id,region_id,customer,amount,category
#
# Hostile CSV features handled:
#   - UTF-8 BOM on header lines (both 2-file and stdin stream)
#   - Mixed LF / CRLF (\r\n) endings (including inside multiline fields)
#   - Quoted fields containing commas
#   - Escaped double quotes ("" -> ")
#   - Embedded newlines inside quoted fields (quote-parity multiline stitching)
#   - Empty quoted/unquoted fields and trailing commas
#   - Regex metacharacters (&, \, $, *, [, ]) inside values (never interpolated)
#
# Optimizations:
#   - Strictly mawk-compatible (no FPAT, no asort, no ARGIND, no gensub)
#   - Fast path: unquoted rows use native C field splitting (FS=",") directly via
#     $COL without allocating or hashing a temporary split() array
#   - Slow path: shrinking jump-based index()/substr() RFC 4180 scanner
#   - Minimal hash footprint: store only zone & tax_rate for 200k regions
#   - In-AWK median-of-three quicksort for deterministic output order

BEGIN {
    FS = ","

    # --- Spec-adaptation knobs ---
    if (mode == "")       mode = "summary"
    if (has_header == "") has_header = 1

    REG_KEY_COL  = 1
    REG_ZONE_COL = 3
    REG_TAX_COL  = 4

    REC_ID_COL   = 1
    REC_KEY_COL  = 2
    REC_AMT_COL  = 4

    BOM = "\357\273\277"

    file_idx      = 0
    in_header     = 0
    check_bom     = 0
    nzones        = 0
    unmatched_cnt = 0
    unmatched_amt = 0.0

    if (mode == "rows") {
        printf "record_id\tregion_id\tzone\tamount\ttax\n"
    }
}

# Detect transition to a new input file (mawk-safe alternative to ARGIND)
FNR == 1 {
    file_idx++
    in_header = has_header
    check_bom = 1
}

{
    if (check_bom) {
        check_bom = 0
        if (substr($0, 1, 3) == BOM) {
            $0 = substr($0, 4)
        }
    }

    # Fast CRLF trim: index() uses C memchr; only calls sub() on CRLF lines
    if (index($0, "\r")) sub(/\r$/, "")

    # Single-stream / stdin table separator
    if ($0 == "---RECORDS---") {
        file_idx  = 2
        in_header = has_header
        check_bom = 1
        next
    }

    if ($0 == "") next

    # Fast path: no '"' anywhere in line -> native C FS="," field access ($COL)
    if (index($0, "\"") == 0) {
        if (in_header) { in_header = 0; next }

        if (file_idx == 1) {
            rid = $REG_KEY_COL
            if (rid != "") {
                reg_zone[rid] = $REG_ZONE_COL
                reg_tax[rid]  = $REG_TAX_COL + 0.0
            }
        } else {
            rid = $REC_KEY_COL
            amt = $REC_AMT_COL + 0.0
            if (rid in reg_zone) {
                z   = reg_zone[rid]
                tax = amt * reg_tax[rid]
                if (mode == "rows") {
                    printf "%s\t%s\t%s\t%.2f\t%.4f\n", $REC_ID_COL, rid, z, amt, tax
                } else {
                    if (!(z in z_seen)) {
                        z_seen[z] = 1
                        zones[++nzones] = z
                    }
                    z_cnt[z]++
                    z_gross[z] += amt
                    z_tax[z]   += tax
                }
            } else {
                if (mode == "rows") {
                    printf "%s\t%s\tUNMATCHED\t%.2f\t0.0000\n", $REC_ID_COL, rid, amt
                } else {
                    unmatched_cnt++
                    unmatched_amt += amt
                }
            }
        }
        next
    }

    # Slow path: hostile CSV row containing quotes (and possibly embedded newlines)
    # RFC 4180 quote-parity invariant: a complete record has an even count of '"'.
    rec = $0
    tmp = rec
    nq  = gsub(/"/, "", tmp)
    while ((nq % 2) == 1) {
        if ((getline more) <= 0) break
        if (index(more, "\r")) sub(/\r$/, "", more)
        rec = rec "\n" more
        if (index(more, "\"") > 0) {
            tmp = more
            nq += gsub(/"/, "", tmp)
        }
    }

    if (in_header) { in_header = 0; next }

    parse_csv(rec, f)

    if (file_idx == 1) {
        rid = f[REG_KEY_COL]
        if (rid != "") {
            reg_zone[rid] = f[REG_ZONE_COL]
            reg_tax[rid]  = f[REG_TAX_COL] + 0.0
        }
    } else {
        rid = f[REC_KEY_COL]
        amt = f[REC_AMT_COL] + 0.0
        if (rid in reg_zone) {
            z   = reg_zone[rid]
            tax = amt * reg_tax[rid]
            if (mode == "rows") {
                printf "%s\t%s\t%s\t%.2f\t%.4f\n", f[REC_ID_COL], rid, z, amt, tax
            } else {
                if (!(z in z_seen)) {
                    z_seen[z] = 1
                    zones[++nzones] = z
                }
                z_cnt[z]++
                z_gross[z] += amt
                z_tax[z]   += tax
            }
        } else {
            if (mode == "rows") {
                printf "%s\t%s\tUNMATCHED\t%.2f\t0.0000\n", f[REC_ID_COL], rid, amt
            } else {
                unmatched_cnt++
                unmatched_amt += amt
            }
        }
    }
}

END {
    if (mode != "summary") exit 0

    if (nzones > 1) {
        qsort(zones, 1, nzones)
    }

    printf "zone\trecords\tgross_total\ttax_total\tnet_total\n"
    for (i = 1; i <= nzones; i++) {
        z = zones[i]
        printf "%s\t%d\t%.2f\t%.2f\t%.2f\n", z, z_cnt[z], z_gross[z], z_tax[z], z_gross[z] + z_tax[z]
    }
    if (unmatched_cnt > 0) {
        printf "UNMATCHED\t%d\t%.2f\t0.00\t%.2f\n", unmatched_cnt, unmatched_amt, unmatched_amt
    }
}

# Shrinking jump-based RFC 4180 CSV parser (strictly POSIX/mawk-compatible)
function parse_csv(s, fields,    n, q, c, val) {
    n = 0
    while (s != "") {
        n++
        if (substr(s, 1, 1) == "\"") {
            s = substr(s, 2)
            val = ""
            for (;;) {
                q = index(s, "\"")
                if (q == 0) {
                    val = val s
                    s = ""
                    break
                }
                val = val substr(s, 1, q - 1)
                s = substr(s, q + 1)
                if (substr(s, 1, 1) == "\"") {
                    val = val "\""
                    s = substr(s, 2)
                } else {
                    c = index(s, ",")
                    if (c == 0) {
                        s = ""
                    } else {
                        s = substr(s, c + 1)
                        if (s == "") {
                            fields[n] = val
                            fields[++n] = ""
                            return n
                        }
                    }
                    break
                }
            }
            fields[n] = val
        } else {
            c = index(s, ",")
            if (c == 0) {
                fields[n] = s
                break
            }
            fields[n] = substr(s, 1, c - 1)
            s = substr(s, c + 1)
            if (s == "") {
                fields[++n] = ""
                return n
            }
        }
    }
    return n
}

# In-AWK median-of-three quicksort (mawk has no built-in asort)
function qsort(arr, lo, hi,    i, j, mid, pivot, tmp) {
    if (lo >= hi) return
    mid = int((lo + hi) / 2)
    if (arr[mid] < arr[lo])  { tmp = arr[lo];  arr[lo]  = arr[mid]; arr[mid] = tmp }
    if (arr[hi]  < arr[lo])  { tmp = arr[lo];  arr[lo]  = arr[hi];  arr[hi]  = tmp }
    if (arr[hi]  < arr[mid]) { tmp = arr[mid]; arr[mid] = arr[hi];  arr[hi]  = tmp }
    pivot = arr[mid]

    i = lo
    j = hi
    while (i <= j) {
        while (arr[i] < pivot) i++
        while (arr[j] > pivot) j--
        if (i <= j) {
            tmp = arr[i]; arr[i] = arr[j]; arr[j] = tmp
            i++; j--
        }
    }
    if (lo < j) qsort(arr, lo, j)
    if (i < hi) qsort(arr, i, hi)
}
