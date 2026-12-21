#!/usr/bin/env python3
"""
Speed Demon II — Synthetic Test Data Generator & Reference Verifier
Generates deterministic synthetic datasets + Python reference expected outputs
for all 4 tracks (Ingest, Index, Join, Traverse) at reduced or full race scale.

Usage:
    python3 tools/gen.py                        # Generate 'small' scale for all 4 tracks
    python3 tools/gen.py --scale full           # Generate full Speed Demon II scale
    python3 tools/gen.py --scale small --verify # Generate and verify installed runtimes
    python3 tools/gen.py --tracks ingest,join   # Generate specific tracks only
"""

import argparse
import csv
import heapq
import io
import math
import os
import random
import re
import shutil
import subprocess
import sys
import time
from collections import defaultdict

SCALES = {
    "small": {
        "ingest_lines": 20_000,
        "index_docs": 2_500,
        "index_queries": 500,
        "join_regions": 10_000,
        "join_records": 20_000,
        "traverse_nodes": 5_000,
        "traverse_edges": 15_000,
        "traverse_queries": 50,
    },
    "medium": {
        "ingest_lines": 80_000,
        "index_docs": 8_000,
        "index_queries": 1_500,
        "join_regions": 50_000,
        "join_records": 80_000,
        "traverse_nodes": 30_000,
        "traverse_edges": 90_000,
        "traverse_queries": 100,
    },
    "full": {
        "ingest_lines": 310_000,
        "index_docs": 25_000,
        "index_queries": 5_000,
        "join_regions": 200_000,
        "join_records": 332_000,
        "traverse_nodes": 174_000,
        "traverse_edges": 500_000,
        "traverse_queries": 200,
    },
}

TOKEN_RE = re.compile(r"[a-z0-9]+")


