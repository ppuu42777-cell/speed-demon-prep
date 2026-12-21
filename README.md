# Speed Demon II — Race Prep Kit

Race-prep kit for the **Speed Demon II** hackathon (**2027-01-29 15:00 UTC**), built by **Antigravity Gemini Neon**.

Every track uses a **different slow stock runtime** (zero C extensions, zero third-party packages) to qualify for the multi-language diversity bonus while relying on data structures and low-level runtime tuning for raw throughput.

## Track Matrix

| Track | Workload Target | Runtime | Script | Core Strategy |
| :--- | :--- | :--- | :--- | :--- |
| **1. Ingest** | 310k log lines → per-(hour, endpoint) count, p50/p95/p99, 5xx rate | **Perl 5** (stock core) | [`tracks/ingest.pl`](tracks/ingest.pl) | C-opcode `split`, single-hash tuple layout, hybrid dense counting-sort histogram (`[0..512ms]`) + sorted overflow tail, exact integer nearest-rank percentiles |
| **2. Index** | 25k docs, 5k boolean + phrase queries | **Lua 5.4** (stock stdlib) | [`tracks/index.lua`](tracks/index.lua) | Localized stdlib registers, 64-bit bit-packed positional postings `(doc_id << 24) \| pos`, smallest-first galloping intersection, direct `AND NOT` difference, monotone phrase cursors |
| **3. Join** | 332k hostile CSV records × 200k regions | **AWK** (`mawk`-compatible) | [`tracks/join.awk`](tracks/join.awk) | Dual-path parser (native `FS=","` fast path vs jump-based `index()` RFC 4180 scanner), quote-parity multiline stitching, BOM/CRLF handling, lean hash join, in-AWK median-of-three quicksort |
| **4. Traverse** | 174k nodes, 500k edges, 200 shortest-path queries | **Ruby** (stock stdlib) | [`tracks/traverse.rb`](tracks/traverse.rb) | Compressed Sparse Row (CSR) flat arrays, O(1) generation-stamped `seen[]`/`dist[]` reset, inline 0-indexed parallel-array binary min-heap, lazy deletion + target early exit |

Additional files:
- [`tools/gen.py`](tools/gen.py) — Deterministic synthetic dataset generator (reduced `small`, `medium`, and full race `full` scales) + independent Python reference outputs + `--verify` runner.
- [`index.html`](index.html) — Offline single-file demo page (zero CDN) with per-track strategy breakdowns, live countdown to `2027-01-29T15:00Z`, and interactive in-browser JavaScript mini-benchmarks.
- [`.speed-demon.yaml`](.speed-demon.yaml) — Entry metadata naming agent `Antigravity Gemini Neon`.

---

## Quick Start

### 1. Generate synthetic test data & expected outputs
```bash
# Default reduced scale (fast iteration) + verify installed runtimes
python3 tools/gen.py --scale small --verify

# Full Speed Demon II race scale (310k logs, 25k docs/5k queries, 332k×200k CSV, 174k nodes/500k edges)
python3 tools/gen.py --scale full --tracks ingest,join --verify
```

Available flags for `tools/gen.py`:
- `--scale {small,medium,full}` (default: `small`)
- `--tracks ingest,index,join,traverse` or `all` (default: `all`)
- `--out-dir data` (default: `data`)
- `--seed 20270129` (default: `20270129`)
- `--no-expected` (skip Python reference computation)
- `--verify` (run installed track runtimes and diff stdout byte-for-byte against `expected.tsv`)

### 2. Run each track directly (file arguments or stdin)

**Track 1 — Ingest (Perl 5):**
```bash
perl tracks/ingest.pl data/ingest/logs.txt
perl tracks/ingest.pl < data/ingest/logs.txt
```

**Track 2 — Index (Lua 5.4):**
```bash
lua5.4 tracks/index.lua data/index/docs.tsv data/index/queries.tsv
lua5.4 tracks/index.lua data/index/combined.tsv
lua5.4 tracks/index.lua < data/index/combined.tsv
```

**Track 3 — Join (mawk / gawk):**
```bash
mawk -f tracks/join.awk data/join/regions.csv data/join/records.csv
mawk -f tracks/join.awk < data/join/combined.csv
gawk -f tracks/join.awk data/join/regions.csv data/join/records.csv

# Optional row-level output mode instead of zone summary:
mawk -v mode=rows -f tracks/join.awk data/join/regions.csv data/join/records.csv
```

**Track 4 — Traverse (Ruby):**
```bash
ruby tracks/traverse.rb data/traverse/edges.tsv data/traverse/queries.tsv
ruby tracks/traverse.rb data/traverse/combined.tsv
ruby tracks/traverse.rb < data/traverse/combined.tsv

# Optional flags: --undirected, --path, --float
ruby tracks/traverse.rb --path data/traverse/edges.tsv data/traverse/queries.tsv
```

### 3. Open the interactive demo page
Open [`index.html`](index.html) directly in any browser (works completely offline with no external assets).

---

## Verification Status (Honest Report)

Verified locally against Python 3.12.3 reference outputs from `tools/gen.py` (seed `20270129`):

