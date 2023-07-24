-- repro-semijoin.sql
--
-- Nested loop semi join and LIMIT 1 subplan queries.  The inner side is a
-- plain index scan that is rescanned once per outer row and stopped after its
-- first match.  A heap buffer pin transfer to the scan's slot cost such a
-- scan one more heap ReadBuffer per rescan.
--
-- Sent to Peter Geoghegan by Tomas Vondra on 2026-12-15, as a report of a
-- regression in "heapam: Reduce buffer pin traffic during index scans".  The
-- script that follows the commentary is the original, unchanged.  Its commit
-- hashes are from an older version of the patch series.
--
-- Run with: psql -X -f repro-semijoin.sql
--
--
-- Commentary (Claude, 2026-12-15)
--
-- The regression was confirmed on index-prefetch-post-v42.11, against the
-- parent of the commit and against REL_19_STABLE (binaries on a 2MB-page
-- tmpfs, backend pinned to a CPU, 7 link orders per build).  Run time with
-- the commit is x1.05 of its parent for all three queries (x1.04 to x1.08
-- across link orders).  Against REL_19_STABLE it is x1.09 (W5a), x1.10 (W5b)
-- and x1.07 (W7).  Instructions per outer row:
--
--                        W5a      W5b       W7
--   REL_19_STABLE      8,358    8,308    9,300
--   parent commit      8,467    8,405    9,419
--   commit             9,105    9,029   10,057
--   commit with fix    8,474    8,413    9,426
--
-- "Buffers: shared hit" of the inner index scan, for W5a and W7 / for W5b:
--
--   REL_19_STABLE      3,000,018 / 301,725
--   parent commit      3,000,018 / 301,725
--   commit             4,000,000 / 400,000
--   commit with fix    3,000,020 / 301,833
--
-- Three of the hits per outer row are index pages (root, internal page, leaf
-- page).  The fourth one is the heap block.
--
-- Mechanism.  Three things must be true at the same time:
--
-- 1. The executor stops the inner scan after its first tuple (semi join,
--    anti join, LIMIT 1).
-- 2. The index item that follows that tuple is on another heap block.  Here
--    the two rows of a key share one posting list tuple, for example
--    (0,1) (1724,9).  heapam_index_scanpos_lastinblock then expects no more
--    TIDs from the current heap block, so the scan gives its pin to the slot.
-- 3. The next rescan starts on that same heap block, because the outer rows
--    arrive in an order that is correlated with the heap order of inner_t.
--
-- ExecScanReScan clears the slot, which drops the pin.  The next rescan must
-- then call ReadBuffer and heap_page_prune_opt for the same heap block again.
-- PostgreSQL 19 keeps the scan's own pin across rescans (commit 2d3490dd), so
-- there a rescan that starts on the same heap block does not read it at all.
--
-- This is not an index-only scan problem.  With enable_indexonlyscan = on and
-- an all-visible inner_t the commit changes nothing, because an index-only
-- scan never stores a heap tuple in a slot.  Variants that break one of the
-- three conditions are not slower with the commit either.  Instructions per
-- outer row, commit minus parent: inner join that returns both matches -123,
-- random outer key order -148, one row per key +8, both rows of a key on one
-- heap block +24.
--
-- Fix: the scan remembers the heap block whose pin it last gave to its slot
-- (xs_xferblk).  When it needs that same block at its next heap block switch,
-- it stops pin transfers for the next INDEX_PIN_XFER_HOLD_BLKSWITCHES (16)
-- heap block switches (xs_xferhold).  See heapam_index_heap_fetch.
--
-- How to read a run: use the buffer counts.  The run time difference is about
-- 5%, and the ratio of one pair of builds depends on their link order (the
-- commit against REL_19_STABLE on W5a was x1.06 to x1.15 over 7 link orders).
-- If you change the script to use index-only scans, check
-- pg_visibility_map_summary('inner_t') after the load: with
-- synchronous_commit = off, a VACUUM that runs right after the INSERTs can
-- leave the table without all-visible pages.
--
--
-- Original script (Tomas Vondra)
--
-- Reproducer for the rescan regression in 538bc226283
-- ("heapam: Reduce buffer pin traffic during index scans").
--
-- Run on a build of 538bc226283 and on its parent (ae08a7ecbec), same data.
-- Non-assert -O2 builds, everything cached.  No superuser needed.
--
-- The buffer counts are deterministic.  The timings are not: each query runs
-- three times below, and the quoted figures are medians of 33 runs over three
-- server starts per build (run-to-run noise was about 2%).

CREATE TABLE inner_t (k int, v int, pad text);
-- two rows per key, on different heap blocks: the index item that follows
-- each key's first match points to another block
INSERT INTO inner_t SELECT i, 1, repeat('x', 100) FROM generate_series(1, 100000) i;
INSERT INTO inner_t SELECT i, 2, repeat('x', 100) FROM generate_series(1, 100000) i;
CREATE INDEX inner_t_k ON inner_t (k);

-- W5a: 1000 consecutive outer rows per key
CREATE TABLE outer_same AS SELECT (i / 1000) + 1 AS k FROM generate_series(0, 999999) i;
-- W5b: each key once, ascending (first matches of neighbouring keys share a heap block)
CREATE TABLE outer_seq AS SELECT i AS k FROM generate_series(1, 100000) i;

VACUUM (FREEZE, ANALYZE) inner_t, outer_same, outer_seq;

SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_memoize = off;
SET enable_material = off;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SET enable_indexonlyscan = off;
SET max_parallel_workers_per_gather = 0;

-- The inner scan's "Buffers: shared hit" grows by one per probe with the
-- commit (2999993 -> 3999975 here): one heap ReadBuffer per rescan.
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, COSTS OFF, SUMMARY OFF)
SELECT count(*) FROM outer_same o WHERE EXISTS (SELECT 1 FROM inner_t i WHERE i.k = o.k);

\timing on
-- W5a: semi join, same key probed repeatedly        (parent 479 ms, commit 515 ms)
SELECT count(*) FROM outer_same o WHERE EXISTS (SELECT 1 FROM inner_t i WHERE i.k = o.k);
SELECT count(*) FROM outer_same o WHERE EXISTS (SELECT 1 FROM inner_t i WHERE i.k = o.k);
SELECT count(*) FROM outer_same o WHERE EXISTS (SELECT 1 FROM inner_t i WHERE i.k = o.k);
-- W5b: semi join, ascending keys                     (parent 50.7 ms, commit 54.7 ms)
SELECT count(*) FROM outer_seq o WHERE EXISTS (SELECT 1 FROM inner_t i WHERE i.k = o.k);
SELECT count(*) FROM outer_seq o WHERE EXISTS (SELECT 1 FROM inner_t i WHERE i.k = o.k);
SELECT count(*) FROM outer_seq o WHERE EXISTS (SELECT 1 FROM inner_t i WHERE i.k = o.k);
-- W7: LIMIT 1 subplan, same key probed repeatedly    (parent 594 ms, commit 606 ms)
SELECT sum((SELECT i.v FROM inner_t i WHERE i.k = o.k LIMIT 1)) FROM outer_same o;
SELECT sum((SELECT i.v FROM inner_t i WHERE i.k = o.k LIMIT 1)) FROM outer_same o;
SELECT sum((SELECT i.v FROM inner_t i WHERE i.k = o.k LIMIT 1)) FROM outer_same o;
