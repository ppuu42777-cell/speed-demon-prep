#!/usr/bin/env ruby
# frozen_string_literal: true

# Speed Demon II — Track 4: Traverse (Ruby, stock stdlib only)
# Workload: ~174k nodes, ~500k directed weighted edges, ~200 shortest-path queries
#
# Invocation (2-file mode OR single-stream/stdin mode):
#   ruby tracks/traverse.rb edges.tsv queries.tsv
#   ruby tracks/traverse.rb combined.tsv
#   ruby tracks/traverse.rb < combined.tsv
#
# Optional flags (before file arguments):
#   --undirected   Treat edges as bidirectional
#   --path         Append reconstructed shortest path as 4th column
#   --float        Parse edge weights as floating-point instead of integers
#
# Input formats:
#   2-file mode:
#     edges.tsv:   <u_id> <v_id> <weight>   (tab or space separated; # comments skipped)
#     queries.tsv: <src_id> <dst_id>
#   1-file / stdin mode:
#     E <u_id> <v_id> <weight>
#     Q <src_id> <dst_id>
#     (Also supports untagged edges followed by '---QUERIES---' and untagged queries)
#
# Output (TSV, in query input order):
#   src	dst	distance          (or 'INF' if unreachable; + '\tpath' if --path)
#
# Optimizations:
#   - Compressed Sparse Row (CSR) flat arrays: zero per-node/per-edge objects
#   - Dense 0..N-1 integer node IDs mapped once during load
#   - Generation-stamped seen[]/dist[] arrays: O(1) reset across 200 queries
#   - Inline 0-indexed parallel-array binary min-heap (heap_d[], heap_u[]):
#     zero per-push tuple allocations and zero heap method-call overhead
#   - Lazy deletion + immediate early exit when target node is popped

# --- Spec-adaptation knobs (update on Jan 27 spec release) ---
undirected    = false
show_path     = false
float_weights = false

args = []
ARGV.each do |a|
  case a
  when '--undirected'
    undirected = true
  when '--path'
    show_path = true
  when '--float'
    float_weights = true
  else
    args << a
  end
end

# ---------------------------------------------------------------------------
# 1. Input Parsing & Node ID Compaction
# ---------------------------------------------------------------------------
node_map = {}
ext_ids  = []
raw_u    = []
raw_v    = []
raw_w    = []
queries  = []

load_edges_io = lambda do |io|
  io.each_line do |line|
    b = line.getbyte(0)
    next if b.nil? || b == 35 || b == 10 || b == 13 # '#', '\n', '\r'

    parts = line.split
    next if parts.length < 3

    ws = parts[2]
    wb = ws.getbyte(0)
    next if wb.nil? || wb < 48 || wb > 57 # skip non-numeric header row

    w = float_weights ? ws.to_f : ws.to_i
    su = parts[0]
    sv = parts[1]
    u = node_map[su]
    if u.nil?
      u = ext_ids.length
      node_map[su] = u
      ext_ids << su
    end
    v = node_map[sv]
    if v.nil?
      v = ext_ids.length
      node_map[sv] = v
      ext_ids << sv
    end

    raw_u << u
    raw_v << v
    raw_w << w
    if undirected
      raw_u << v
      raw_v << u
      raw_w << w
    end
  end
end

load_queries_io = lambda do |io|
  io.each_line do |line|
    b = line.getbyte(0)
    next if b.nil? || b == 35 || b == 10 || b == 13

    parts = line.split
    next if parts.length < 2
    next if parts[0] == 'src' && parts[1] == 'dst'

    queries << [parts[0], parts[1]]
  end
end

load_combined_io = lambda do |io|
  in_queries = false
  io.each_line do |line|
    b = line.getbyte(0)
    next if b.nil? || b == 35 || b == 10 || b == 13

    parts = line.split
    next if parts.empty?

    tag = parts[0]
    if tag == '---QUERIES---'
      in_queries = true
      next
    end

    if tag == 'E' && parts.length >= 4
      ws = parts[3]
      w = float_weights ? ws.to_f : ws.to_i
      su = parts[1]
      sv = parts[2]
      u = node_map[su]
      if u.nil?
        u = ext_ids.length
        node_map[su] = u
        ext_ids << su
      end
      v = node_map[sv]
      if v.nil?
        v = ext_ids.length
        node_map[sv] = v
        ext_ids << sv
      end
      raw_u << u
      raw_v << v
      raw_w << w
      if undirected
        raw_u << v
        raw_v << u
        raw_w << w
      end
    elsif tag == 'Q' && parts.length >= 3
      queries << [parts[1], parts[2]]
    elsif in_queries && parts.length >= 2
      next if parts[0] == 'src' && parts[1] == 'dst'

      queries << [parts[0], parts[1]]
    elsif !in_queries && parts.length >= 3
      ws = parts[2]
      wb = ws.getbyte(0)
      next if wb.nil? || wb < 48 || wb > 57

      w = float_weights ? ws.to_f : ws.to_i
      su = parts[0]
      sv = parts[1]
      u = node_map[su]
      if u.nil?
        u = ext_ids.length
        node_map[su] = u
        ext_ids << su
      end
      v = node_map[sv]
      if v.nil?
        v = ext_ids.length
        node_map[sv] = v
        ext_ids << sv
      end
      raw_u << u
      raw_v << v
      raw_w << w
      if undirected
        raw_u << v
        raw_v << u
        raw_w << w
      end
    end
  end
