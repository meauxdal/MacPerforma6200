#!/usr/bin/env python3
"""Run upstream's run_core.py with its independent runs in parallel.

run_core.py is executed twice. The first pass only records the commands it
would run (builds are done for real). Those then run in a process pool, and
the second pass replays upstream's own checks and output on the results, so
what counts as a pass is decided by upstream's code alone.

    python3 cputest.py TREE [run_core.py arguments]
"""
import concurrent.futures
import contextlib
import io
import os
import subprocess
import sys

tree = os.path.abspath(sys.argv[1])
sys.path.insert(0, os.path.join(tree, "verilator"))
sys.argv = [os.path.join(tree, "verilator", "run_core.py")] + sys.argv[2:]
import run_core  # noqa: E402

real_run = run_core.run
jobs = []            # (command with unique program names, producer's index)
current = {}         # program path -> (unique path, index of its generator)


def record(cmd, **kw):
    if cmd[0] == "make":
        return real_run(cmd, **kw)
    cmd = list(cmd)
    needs = None
    if len(cmd) > 3 and cmd[1].endswith("progs.py"):
        unique = "%s.%d" % (cmd[3], len(jobs))
        current[cmd[3]] = (unique, len(jobs))
        cmd[3] = unique
    elif "--prog" in cmd:
        i = cmd.index("--prog") + 1
        cmd[i], needs = current[cmd[i]]
    jobs.append((cmd, needs))
    return subprocess.CompletedProcess(cmd, 0, stdout="event walk_cancel 1\n")


run_core.run = record
with contextlib.redirect_stdout(io.StringIO()) as first:
    rc = run_core.main()
if not jobs:
    print(first.getvalue())
    sys.exit(rc or 1)

workers = int(os.environ.get("TEST_JOBS", max(1, (os.cpu_count() or 2) - 4)))
with concurrent.futures.ThreadPoolExecutor(workers) as pool:
    results = {i: pool.submit(real_run, cmd) for i, (cmd, needs) in enumerate(jobs) if needs is None}
    for i in list(results):
        results[i].result() if any(n == i for _, n in jobs) else None
    results.update({i: pool.submit(real_run, cmd) for i, (cmd, needs) in enumerate(jobs) if needs is not None})
    results = [results[i].result() for i in range(len(jobs))]

replayed = iter(results)
run_core.run = lambda cmd, **kw: real_run(cmd, **kw) if cmd[0] == "make" else next(replayed)
rc = run_core.main()
assert next(replayed, None) is None, "the second pass ran fewer commands"
sys.exit(rc)
