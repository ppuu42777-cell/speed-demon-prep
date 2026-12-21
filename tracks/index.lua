#!/usr/bin/env lua5.4
-- Speed Demon II — Track 2: Index (Lua 5.4, stock stdlib only)
-- Workload: ~25k documents, ~5k boolean (AND/OR/NOT/parens) + quoted phrase queries
--
-- Invocation (2-file mode OR single-stream/stdin mode):
--   lua5.4 tracks/index.lua docs.tsv queries.tsv
--   lua5.4 tracks/index.lua combined.tsv
--   lua5.4 tracks/index.lua < combined.tsv
--
-- Input formats:
--   2-file mode:
--     docs.tsv:    <doc_id>\t<text>
--     queries.tsv: <query_id>\t<query_expr>
--   1-file / stdin mode:
--     DOC\t<doc_id>\t<text>
--     QUERY\t<query_id>\t<query_expr>
--
-- Output (TSV, in query input order):
--   query_id	count	top_docs
--   (top_docs = first TOP_K ascending doc_ids comma-separated, or '-' if count == 0)
--
-- Optimizations:
--   - All hot stdlib functions localized to VM registers
--   - Whole-stream bulk read (avoids per-line C call overhead)
--   - Native Lua 5.4 64-bit bit-packed positional postings: (doc_id << 24) | pos
--     (zero per-(term,doc) sub-tables -> minimal memory & GC pressure)
--   - Smallest-first multi-way AND intersection with galloping search O(|A| log(|B|/|A|))
--   - Direct AND-NOT set difference (avoids materializing complement of entire corpus)
--   - Monotone galloping cursors for exact consecutive-position phrase verification

-- --- Spec-adaptation knobs (update on Jan 27 spec release) ---
local TOP_K    = 10
local POS_BITS = 24
local TOKEN_PAT = "[a-z0-9]+"

-- Localize hot standard library functions for Lua 5.4 VM register speed
local string_gmatch = string.gmatch
local string_lower  = string.lower
local string_find   = string.find
local string_sub    = string.sub
local string_byte   = string.byte
local table_sort    = table.sort
local table_concat  = table.concat
local math_tointeger = math.tointeger
local io_open       = io.open
local io_stdin      = io.stdin
local io_write      = io.write

local EMPTY_LIST = {}

-- ---------------------------------------------------------------------------
-- 1. Input Loading
-- ---------------------------------------------------------------------------
local raw_docs = {}     -- array of { id_raw, id_key, text }
local raw_queries = {}  -- array of { qid, expr }
local all_numeric_ids = true
local docs_sorted = true

local function strip_cr(s)
    local n = #s
    if n > 0 and string_byte(s, n) == 13 then
        return string_sub(s, 1, n - 1)
    end
    return s
end

local function add_raw_doc(id_str, text)
    local num = math_tointeger(id_str)
    if num == nil then
        all_numeric_ids = false
    end
    local idx = #raw_docs + 1
    raw_docs[idx] = { id_str, num, text }
end

local function parse_docs_blob(blob)
    for line in string_gmatch(blob, "[^\n]+") do
        line = strip_cr(line)
        if line ~= "" and string_byte(line, 1) ~= 35 then -- '#'
            local tab = string_find(line, "\t", 1, true)
            if tab then
                add_raw_doc(string_sub(line, 1, tab - 1), string_sub(line, tab + 1))
            end
        end
    end
end

local function parse_queries_blob(blob)
    for line in string_gmatch(blob, "[^\n]+") do
        line = strip_cr(line)
        if line ~= "" and string_byte(line, 1) ~= 35 then
            local tab = string_find(line, "\t", 1, true)
            if tab then
                raw_queries[#raw_queries + 1] = {
                    string_sub(line, 1, tab - 1),
                    string_sub(line, tab + 1),
                }
            end
        end
    end
end