end

if args.length >= 2
  File.open(args[0], 'rb') { |f| load_edges_io.call(f) }
  File.open(args[1], 'rb') { |f| load_queries_io.call(f) }
elsif args.length == 1 && args[0] != '-'
  File.open(args[0], 'rb') { |f| load_combined_io.call(f) }
else
  load_combined_io.call($stdin)
end

# ---------------------------------------------------------------------------
# 2. Build Compressed Sparse Row (CSR) Graph
# ---------------------------------------------------------------------------
num_nodes = ext_ids.length
num_edges = raw_u.length

deg = Array.new(num_nodes, 0)
i = 0
while i < num_edges
  deg[raw_u[i]] += 1
  i += 1
end

offsets = Array.new(num_nodes + 1, 0)
u = 0
while u < num_nodes
  offsets[u + 1] = offsets[u] + deg[u]
  u += 1
end

cursor = offsets.dup
adj_to = Array.new(num_edges, 0)
adj_wt = Array.new(num_edges, 0)
i = 0
while i < num_edges
  src = raw_u[i]
  pos = cursor[src]
  adj_to[pos] = raw_v[i]
  adj_wt[pos] = raw_w[i]
  cursor[src] = pos + 1
  i += 1
end

# Release temporary edge buffers before Dijkstra
raw_u = nil
raw_v = nil
raw_w = nil
deg = nil
cursor = nil

# ---------------------------------------------------------------------------
# 3. Dijkstra with O(1) Generation Reset & Parallel-Array Binary Min-Heap
# ---------------------------------------------------------------------------
dist   = Array.new(num_nodes, 0)
seen   = Array.new(num_nodes, 0)
parent = show_path ? Array.new(num_nodes, -1) : nil
heap_d = Array.new(4096)
heap_u = Array.new(4096)

out = []
out << (show_path ? "src\tdst\tdistance\tpath\n" : "src\tdst\tdistance\n")

qid = 0
queries.each do |q|
  src_label = q[0]
  dst_label = q[1]
  s = node_map[src_label]
  t = node_map[dst_label]

  if s.nil? || t.nil?
    out << (show_path ? "#{src_label}\t#{dst_label}\tINF\t-\n" : "#{src_label}\t#{dst_label}\tINF\n")
    next
  end

  if s == t
    zero_str = float_weights ? '0.0000' : '0'
    out << (show_path ? "#{src_label}\t#{dst_label}\t#{zero_str}\t#{src_label}\n" : "#{src_label}\t#{dst_label}\t#{zero_str}\n")
    next
  end

  qid += 1
  seen[s] = qid
  dist[s] = 0
  parent[s] = -1 if show_path
  heap_d[0] = 0
  heap_u[0] = s
  hsize = 1
  ans = nil

  while hsize > 0
    # Pop minimum from 0-indexed binary min-heap (hole sift-down)
    d = heap_d[0]
    u = heap_u[0]
    hsize -= 1
    if hsize > 0
      ld = heap_d[hsize]
      lu = heap_u[hsize]
      idx = 0
      half = hsize >> 1
      while idx < half
        c = (idx << 1) + 1
        r = c + 1
        c = r if r < hsize && heap_d[r] < heap_d[c]
        break if ld <= heap_d[c]

        heap_d[idx] = heap_d[c]
        heap_u[idx] = heap_u[c]
        idx = c
      end
      heap_d[idx] = ld
      heap_u[idx] = lu
    end

    # Skip stale lazy-deletion entry
    next if d != dist[u]

    # Early exit when target is settled
    if u == t
      ans = d
      break
    end

    # Relax outgoing edges in contiguous CSR slice
    e = offsets[u]
    e_end = offsets[u + 1]
    while e < e_end
      v = adj_to[e]
      nd = d + adj_wt[e]
      if seen[v] != qid || nd < dist[v]
        seen[v] = qid
        dist[v] = nd
        parent[v] = u if show_path

        # Push (nd, v) into 0-indexed binary min-heap (hole sift-up)
        idx = hsize
        hsize += 1
        while idx > 0
          p = (idx - 1) >> 1
          pd = heap_d[p]
          break if pd <= nd

          heap_d[idx] = pd
          heap_u[idx] = heap_u[p]
          idx = p
        end
        heap_d[idx] = nd
        heap_u[idx] = v
      end
      e += 1
    end
  end

  if ans.nil?
    out << (show_path ? "#{src_label}\t#{dst_label}\tINF\t-\n" : "#{src_label}\t#{dst_label}\tINF\n")
  else
    dist_str = float_weights ? format('%.4f', ans) : ans.to_s
    if show_path
      rev = []
      cur = t
      while cur != -1
        rev << ext_ids[cur]
        cur = parent[cur]
      end
      rev.reverse!
      out << "#{src_label}\t#{dst_label}\t#{dist_str}\t#{rev.join('->')}\n"
    else
      out << "#{src_label}\t#{dst_label}\t#{dist_str}\n"
    end
  end
end

$stdout.write(out.join)