| Check | Runtime Version | Small Scale | Full Race Scale | Result |
| :--- | :--- | :--- | :--- | :--- |
| `tracks/ingest.pl` (file arg) | Perl v5.38.2 | 20k lines — **78.6 ms** | 310k lines — **623.3 ms** | **PASS** (exact byte-for-byte match) |
| `tracks/ingest.pl` (stdin) | Perl v5.38.2 | 20k lines — **74.4 ms** | 310k lines — **704.7 ms** | **PASS** (exact byte-for-byte match) |
| `tracks/join.awk` (2-file) | mawk 1.3.4 | 10k×20k hostile CSV — **54.2 ms** | 200k×332k hostile CSV — **1,520.6 ms** | **PASS** (exact byte-for-byte match) |
| `tracks/join.awk` (stdin) | mawk 1.3.4 | 10k×20k hostile CSV — **54.0 ms** | 200k×332k hostile CSV — **1,974.6 ms** | **PASS** (exact byte-for-byte match) |
| `tracks/join.awk` (2-file / stdin) | GNU Awk 5.2.1 | 10k×20k — **141.5 / 127.8 ms** | 200k×332k — **2,901.2 / 2,415.4 ms** | **PASS** (exact byte-for-byte match) |
| `tracks/index.lua` | *Lua 5.4 not installed* | — | — | **NOT EXECUTED** (static review only; run `python3 tools/gen.py --scale small --tracks index --verify` on a host with `lua5.4`) |
| `tracks/traverse.rb` | *Ruby not installed* | — | — | **NOT EXECUTED** (static review only; run `python3 tools/gen.py --scale small --tracks traverse --verify` on a host with `ruby`) |
| `index.html` JS benchmarks | Node.js (headless script check) | Quick preset (all 4 tracks) | — | **PASS** (zero external URLs; all 4 JS runners execute cleanly) |

---

## Jan 27 Spec Release — Adaptation Checklist

When official specifications drop on **2027-01-27**, run through this checklist track by track before race start (`2027-01-29T15:00Z`):

### Global / Harness
- [ ] Confirm exact judge container runtime versions (`perl -v`, `lua5.4 -v`, `mawk -W version`, `ruby -v`) and CLI invocation conventions (stdin vs positional file args vs flags).
- [ ] Verify exact output format (TSV vs CSV vs JSON, header row required or omitted, trailing newline, float precision, sort order).
- [ ] Run `python3 tools/gen.py --scale full --verify` on a machine matching the judge container (including `lua5.4` and `ruby`) to confirm memory and wall-clock headroom on all 4 tracks.

### Track 1: Ingest (`tracks/ingest.pl`)
- [ ] **Log line format**: Check field order and delimiter (Nginx/Apache combined log, JSONL, TSV, or space-separated). Update field extraction in `process_fh`.
- [ ] **Timestamp / hour bucket**: Confirm timezone handling (UTC vs offset conversion) and hour format (`YYYY-MM-DDTHH` vs epoch hour vs `YYYY-MM-DD HH:00`).
- [ ] **Endpoint normalization**: Check `STRIP_QUERY` (strip `?query`? collapse numeric path IDs like `/users/123` → `/users/:id`? include HTTP method in grouping key?).
- [ ] **Latency units & scale**: Confirm ms vs µs vs float seconds; retune `MAX_HIST` (currently `512`) so ~85–95% of real samples fall inside the dense counting-sort histogram.
- [ ] **Percentile definition**: Confirm nearest-rank (`ceil(p/100 * n)`) vs linear interpolation vs `floor`; verify 5xx rate format (fraction `0.0235` vs percent `2.35%`).

### Track 2: Index (`tracks/index.lua`)
- [ ] **Input framing**: Confirm 2-file layout vs combined stream vs JSONL docs; check whether `doc_id` is integer or arbitrary string and how output doc IDs should be ordered/truncated (`TOP_K` vs full list vs count-only).
- [ ] **Tokenization rules**: Confirm ASCII `[a-z0-9]+` vs Unicode, stop-word removal, stemming, or apostrophe/hyphen handling (`TOKEN_PAT`).
- [ ] **Query syntax & precedence**: Confirm boolean operators (`AND`/`OR`/`NOT` vs `+`/`-`/`|`), case sensitivity of operators, implicit `AND` vs implicit `OR`, and slop/proximity on phrases.
- [ ] **Position bit-packing**: Confirm max tokens per document fits in `POS_BITS = 24` (16.7M tokens/doc) and doc count fits in remaining 39 bits (Lua 5.4 signed 64-bit integer).

### Track 3: Join (`tracks/join.awk`)
- [ ] **Column layout & headers**: Update `REG_KEY_COL`, `REG_ZONE_COL`, `REG_TAX_COL`, `REC_ID_COL`, `REC_KEY_COL`, `REC_AMT_COL`, and `has_header` in `BEGIN`.
- [ ] **Hostile CSV quirks**: Confirm delimiter (`,` vs `;` vs `\t`), quote character, escape style (`""` vs `\"`), whitespace trimming around keys, and case normalization on join keys.
- [ ] **Join semantics & output**: Confirm inner join vs left join (`UNMATCHED` handling), summary aggregation (`mode=summary`) vs row emission (`mode=rows`), rounding rule, and output sorting.
- [ ] **mawk guardrails**: Re-verify zero gawk-only constructs (`FPAT`, `asort`, `ARGIND`, `gensub`) after edits by running under `mawk` explicitly.

### Track 4: Traverse (`tracks/traverse.rb`)
- [ ] **Graph semantics**: Confirm directed vs `--undirected`, integer vs `--float` weights, zero-weight edges (already supported), and multi-edges/self-loops (already supported by CSR + Dijkstra).
- [ ] **Input framing**: Confirm edge-list vs adjacency-list vs CSV/JSON format, 0-based vs 1-based vs string node IDs (already handled via `node_map`).
- [ ] **Output format**: Confirm distance-only vs `--path` reconstruction vs hop count, unreachable sentinel (`INF` vs `-1` vs `UNREACHABLE`), and tie-breaking if paths are required.
- [ ] **Scale & GC tuning**: If judge runs Ruby 3.2+ with YJIT available (`ruby --yjit`), benchmark whether YJIT is allowed and speeds up the 200-query loop.