local function parse_combined_blob(blob)
    for line in string_gmatch(blob, "[^\n]+") do
        line = strip_cr(line)
        if line ~= "" and string_byte(line, 1) ~= 35 then
            local t1 = string_find(line, "\t", 1, true)
            if t1 then
                local tag = string_sub(line, 1, t1 - 1)
                local t2 = string_find(line, "\t", t1 + 1, true)
                if t2 then
                    local id_str = string_sub(line, t1 + 1, t2 - 1)
                    local payload = string_sub(line, t2 + 1)
                    if tag == "DOC" or tag == "D" then
                        add_raw_doc(id_str, payload)
                    elseif tag == "QUERY" or tag == "Q" then
                        raw_queries[#raw_queries + 1] = { id_str, payload }
                    end
                end
            end
        end
    end
end

local function read_all(path)
    if path == nil or path == "-" then
        return io_stdin:read("a") or ""
    end
    local f, err = io_open(path, "rb")
    if not f then
        io.stderr:write("Error opening " .. tostring(path) .. ": " .. tostring(err) .. "\n")
        os.exit(1)
    end
    local data = f:read("a") or ""
    f:close()
    return data
end

local argc = arg and #arg or 0
if argc >= 2 then
    parse_docs_blob(read_all(arg[1]))
    parse_queries_blob(read_all(arg[2]))
elseif argc == 1 then
    parse_combined_blob(read_all(arg[1]))
else
    parse_combined_blob(read_all(nil))
end

-- Ensure internal doc IDs 1..N follow deterministic ascending external doc_id order
local num_docs = #raw_docs
if num_docs > 1 then
    if all_numeric_ids then
        for i = 2, num_docs do
            if raw_docs[i][2] < raw_docs[i - 1][2] then
                docs_sorted = false
                break
            end
        end
        if not docs_sorted then
            table_sort(raw_docs, function(a, b) return a[2] < b[2] end)
        end
    else
        for i = 2, num_docs do
            if raw_docs[i][1] < raw_docs[i - 1][1] then
                docs_sorted = false
                break
            end
        end
        if not docs_sorted then
            table_sort(raw_docs, function(a, b) return a[1] < b[1] end)
        end
    end
end

-- ---------------------------------------------------------------------------
-- 2. Inverted Index Construction (64-bit packed positional postings)
-- ---------------------------------------------------------------------------
local ext_ids = {}        -- internal_id -> external doc_id string
local all_docs = {}       -- {1, 2, ..., num_docs} for standalone NOT queries
local doc_postings = {}   -- term -> sorted array of internal doc_ids
local pos_postings = {}   -- term -> sorted array of (internal_id << POS_BITS) | pos
local last_doc = {}       -- term -> last internal doc_id indexed (O(1) dedup)

for d = 1, num_docs do
    local entry = raw_docs[d]
    ext_ids[d] = entry[1]
    all_docs[d] = d
    local d_shift = d << POS_BITS
    local pos = 0
    for tok in string_gmatch(string_lower(entry[3]), TOKEN_PAT) do
        pos = pos + 1
        local plist = doc_postings[tok]
        if plist == nil then
            doc_postings[tok] = { d }
            pos_postings[tok] = { d_shift | pos }
            last_doc[tok] = d
        else
            if last_doc[tok] ~= d then
                plist[#plist + 1] = d
                last_doc[tok] = d
            end
            local pp = pos_postings[tok]
            pp[#pp + 1] = d_shift | pos
        end
    end
    raw_docs[d] = nil -- release document text immediately
end
raw_docs = nil
last_doc = nil

-- ---------------------------------------------------------------------------
-- 3. Sorted Posting Set Operations (Galloping Search + Two-Pointer)
-- ---------------------------------------------------------------------------
-- Returns smallest index in [lo..hi] with arr[idx] >= target, or hi + 1.
local function gallop_ge(arr, lo, hi, target)
    if lo > hi or arr[lo] >= target then
        return lo
    end
    if arr[hi] < target then
        return hi + 1
    end
    local step = 1
    local prev = lo
    local cur = lo + 1
    while cur <= hi and arr[cur] < target do
        prev = cur
        step = step << 1
        cur = lo + step
    end
    local l = prev + 1
    local r = (cur <= hi) and cur or hi
    while l < r do
        local mid = (l + r) >> 1
        if arr[mid] < target then
            l = mid + 1
        else
            r = mid
        end
    end
    return l
end

local function intersect_sorted(a, b)
    local na, nb = #a, #b
    if na == 0 or nb == 0 then return EMPTY_LIST end
    if na > nb then
        a, b = b, a
        na, nb = nb, na
    end
    local out = {}
    local k = 0
    if nb > (na << 2) then
        local j = 1
        for i = 1, na do
            local target = a[i]
            j = gallop_ge(b, j, nb, target)
            if j > nb then break end
            if b[j] == target then
                k = k + 1
                out[k] = target
                j = j + 1
            end
        end
    else
        local i, j = 1, 1
        while i <= na and j <= nb do
            local va, vb = a[i], b[j]
            if va == vb then
                k = k + 1
                out[k] = va
                i = i + 1
                j = j + 1
            elseif va < vb then
                i = i + 1
            else
                j = j + 1
            end
        end
    end
    return out
end

local function union_sorted(a, b)
    local na, nb = #a, #b
    if na == 0 then return b end
    if nb == 0 then return a end
    local out = {}
    local k = 0
    local i, j = 1, 1
    while i <= na and j <= nb do
        local va, vb = a[i], b[j]
        if va == vb then
            k = k + 1
            out[k] = va
            i = i + 1
            j = j + 1
        elseif va < vb then
            k = k + 1
            out[k] = va
            i = i + 1
        else
            k = k + 1
            out[k] = vb
            j = j + 1
        end
    end
    while i <= na do
        k = k + 1
        out[k] = a[i]
        i = i + 1
    end
    while j <= nb do
        k = k + 1
        out[k] = b[j]
        j = j + 1
    end
    return out
end

-- Set difference a \ b on sorted arrays
local function diff_sorted(a, b)
    local na, nb = #a, #b
    if na == 0 then return EMPTY_LIST end
    if nb == 0 then return a end
    local out = {}
    local k = 0
    if nb > (na << 2) then
        local j = 1
        for i = 1, na do
            local va = a[i]
            j = gallop_ge(b, j, nb, va)
            if j > nb then
                for r = i, na do
                    k = k + 1
                    out[k] = a[r]
                end
                break
            elseif b[j] == va then
                j = j + 1
            else
                k = k + 1
                out[k] = va
            end
        end
    else
        local i, j = 1, 1
        while i <= na and j <= nb do
            local va, vb = a[i], b[j]
            if va == vb then
                i = i + 1
                j = j + 1
            elseif va < vb then
                k = k + 1
                out[k] = va
                i = i + 1
            else
                j = j + 1
            end
        end
        while i <= na do
            k = k + 1
            out[k] = a[i]
            i = i + 1
        end
    end
    return out
end

local function intersect_many(lists)
    local m = #lists
    if m == 0 then return EMPTY_LIST end
    if m == 1 then return lists[1] end
    if m == 2 then return intersect_sorted(lists[1], lists[2]) end
    table_sort(lists, function(a, b) return #a < #b end)
    local acc = lists[1]
    for i = 2, m do
        if #acc == 0 then return EMPTY_LIST end
        acc = intersect_sorted(acc, lists[i])
    end
    return acc
end

-- ---------------------------------------------------------------------------
-- 4. Exact Phrase Evaluation (Monotone Galloping over Packed Positions)
-- ---------------------------------------------------------------------------
local function eval_phrase(terms)
    local m = #terms
    if m == 0 then return EMPTY_LIST end
    if m == 1 then return doc_postings[terms[1]] or EMPTY_LIST end

    -- Gather unique doc posting lists to filter candidate documents first
    local unique_lists = {}
    local seen_term = {}
    local pps = {}
    local pplens = {}
    for k = 1, m do
        local t = terms[k]
        local dl = doc_postings[t]
        if dl == nil then return EMPTY_LIST end
        if not seen_term[t] then
            seen_term[t] = true
            unique_lists[#unique_lists + 1] = dl
        end
        local pp = pos_postings[t]
        pps[k] = pp
        pplens[k] = #pp
    end

    local cands = intersect_many(unique_lists)
    local nc = #cands
    if nc == 0 then return EMPTY_LIST end

    -- Monotone cursors per phrase slot (handles repeated terms in phrase cleanly)
    local ptrs = {}
    local starts = {}
    local ends = {}
    local curs = {}
    for k = 1, m do
        ptrs[k] = 1
    end

    local out = {}
    local out_n = 0
    local pp1 = pps[1]

    for ci = 1, nc do
        local d = cands[ci]
        local lo_key = d << POS_BITS
        local hi_key = (d + 1) << POS_BITS

        -- Locate [starts[k]..ends[k]] slice for doc d in each slot's packed array
        for k = 1, m do
            local pp = pps[k]
            local plen = pplens[k]
            local s = gallop_ge(pp, ptrs[k], plen, lo_key)
            local e = gallop_ge(pp, s, plen, hi_key) - 1
            starts[k] = s
            ends[k] = e
            curs[k] = s
            ptrs[k] = e + 1
        end

        -- Verify existence of base in slot 1 such that base + (k-1) exists in slot k
        local s1, e1 = starts[1], ends[1]
        for i1 = s1, e1 do
            local base = pp1[i1]
            local matched = true
            local exhausted = false
            for k = 2, m do
                local target = base + (k - 1)
                local ppk = pps[k]
                local ek = ends[k]
                local ck = curs[k]
                while ck <= ek and ppk[ck] < target do
                    ck = ck + 1
                end
                curs[k] = ck
                if ck > ek then
                    matched = false
                    exhausted = true
                    break
                end
                if ppk[ck] ~= target then
                    matched = false
                    break
                end
            end
            if matched then
                out_n = out_n + 1
                out[out_n] = d
                break
            end
            if exhausted then
                break
            end
        end
    end

    return out
end

-- ---------------------------------------------------------------------------
-- 5. Boolean + Phrase Query Lexer, Parser & Evaluator
--    Precedence: NOT > AND (explicit or implicit) > OR, with (...) grouping
-- ---------------------------------------------------------------------------
local function lex_query(q)
    local tokens = {}
    local nt = 0
    local i = 1
    local n = #q

    while i <= n do
        local b = string_byte(q, i)
        if b == 32 or b == 9 or b == 13 or b == 10 then
            i = i + 1
        elseif b == 40 then -- '('
            nt = nt + 1; tokens[nt] = { t = "LPAREN" }
            i = i + 1
        elseif b == 41 then -- ')'
            nt = nt + 1; tokens[nt] = { t = "RPAREN" }
            i = i + 1
        elseif b == 34 then -- '"'
            local j = string_find(q, '"', i + 1, true)
            local inner
            if j then
                inner = string_sub(q, i + 1, j - 1)
                i = j + 1
            else
                inner = string_sub(q, i + 1)
                i = n + 1
            end
            local words = {}
            for w in string_gmatch(string_lower(inner), TOKEN_PAT) do
                words[#words + 1] = w
            end
            nt = nt + 1
            if #words == 1 then
                tokens[nt] = { t = "TERM", v = words[1] }
            else
                tokens[nt] = { t = "PHRASE", v = words }
            end
        else
            local j = i
            while j <= n do
                local c = string_byte(q, j)
                if c == 32 or c == 9 or c == 13 or c == 10 or c == 40 or c == 41 or c == 34 then
                    break
                end
                j = j + 1
            end
            local word = string_sub(q, i, j - 1)
            i = j
            if word == "AND" then
                nt = nt + 1; tokens[nt] = { t = "AND" }
            elseif word == "OR" then
                nt = nt + 1; tokens[nt] = { t = "OR" }
            elseif word == "NOT" then
                nt = nt + 1; tokens[nt] = { t = "NOT" }
            else
                local words = {}
                for w in string_gmatch(string_lower(word), TOKEN_PAT) do
                    words[#words + 1] = w
                end
                if #words == 1 then
                    nt = nt + 1; tokens[nt] = { t = "TERM", v = words[1] }
                elseif #words > 1 then
                    nt = nt + 1; tokens[nt] = { t = "PHRASE", v = words }
                end
            end
        end
    end
    return tokens
end

local function parse_query(q)
    local tokens = lex_query(q)
    local pos = 1
    local nt = #tokens

    local parse_or, parse_and, parse_not, parse_primary

    parse_primary = function()
        if pos > nt then return { op = "EMPTY" } end
        local tok = tokens[pos]
        if tok.t == "LPAREN" then
            pos = pos + 1
            local node = parse_or()
            if pos <= nt and tokens[pos].t == "RPAREN" then
                pos = pos + 1
            end
            return node
        elseif tok.t == "TERM" then
            pos = pos + 1
            return { op = "TERM", v = tok.v }
        elseif tok.t == "PHRASE" then
            pos = pos + 1
            return { op = "PHRASE", v = tok.v }
        end
        pos = pos + 1
        return { op = "EMPTY" }
    end

    parse_not = function()
        if pos <= nt and tokens[pos].t == "NOT" then
            pos = pos + 1
            return { op = "NOT", child = parse_not() }
        end
        return parse_primary()
    end

    parse_and = function()
        local children = { parse_not() }
        while pos <= nt do
            local tt = tokens[pos].t
            if tt == "AND" then
                pos = pos + 1
                children[#children + 1] = parse_not()
            elseif tt == "NOT" or tt == "LPAREN" or tt == "TERM" or tt == "PHRASE" then
                -- Implicit AND between adjacent terms/phrases/groups
                children[#children + 1] = parse_not()
            else
                break
            end
        end
        if #children == 1 then return children[1] end
        return { op = "AND", children = children }
    end

    parse_or = function()
        local children = { parse_and() }
        while pos <= nt and tokens[pos].t == "OR" do
            pos = pos + 1
            children[#children + 1] = parse_and()
        end
        if #children == 1 then return children[1] end
        return { op = "OR", children = children }
    end

    if nt == 0 then return { op = "EMPTY" } end
    return parse_or()
end

local function eval_ast(node)
    local op = node.op
    if op == "TERM" then
        return doc_postings[node.v] or EMPTY_LIST
    elseif op == "PHRASE" then
        return eval_phrase(node.v)
    elseif op == "EMPTY" then
        return EMPTY_LIST
    elseif op == "NOT" then
        -- Unwrap consecutive NOTs
        local neg = true
        local cur = node.child
        while cur.op == "NOT" do
            neg = not neg
            cur = cur.child
        end
        local res = eval_ast(cur)
        if not neg then return res end
        return diff_sorted(all_docs, res)
    elseif op == "AND" then
        local pos_lists = {}
        local neg_nodes = {}
        local children = node.children
        for i = 1, #children do
            local ch = children[i]
            local neg = false
            while ch.op == "NOT" do
                neg = not neg
                ch = ch.child
            end
            if neg then
                neg_nodes[#neg_nodes + 1] = ch
            else
                local r = eval_ast(ch)
                if #r == 0 then return EMPTY_LIST end
                pos_lists[#pos_lists + 1] = r
            end
        end
        local acc
        if #pos_lists > 0 then
            acc = intersect_many(pos_lists)
        else
            acc = all_docs
        end
        for i = 1, #neg_nodes do
            if #acc == 0 then return EMPTY_LIST end
            local neg_res = eval_ast(neg_nodes[i])
            if #neg_res > 0 then
                acc = diff_sorted(acc, neg_res)
            end
        end
        return acc
    elseif op == "OR" then
        local lists = {}
        local children = node.children
        for i = 1, #children do
            local r = eval_ast(children[i])
            if #r > 0 then
                lists[#lists + 1] = r
            end
        end
        local m = #lists
        if m == 0 then return EMPTY_LIST end
        if m == 1 then return lists[1] end
        table_sort(lists, function(a, b) return #a < #b end)
        local acc = lists[1]
        for i = 2, m do
            acc = union_sorted(acc, lists[i])
        end
        return acc
    end
    return EMPTY_LIST
end

-- ---------------------------------------------------------------------------
-- 6. Execute Queries & Emit Output
-- ---------------------------------------------------------------------------
local out_lines = { "query_id\tcount\ttop_docs\n" }
local sample = {}

for qi = 1, #raw_queries do
    local qid  = raw_queries[qi][1]
    local expr = raw_queries[qi][2]
    local ast  = parse_query(expr)
    local hits = eval_ast(ast)
    local cnt  = #hits

    if cnt == 0 then
        out_lines[qi + 1] = qid .. "\t0\t-\n"
    else
        local lim = (cnt < TOP_K) and cnt or TOP_K
        for k = 1, lim do
            sample[k] = ext_ids[hits[k]]
        end
        out_lines[qi + 1] = qid .. "\t" .. cnt .. "\t" .. table_concat(sample, ",", 1, lim) .. "\n"
    end
end

io_write(table_concat(out_lines))