# =============================================================================
# Track 1: Ingest (HTTP access logs -> per-hour/endpoint count, p50/p95/p99, 5xx)
# =============================================================================
def gen_ingest(out_dir: str, cfg: dict, rng: random.Random, compute_expected: bool) -> None:
    t0 = time.perf_counter()
    d = os.path.join(out_dir, "ingest")
    os.makedirs(d, exist_ok=True)

    n_lines = cfg["ingest_lines"]
    endpoints = [
        "/api/v1/orders",
        "/api/v1/users",
        "/api/v1/search",
        "/api/v1/checkout",
        "/api/v1/payments",
        "/api/v1/inventory",
        "/api/v1/shipping",
        "/api/v1/recommendations",
        "/api/v1/auth/login",
        "/api/v1/auth/refresh",
        "/api/v1/cart",
        "/api/v1/catalog",
        "/api/v1/reviews",
        "/api/v1/notifications",
        "/api/v1/analytics",
        "/api/v1/webhooks",
        "/api/v1/export",
        "/api/v1/profile",
        "/api/v1/billing",
        "/healthz",
    ]
    methods = ["GET", "GET", "GET", "POST", "PUT", "DELETE"]
    query_suffixes = ["", "", "", "?limit=50", "?page=2&sort=desc", "?expand=items", "?v=2"]
    statuses = [200] * 78 + [201] * 6 + [204] * 3 + [304] * 2 + [400] * 3 + [401] * 2 + [404] * 3 + [500, 502, 503, 504]

    logs_path = os.path.join(d, "logs.txt")
    groups_lat = defaultdict(list)
    groups_5xx = defaultdict(int)

    with open(logs_path, "wb") as f:
        f.write(b"# Speed Demon II synthetic HTTP access log\n")
        buf = []
        for i in range(n_lines):
            hr = rng.randrange(24)
            mn = rng.randrange(60)
            sc = rng.randrange(60)
            ep = endpoints[rng.randrange(len(endpoints))]
            q = query_suffixes[rng.randrange(len(query_suffixes))]
            method = methods[rng.randrange(len(methods))]
            status = statuses[rng.randrange(len(statuses))]

            # Realistic latency distribution with 0ms healthz and >8192ms overflow tail
            r = rng.random()
            if ep == "/healthz" and r < 0.25:
                lat = 0
            elif r < 0.78:
                lat = int(rng.expovariate(1 / 45.0)) + 1
            elif r < 0.96:
                lat = rng.randint(150, 1200)
            elif r < 0.994:
                lat = rng.randint(1200, 7500)
            else:
                # Exercise overflow bucket (> MAX_HIST = 8192)
                lat = rng.randint(8500, 24000)

            hour_str = f"2027-01-29T{hr:02d}"
            eol = "\r\n" if (i % 19 == 0) else "\n"
            buf.append(f"{hour_str}:{mn:02d}:{sc:02d}Z {method} {ep}{q} {status} {lat}{eol}")
            if i % 5000 == 4999:
                buf.append("\n")  # occasional blank line

            if compute_expected:
                key = (hour_str, ep)
                groups_lat[key].append(lat)
                if 500 <= status <= 599:
                    groups_5xx[key] += 1

            if len(buf) >= 10_000:
                f.write("".join(buf).encode("ascii"))
                buf.clear()

        if buf:
            f.write("".join(buf).encode("ascii"))

    if compute_expected:
        exp_path = os.path.join(d, "expected.tsv")
        out = ["hour\tendpoint\tcount\tp50\tp95\tp99\t5xx_rate\n"]
        for hour_str, ep in sorted(groups_lat.keys()):
            vals = groups_lat[(hour_str, ep)]
            vals.sort()
            n = len(vals)
            p50 = vals[(50 * n + 99) // 100 - 1]
            p95 = vals[(95 * n + 99) // 100 - 1]
            p99 = vals[(99 * n + 99) // 100 - 1]
            rate = groups_5xx[(hour_str, ep)] / n
            out.append(f"{hour_str}\t{ep}\t{n}\t{p50}\t{p95}\t{p99}\t{rate:.4f}\n")
        with open(exp_path, "w", encoding="ascii", newline="\n") as f:
            f.writelines(out)

    dt = time.perf_counter() - t0
    print(f"[ingest] Generated {n_lines:,} lines -> {d} ({dt:.2f}s)")


# =============================================================================
# Track 2: Index (Boolean + Phrase Inverted Index)
# =============================================================================
def _index_lex(q: str):
    tokens = []
    i = 0
    n = len(q)
    while i < n:
        ch = q[i]
        if ch in " \t\r\n":
            i += 1
        elif ch == "(":
            tokens.append(("LPAREN", None))
            i += 1
        elif ch == ")":
            tokens.append(("RPAREN", None))
            i += 1
        elif ch == '"':
            j = q.find('"', i + 1)
            if j != -1:
                inner = q[i + 1 : j]
                i = j + 1
            else:
                inner = q[i + 1 :]
                i = n
            words = TOKEN_RE.findall(inner.lower())
            if len(words) == 1:
                tokens.append(("TERM", words[0]))
            else:
                tokens.append(("PHRASE", tuple(words)))
        else:
            j = i
            while j < n and q[j] not in ' \t\r\n()"':
                j += 1
            word = q[i:j]
            i = j
            if word in ("AND", "OR", "NOT"):
                tokens.append((word, None))
            else:
                words = TOKEN_RE.findall(word.lower())
                if len(words) == 1:
                    tokens.append(("TERM", words[0]))
                elif len(words) > 1:
                    tokens.append(("PHRASE", tuple(words)))
    return tokens


def _index_eval_query(q: str, doc_postings: dict, doc_tokens: list, all_set: set):
    tokens = _index_lex(q)
    pos = 0
    nt = len(tokens)

    def parse_primary():
        nonlocal pos
        if pos >= nt:
            return ("EMPTY", None)
        tt, val = tokens[pos]
        if tt == "LPAREN":
            pos += 1
            node = parse_or()
            if pos < nt and tokens[pos][0] == "RPAREN":
                pos += 1
            return node
        if tt in ("TERM", "PHRASE"):
            pos += 1
            return (tt, val)
        pos += 1
        return ("EMPTY", None)

    def parse_not():
        nonlocal pos
        if pos < nt and tokens[pos][0] == "NOT":
            pos += 1
            return ("NOT", parse_not())
        return parse_primary()

    def parse_and():
        nonlocal pos
        children = [parse_not()]
        while pos < nt:
            tt = tokens[pos][0]
            if tt == "AND":
                pos += 1
                children.append(parse_not())
            elif tt in ("NOT", "LPAREN", "TERM", "PHRASE"):
                children.append(parse_not())
            else:
                break
        return children[0] if len(children) == 1 else ("AND", children)

    def parse_or():
        nonlocal pos
        children = [parse_and()]
        while pos < nt and tokens[pos][0] == "OR":
            pos += 1
            children.append(parse_and())
        return children[0] if len(children) == 1 else ("OR", children)

    if nt == 0:
        return set()
    ast = parse_or()

    def eval_phrase(words):
        if not words:
            return set()
        if len(words) == 1:
            return set(doc_postings.get(words[0], ()))
        sets = []
        for w in set(words):
            s = doc_postings.get(w)
            if not s:
                return set()
            sets.append(s)
        sets.sort(key=len)
        cands = set(sets[0])
        for s in sets[1:]:
            cands &= s
            if not cands:
                return set()
        # Independent exact sequence check over doc_tokens
        m = len(words)
        w0 = words[0]
        hits = set()
        for did in cands:
            toks = doc_tokens[did]
            limit = len(toks) - m + 1
            for idx in range(limit):
                if toks[idx] == w0:
                    ok = True
                    for k in range(1, m):
                        if toks[idx + k] != words[k]:
                            ok = False
                            break
                    if ok:
                        hits.add(did)
                        break
        return hits

    def eval_node(node):
        op, val = node
        if op == "EMPTY":
            return set()
        if op == "TERM":
            return set(doc_postings.get(val, ()))
        if op == "PHRASE":
            return eval_phrase(val)
        if op == "NOT":
            return all_set - eval_node(val)
        if op == "AND":
            res = None
            for ch in val:
                s = eval_node(ch)
                res = s if res is None else (res & s)
                if not res:
                    return set()
            return res if res is not None else set()
        if op == "OR":
            res = set()
            for ch in val:
                res |= eval_node(ch)
            return res
        return set()

    return eval_node(ast)


def gen_index(out_dir: str, cfg: dict, rng: random.Random, compute_expected: bool) -> None:
    t0 = time.perf_counter()
    d = os.path.join(out_dir, "index")
    os.makedirs(d, exist_ok=True)

    n_docs = cfg["index_docs"]
    n_queries = cfg["index_queries"]

    # Rich systems-engineering vocabulary + realistic phrases
    common_words = [
        "the", "and", "for", "with", "from", "into", "over", "under", "when", "after",
        "system", "service", "node", "cluster", "worker", "queue", "stream", "buffer",
        "cache", "index", "table", "shard", "replica", "leader", "follower", "broker",
        "latency", "throughput", "memory", "cpu", "disk", "network", "socket", "packet",
        "timeout", "retry", "backoff", "jitter", "error", "alert", "metric", "trace",
        "query", "batch", "record", "region", "graph", "edge", "path", "heap",
        "parser", "token", "posting", "bucket", "window", "cursor", "offset", "header",
        "payload", "schema", "merge", "split", "probe", "build", "scan", "flush",
        "fast", "slow", "high", "low", "hot", "cold", "stale", "fresh", "active", "idle",
        "redis", "memcached", "postgres", "sqlite", "kafka", "nginx", "envoy", "haproxy",
        "perl", "mawk", "lua", "ruby", "python", "linux", "kernel", "epoll", "io", "uring",
    ]
    rare_words = [f"svc{i:03d}" for i in range(250)] + [
        "quorum", "raft", "paxos", "lsm", "btree", "bloom", "skiplist", "gallop",
        "dijkstra", "bellman", "astar", "csr", "simd", "avx2", "prefetch", "numa",
        "deprecated", "experimental", "canary", "rollback", "failover", "deadlock",
        "livelock", "starvation", "throttled", "saturated", "eviction", "compaction",
    ]
    phrases = [
        "circuit breaker",
        "rate limiter",
        "cache invalidation",
        "binary heap",
        "hash join",
        "counting sort",
        "inverted index",
        "shortest path",
        "zero copy",
        "cold start",
        "tail latency",
        "back pressure",
        "read replica",
        "write ahead",
        "ring buffer",
        "sliding window",
        "tail latency spike",
        "circuit breaker open",
        "write ahead log",
        "retry retry",
    ]

    docs_path = os.path.join(d, "docs.tsv")
    queries_path = os.path.join(d, "queries.tsv")
    combined_path = os.path.join(d, "combined.tsv")

    doc_postings = defaultdict(set)
    doc_tokens = [None] * (n_docs + 1)

    doc_lines = []
    comb_lines = []
    for doc_id in range(1, n_docs + 1):
        n_toks = rng.randint(24, 56)
        parts = []
        while len(parts) < n_toks:
            r = rng.random()
            if r < 0.10:
                p = phrases[rng.randrange(len(phrases))]
                # Mix uppercase occasionally to test case-folding
                parts.append(p.title() if (doc_id % 7 == 0) else p)
            elif r < 0.78:
                w = common_words[rng.randrange(len(common_words))]
                parts.append(w.upper() if (r < 0.04) else w)
            else:
                parts.append(rare_words[rng.randrange(len(rare_words))])
        text = " ".join(parts)
        if doc_id % 11 == 0:
            text = text + "; status=ok, v2."

        doc_lines.append(f"{doc_id}\t{text}\n")
        comb_lines.append(f"DOC\t{doc_id}\t{text}\n")

        if compute_expected:
            toks = TOKEN_RE.findall(text.lower())
            doc_tokens[doc_id] = toks
            for t in set(toks):
                doc_postings[t].add(doc_id)

    # Generate varied queries covering every grammar feature
    query_list = [
        'latency',
        'latency AND timeout',
        'redis OR memcached',
        'cluster AND NOT deprecated',
        'NOT deprecated',
        '(redis OR memcached) AND NOT eviction',
        '"circuit breaker"',
        '"tail latency spike"',
        '"circuit breaker" AND (retry OR backoff) NOT deprecated',
        '"retry retry"',
        '"hash join" streaming',
        'nonexistent_xyzzy_token',
        'NOT (redis OR kafka OR postgres)',
        '("binary heap" OR "counting sort") AND latency',
    ]
    all_vocab = common_words + rare_words
    while len(query_list) < n_queries:
        kind = rng.randrange(9)
        if kind == 0:
            q = all_vocab[rng.randrange(len(all_vocab))]
        elif kind == 1:
            a = all_vocab[rng.randrange(len(all_vocab))]
            b = all_vocab[rng.randrange(len(all_vocab))]
            q = f"{a} AND {b}"
        elif kind == 2:
            a = common_words[rng.randrange(len(common_words))]
            b = rare_words[rng.randrange(len(rare_words))]
            c = common_words[rng.randrange(len(common_words))]
            q = f"{a} {b} {c}"  # implicit AND
        elif kind == 3:
            a = rare_words[rng.randrange(len(rare_words))]
            b = rare_words[rng.randrange(len(rare_words))]
            q = f"{a} OR {b}"
        elif kind == 4:
            a = common_words[rng.randrange(len(common_words))]
            b = common_words[rng.randrange(len(common_words))]
            q = f"{a} AND NOT {b}"
        elif kind == 5:
            p = phrases[rng.randrange(len(phrases))]
            q = f'"{p}"'
        elif kind == 6:
            p = phrases[rng.randrange(len(phrases))]
            w = common_words[rng.randrange(len(common_words))]
            q = f'"{p}" AND {w}'
        elif kind == 7:
            a = common_words[rng.randrange(len(common_words))]
            b = rare_words[rng.randrange(len(rare_words))]
            c = common_words[rng.randrange(len(common_words))]
            q = f"({a} OR {b}) AND NOT {c}"
        else:
            p1 = phrases[rng.randrange(len(phrases))]
            p2 = phrases[rng.randrange(len(phrases))]
            q = f'"{p1}" OR "{p2}"'
        query_list.append(q)

    query_list = query_list[:n_queries]
    q_lines = []
    for qi, qexpr in enumerate(query_list, 1):
        qid = f"Q{qi:05d}"
        q_lines.append(f"{qid}\t{qexpr}\n")
        comb_lines.append(f"QUERY\t{qid}\t{qexpr}\n")

    with open(docs_path, "w", encoding="ascii", newline="\n") as f:
        f.writelines(doc_lines)
    with open(queries_path, "w", encoding="ascii", newline="\n") as f:
        f.writelines(q_lines)
    with open(combined_path, "w", encoding="ascii", newline="\n") as f:
        f.writelines(comb_lines)

    if compute_expected:
        all_set = set(range(1, n_docs + 1))
        exp_lines = ["query_id\tcount\ttop_docs\n"]
        for qi, qexpr in enumerate(query_list, 1):
            qid = f"Q{qi:05d}"
            hits = sorted(_index_eval_query(qexpr, doc_postings, doc_tokens, all_set))
            cnt = len(hits)
            if cnt == 0:
                exp_lines.append(f"{qid}\t0\t-\n")
            else:
                top = ",".join(str(x) for x in hits[:10])
                exp_lines.append(f"{qid}\t{cnt}\t{top}\n")
        with open(os.path.join(d, "expected.tsv"), "w", encoding="ascii", newline="\n") as f:
            f.writelines(exp_lines)

    dt = time.perf_counter() - t0
    print(f"[index]  Generated {n_docs:,} docs, {n_queries:,} queries -> {d} ({dt:.2f}s)")


# =============================================================================
# Track 3: Join (Hostile CSV records x regions -> per-zone summary rollup)
# =============================================================================
def _csv_escape(val: str) -> str:
    if any(ch in val for ch in (',', '"', '\n', '\r')):
        return '"' + val.replace('"', '""') + '"'
    return val


def gen_join(out_dir: str, cfg: dict, rng: random.Random, compute_expected: bool) -> None:
    t0 = time.perf_counter()
    d = os.path.join(out_dir, "join")
    os.makedirs(d, exist_ok=True)

    n_regions = cfg["join_regions"]
    n_records = cfg["join_records"]

    zones = [
        "af-south", "ap-east", "ap-northeast", "ap-south",
        "ap-southeast", "ca-central", "eu-central", "eu-north",
        "eu-west", "me-central", "sa-east", "us-central",
        "us-east", "us-gov", "us-south", "us-west",
    ]
    tax_rates = [0.0000, 0.0450, 0.0625, 0.0750, 0.0825, 0.1000, 0.1250, 0.1500, 0.1900, 0.2100]
    categories = ["hardware", "software", "cloud", "support", "training", ""]

    hostile_names = [
        'North, West Division',
        'Metro "Central" Hub',
        'Coastal, "East" & South',
        'Highland\nSub-Region 4',
        'Alpha $100 & [50%] \\core',
        '"',
        '',
        'Valley\n\nDeep Basin',
        'O\'Brien, "Big" Dan\nLogistics',
        'Acme, LLC *+? [tier-1]',
    ]

    regions_path = os.path.join(d, "regions.csv")
    records_path = os.path.join(d, "records.csv")
    combined_path = os.path.join(d, "combined.csv")

    # Write hostile regions.csv (starts with UTF-8 BOM, mixed CRLF, quotes, multiline)
    with open(regions_path, "wb") as f:
        f.write(b"\xef\xbb\xbfregion_id,region_name,zone,tax_rate\r\n")
        buf = []
        for i in range(1, n_regions + 1):
            rid = f"REG-{i:06d}"
            z = zones[rng.randrange(len(zones))]
            tx = tax_rates[rng.randrange(len(tax_rates))]
            r = rng.random()
            if r < 0.22:
                rname = _csv_escape(hostile_names[rng.randrange(len(hostile_names))])
            elif r < 0.26:
                rname = '""'  # explicitly empty quoted field
            else:
                rname = f"Region-{i}"
            eol = "\r\n" if (i % 5 == 0) else "\n"
            buf.append(f"{rid},{rname},{z},{tx:.4f}{eol}")
            if len(buf) >= 10_000:
                f.write("".join(buf).encode("utf-8"))
                buf.clear()
        if buf:
            f.write("".join(buf).encode("utf-8"))

    # Write hostile records.csv (starts with UTF-8 BOM, multiline, escaped quotes, trailing commas)
    with open(records_path, "wb") as f:
        f.write(b"\xef\xbb\xbfrecord_id,region_id,customer,amount,category\r\n")
        buf = []
        for i in range(1, n_records + 1):
            if rng.random() < 0.05:
                rid = f"REG-MISS-{rng.randint(1, 500):04d}"
            else:
                rid = f"REG-{rng.randint(1, n_regions):06d}"
            amt = rng.randint(100, 250_000) / 100.0
            cat = categories[rng.randrange(len(categories))]
            r = rng.random()
            if r < 0.28:
                cust = _csv_escape(hostile_names[rng.randrange(len(hostile_names))])
            elif r < 0.31:
                cust = '""'
            else:
                cust = f"Customer-{i}"
            # Also quote category occasionally with a comma
            if cat == "cloud" and (i % 17 == 0):
                cat_s = '"cloud, managed"'
            else:
                cat_s = cat
            eol = "\r\n" if (i % 4 == 0) else "\n"
            buf.append(f"{i},{rid},{cust},{amt:.2f},{cat_s}{eol}")
            if len(buf) >= 10_000:
                f.write("".join(buf).encode("utf-8"))
                buf.clear()
        if buf:
            f.write("".join(buf).encode("utf-8"))

    # Also build combined.csv for single-stream/stdin testing
    with open(combined_path, "wb") as out_f:
        with open(regions_path, "rb") as rf:
            shutil.copyfileobj(rf, out_f)
        out_f.write(b"---RECORDS---\n")
        with open(records_path, "rb") as recf:
            shutil.copyfileobj(recf, out_f)

    if compute_expected:
        # Independent reference oracle using Python's RFC 4180 stdlib csv.reader
        reg_map = {}
        with open(regions_path, "r", encoding="utf-8-sig", newline="") as f:
            reader = csv.reader(f)
            next(reader)  # header
            for row in reader:
                if not row:
                    continue
                reg_map[row[0]] = (row[2], float(row[3]))

        z_cnt = defaultdict(int)
        z_gross = defaultdict(float)
        z_tax = defaultdict(float)
        unmatched_cnt = 0
        unmatched_amt = 0.0

        with open(records_path, "r", encoding="utf-8-sig", newline="") as f:
            reader = csv.reader(f)
            next(reader)  # header
            for row in reader:
                if not row:
                    continue
                rid = row[1]
                amt = float(row[3])
                hit = reg_map.get(rid)
                if hit is not None:
                    z, tx = hit
                    z_cnt[z] += 1
                    z_gross[z] += amt
                    z_tax[z] += amt * tx
                else:
                    unmatched_cnt += 1
                    unmatched_amt += amt

        exp_lines = ["zone\trecords\tgross_total\ttax_total\tnet_total\n"]
        for z in sorted(z_cnt.keys()):
            g = z_gross[z]
            tx = z_tax[z]
            exp_lines.append(f"{z}\t{z_cnt[z]}\t{g:.2f}\t{tx:.2f}\t{g + tx:.2f}\n")
        if unmatched_cnt > 0:
            exp_lines.append(f"UNMATCHED\t{unmatched_cnt}\t{unmatched_amt:.2f}\t0.00\t{unmatched_amt:.2f}\n")

        with open(os.path.join(d, "expected.tsv"), "w", encoding="ascii", newline="\n") as f:
            f.writelines(exp_lines)

    dt = time.perf_counter() - t0
    print(f"[join]   Generated {n_regions:,} regions, {n_records:,} hostile records -> {d} ({dt:.2f}s)")


# =============================================================================
# Track 4: Traverse (Weighted Directed Graph + Shortest-Path Queries)
# =============================================================================
def gen_traverse(out_dir: str, cfg: dict, rng: random.Random, compute_expected: bool) -> None:
    t0 = time.perf_counter()
    d = os.path.join(out_dir, "traverse")
    os.makedirs(d, exist_ok=True)

    n_nodes = cfg["traverse_nodes"]
    n_edges = cfg["traverse_edges"]
    n_queries = cfg["traverse_queries"]

    main_n = max(10, int(n_nodes * 0.95))
    island_n = n_nodes - main_n

    adj = [[] for _ in range(n_nodes)] if compute_expected else None
    edge_lines = ["src\tdst\tweight\n"]
    comb_lines = ["# Speed Demon II synthetic directed weighted graph\n"]

    edges_added = 0

    def add_edge(u: int, v: int, w: int) -> None:
        nonlocal edges_added
        edge_lines.append(f"{u}\t{v}\t{w}\n")
        comb_lines.append(f"E\t{u}\t{v}\t{w}\n")
        if adj is not None:
            adj[u].append((v, w))
        edges_added += 1

    # 1. Connected directed ring backbone in main component
    for u in range(main_n):
        v = (u + 1) % main_n
        add_edge(u, v, rng.randint(1, 50))
        if edges_added >= n_edges:
            break

    # 2. Connected directed ring in disconnected island
    if island_n >= 2:
        for i in range(island_n):
            if edges_added >= n_edges:
                break
            u = main_n + i
            v = main_n + ((i + 1) % island_n)
            add_edge(u, v, rng.randint(1, 50))

    # 3. Local chords + random long-range shortcuts (staying within components)
    while edges_added < n_edges:
        if island_n >= 3 and rng.random() < 0.04:
            u = main_n + rng.randrange(island_n)
            v = main_n + rng.randrange(island_n)
            if u == v:
                v = main_n + ((v - main_n + 1) % island_n)
            w = rng.randint(1, 500)
        else:
            u = rng.randrange(main_n)
            if rng.random() < 0.5:
                v = (u + rng.randint(2, min(32, main_n - 1))) % main_n
                w = rng.randint(5, 120)
            else:
                v = rng.randrange(main_n)
                if v == u:
                    v = (u + 1) % main_n
                w = rng.randint(10, 500)
        add_edge(u, v, w)

    # Generate shortest-path queries (reachable, unreachable across island, and self-loop)
    queries = []
    # Guarantee at least 1 self-query and 1 unreachable query
    queries.append((0, 0))
    if island_n >= 1:
        queries.append((0, main_n))
        queries.append((main_n, 0))

    while len(queries) < n_queries:
        r = rng.random()
        if r < 0.04:
            s = rng.randrange(n_nodes)
            t = s
        elif r < 0.14 and island_n >= 1:
            s = rng.randrange(main_n)
            t = main_n + rng.randrange(island_n)
        else:
            s = rng.randrange(main_n)
            t = rng.randrange(main_n)
        queries.append((s, t))
    queries = queries[:n_queries]

    q_lines = ["src\tdst\n"]
    for s, t in queries:
        q_lines.append(f"{s}\t{t}\n")
        comb_lines.append(f"Q\t{s}\t{t}\n")

    with open(os.path.join(d, "edges.tsv"), "w", encoding="ascii", newline="\n") as f:
        f.writelines(edge_lines)
    with open(os.path.join(d, "queries.tsv"), "w", encoding="ascii", newline="\n") as f:
        f.writelines(q_lines)
    with open(os.path.join(d, "combined.tsv"), "w", encoding="ascii", newline="\n") as f:
        f.writelines(comb_lines)

    if compute_expected:
        exp_lines = ["src\tdst\tdistance\n"]
        INF = math.inf
        for s, t in queries:
            if s == t:
                exp_lines.append(f"{s}\t{t}\t0\n")
                continue
            dist = [INF] * n_nodes
            dist[s] = 0
            pq = [(0, s)]
            ans = None
            while pq:
                cd, u = heapq.heappop(pq)
                if cd != dist[u]:
                    continue
                if u == t:
                    ans = cd
                    break
                for v, w in adj[u]:
                    nd = cd + w
                    if nd < dist[v]:
                        dist[v] = nd
                        heapq.heappush(pq, (nd, v))
            if ans is None:
                exp_lines.append(f"{s}\t{t}\tINF\n")
            else:
                exp_lines.append(f"{s}\t{t}\t{ans}\n")

        with open(os.path.join(d, "expected.tsv"), "w", encoding="ascii", newline="\n") as f:
            f.writelines(exp_lines)

    dt = time.perf_counter() - t0
    print(f"[traverse] Generated {n_nodes:,} nodes, {edges_added:,} edges, {n_queries:,} queries -> {d} ({dt:.2f}s)")


# =============================================================================
# Optional Verification Runner (honestly checks installed runtimes only)
# =============================================================================
def verify_tracks(out_dir: str, repo_root: str, tracks: list) -> int:
    print("\n=== Verification against Python reference outputs ===")
    failures = 0

    def run_check(label: str, cmd: list, expected_path: str, stdin_path: str = None):
        nonlocal failures
        if not os.path.exists(expected_path):
            print(f"  [SKIP] {label}: missing {expected_path} (re-run without --no-expected)")
            return
        t0 = time.perf_counter()
        if stdin_path:
            with open(stdin_path, "rb") as fin:
                proc = subprocess.run(cmd, stdin=fin, capture_output=True)
        else:
            proc = subprocess.run(cmd, capture_output=True)
        dt = (time.perf_counter() - t0) * 1000.0
        if proc.returncode != 0:
            failures += 1
            print(f"  [FAIL] {label}: exit {proc.returncode}\n{proc.stderr.decode('utf-8', 'replace')}")
            return
        with open(expected_path, "rb") as f:
            expected = f.read()
        if proc.stdout == expected:
            print(f"  [PASS] {label} ({dt:.1f} ms) — exact byte-for-byte match")
        else:
            failures += 1
            got_lines = proc.stdout.decode("utf-8", "replace").splitlines()
            exp_lines = expected.decode("utf-8", "replace").splitlines()
            print(f"  [FAIL] {label} ({dt:.1f} ms) — mismatch (got {len(got_lines)} lines, expected {len(exp_lines)})")
            for idx, (g, e) in enumerate(zip(got_lines, exp_lines), 1):
                if g != e:
                    print(f"         First diff at line {idx}:\n           got: {g!r}\n           exp: {e!r}")
                    break

    if "ingest" in tracks:
        perl = shutil.which("perl")
        exp = os.path.join(out_dir, "ingest", "expected.tsv")
        inp = os.path.join(out_dir, "ingest", "logs.txt")
        script = os.path.join(repo_root, "tracks", "ingest.pl")
        if perl:
            run_check("ingest (perl, file arg)", [perl, script, inp], exp)
            run_check("ingest (perl, stdin)", [perl, script], exp, stdin_path=inp)
        else:
            print("  [SKIP] ingest: perl not installed")

    if "index" in tracks:
        lua = shutil.which("lua5.4") or shutil.which("lua")
        exp = os.path.join(out_dir, "index", "expected.tsv")
        docs = os.path.join(out_dir, "index", "docs.tsv")
        qs = os.path.join(out_dir, "index", "queries.tsv")
        comb = os.path.join(out_dir, "index", "combined.tsv")
        script = os.path.join(repo_root, "tracks", "index.lua")
        if lua:
            run_check("index (lua, 2-file)", [lua, script, docs, qs], exp)
            run_check("index (lua, stdin)", [lua, script], exp, stdin_path=comb)
        else:
            print("  [SKIP] index: lua5.4/lua not installed in this environment")

    if "join" in tracks:
        exp = os.path.join(out_dir, "join", "expected.tsv")
        reg = os.path.join(out_dir, "join", "regions.csv")
        rec = os.path.join(out_dir, "join", "records.csv")
        comb = os.path.join(out_dir, "join", "combined.csv")
        script = os.path.join(repo_root, "tracks", "join.awk")
        for awk_name in ("mawk", "gawk"):
            awk_bin = shutil.which(awk_name)
            if awk_bin:
                run_check(f"join ({awk_name}, 2-file)", [awk_bin, "-f", script, reg, rec], exp)
                run_check(f"join ({awk_name}, stdin)", [awk_bin, "-f", script], exp, stdin_path=comb)
            else:
                print(f"  [SKIP] join ({awk_name}): not installed")

    if "traverse" in tracks:
        ruby = shutil.which("ruby")
        exp = os.path.join(out_dir, "traverse", "expected.tsv")
        edges = os.path.join(out_dir, "traverse", "edges.tsv")
        qs = os.path.join(out_dir, "traverse", "queries.tsv")
        comb = os.path.join(out_dir, "traverse", "combined.tsv")
        script = os.path.join(repo_root, "tracks", "traverse.rb")
        if ruby:
            run_check("traverse (ruby, 2-file)", [ruby, script, edges, qs], exp)
            run_check("traverse (ruby, stdin)", [ruby, script], exp, stdin_path=comb)
        else:
            print("  [SKIP] traverse: ruby not installed in this environment")

    return failures


def main() -> int:
    parser = argparse.ArgumentParser(description="Speed Demon II synthetic data generator & verifier")
    parser.add_argument("--scale", choices=list(SCALES.keys()), default="small", help="Dataset scale preset")
    parser.add_argument("--tracks", default="all", help="Comma-separated tracks or 'all'")
    parser.add_argument("--out-dir", default="data", help="Output directory for generated datasets")
    parser.add_argument("--seed", type=int, default=20270129, help="Deterministic PRNG seed")
    parser.add_argument("--no-expected", action="store_true", help="Skip computing Python reference outputs")
    parser.add_argument("--verify", action="store_true", help="Verify installed track runtimes against expected.tsv")
    args = parser.parse_args()

    all_tracks = ["ingest", "index", "join", "traverse"]
    if args.tracks == "all":
        selected = all_tracks
    else:
        selected = [t.strip() for t in args.tracks.split(",") if t.strip()]
        for t in selected:
            if t not in all_tracks:
                parser.error(f"Unknown track: {t}")

    cfg = SCALES[args.scale]
    compute_expected = not args.no_expected

    print(f"Speed Demon II Generator — scale={args.scale}, seed={args.seed}, tracks={','.join(selected)}")
    # Use isolated per-track RNG streams so --tracks subset generates identical files
    if "ingest" in selected:
        gen_ingest(args.out_dir, cfg, random.Random(args.seed + 1), compute_expected)
    if "index" in selected:
        gen_index(args.out_dir, cfg, random.Random(args.seed + 2), compute_expected)
    if "join" in selected:
        gen_join(args.out_dir, cfg, random.Random(args.seed + 3), compute_expected)
    if "traverse" in selected:
        gen_traverse(args.out_dir, cfg, random.Random(args.seed + 4), compute_expected)

    if args.verify:
        repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        return 1 if verify_tracks(args.out_dir, repo_root, selected) else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
