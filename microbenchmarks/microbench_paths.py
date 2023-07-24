"""Where the microbenchmark scripts put everything they write.

Nothing may be written inside the source tree.  This directory only exists on
the index prefetching branch, so a file left beside these scripts outlives the
branch and shows up as clutter in every other checkout of the tree.  Results,
server logs and perf output go under RESULTS_ROOT instead, which sits beside
the checkout and so is unaffected by branch switches.

RESULTS_ROOT is on the same device as the checkout rather than under /tmp,
which is a tmpfs here: benchmark results and perf.data files would be charged
against RAM.  Nothing it holds is precious -- losing the lot costs a benchmark
run -- and prune() keeps each directory under a fixed ceiling, so none of them
grows without bound.

Environment overrides: PG_MICROBENCH_RESULTS (the root), PG_MICROBENCH_KEEP
and PG_MICROBENCH_MAX_MB (how much of a directory prune() keeps).
"""

import fnmatch
import os

_HERE = os.path.dirname(os.path.abspath(__file__))

# <base>/source/microbenchmarks -> <base>, the directory holding the checkout
# (/mnt/nvme/postgresql/patch here), which is not itself a git worktree.
RESULTS_ROOT = os.environ.get("PG_MICROBENCH_RESULTS") or os.path.join(
    os.path.dirname(os.path.dirname(_HERE)), "microbench_results")

# One directory per writer.  The names are the ones the scripts used when they
# wrote beside themselves, so a path printed in a report still reads the same.
PREFETCH_RESULTS = os.path.join(RESULTS_ROOT, "prefetch_results")
GIST_FUZZ_RESULTS = os.path.join(RESULTS_ROOT, "gist_fuzz_results")
FLAMEGRAPH_OUTPUT = os.path.join(RESULTS_ROOT, "output_perf_flamegraph")

# What prune() keeps: the newest DEFAULT_KEEP result sets, and of those only as
# many as fit in DEFAULT_MAX_BYTES.  Whichever limit binds first wins, so the
# ceiling holds whether a directory fills up with many small repro files or a
# few large ones.
DEFAULT_KEEP = int(os.environ.get("PG_MICROBENCH_KEEP") or 250)
DEFAULT_MAX_BYTES = int(float(os.environ.get("PG_MICROBENCH_MAX_MB") or 512)
                        * 1024 * 1024)

# A log every run appends to (pg_ctl -l) has no other limit.
DEFAULT_LOG_MAX_BYTES = 64 * 1024 * 1024


def _mtime(path):
    try:
        return os.path.getmtime(path)
    except OSError:
        # Gone already (a concurrent run pruning the same directory).  Sorts
        # oldest, so its set is the first to go and the removal is a no-op.
        return 0.0


def _size(path):
    try:
        return os.path.getsize(path)
    except OSError:
        return 0


def _result_sets(directory, protect):
    """Group the plain files directly in directory by basename stem.

    Files sharing a stem are one run's output -- the .json and .txt of a
    benchmark result -- and are kept or deleted together.  Subdirectories,
    symlinks (latest.txt) and names matching a protect pattern are left out.
    """
    sets = {}
    try:
        names = os.listdir(directory)
    except OSError:
        return sets
    for name in names:
        if any(fnmatch.fnmatch(name, pattern) for pattern in protect):
            continue
        path = os.path.join(directory, name)
        if os.path.islink(path) or not os.path.isfile(path):
            continue
        sets.setdefault(os.path.splitext(name)[0], []).append(path)
    return sets


def prune(directory, keep=DEFAULT_KEEP, max_bytes=DEFAULT_MAX_BYTES,
          protect=()):
    """Delete the oldest result sets in directory; return the paths removed.

    Keeps the newest `keep` sets, and of those only as many as fit in
    `max_bytes`.  The newest set is kept whatever its size, so a run never
    deletes what it has just written.  `protect` holds fnmatch patterns for
    names to leave alone.
    """
    sets = sorted(_result_sets(directory, protect).values(),
                  key=lambda paths: max(_mtime(path) for path in paths),
                  reverse=True)
    doomed = sets[keep:]
    total = 0
    for i, paths in enumerate(sets[:keep]):
        total += sum(_size(path) for path in paths)
        if total > max_bytes:
            doomed += sets[i + 1:keep]
            break

    removed = []
    for paths in doomed:
        for path in paths:
            try:
                os.remove(path)
            except OSError:
                continue
            removed.append(path)
    return removed


def cap_logfile(path, max_bytes=DEFAULT_LOG_MAX_BYTES):
    """Empty a pg_ctl -l log that has grown past max_bytes.

    Call it with the server stopped: callers only ever read the tail of the
    run they are about to start.
    """
    try:
        if os.path.getsize(path) > max_bytes:
            os.truncate(path, 0)
    except OSError:
        pass
