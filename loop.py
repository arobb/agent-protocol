#!/usr/bin/env python3
# Copyright 2026 Andy Robb
# SPDX-License-Identifier: Apache-2.0
"""Runs do-task for one ready task after another. A person starts it in a terminal.

  loop.py --ready <command> [--runs 10] [--minutes 60]

Start it in the project's root, outside any agent sandbox. For each task it runs
  claim.py run <task> path:<file>... -- ./do-task <task>
with the claim.py next to loop.py. If the claims are refused, it tries the next task, and
the refused one doesn't count towards --runs.

Before each run of do-task, loop.py runs the ready command with `sh -c`. Its exit code means:
  0      work is ready
  3      nothing is ready
  4      only items waiting for a person are left
  other  an error, which stops the loop (a script that crashes usually exits with 1 or 2)
If another tool fails inside the command, exit with 1 instead of that tool's own code,
which could be 3 or 4.
With 0, it prints one line for each ready task, in the order to try them. A line has the
task id, then path:<file> for each unmergeable file, separated by tabs. An id has only
ASCII letters, digits, ".", "_" and "-", and starts with a letter or digit. A file can't be
empty, start with "-" or contain control characters (U+0000 to U+001F and U+007F to U+009F).
Any other character is allowed. The output must be UTF-8 without empty lines. The loop stops
with an error at any other output. The command should leave out tasks that another agent has
claimed.

Exit codes, which the last line of output explains:
  0      nothing is ready
  2      wrong usage, an error or the time limit in the ready check, or an error while
         taking the claims
  3      do-task ran --runs times and work is still ready
  4      only items waiting for a person are left
  5      do-task failed, lost a claim, or is missing or not executable
  6      a run reached --minutes
  7      3 runs in a row left the ready check's output unchanged, so they finish nothing
  8      the claims for every ready task were refused
  128+n  signal n stopped the loop (129 for SIGHUP, 130 for SIGINT, 143 for SIGTERM)

--minutes limits each run, which includes taking its claims, and each ready check. To stop
one, the loop sends SIGTERM once and waits up to 60 seconds before it sends SIGKILL, because
claim.py can need 40 seconds to stop do-task and release its claims. Whatever stops the loop
must wait that long too.
claim.py stops do-task's process group. do-task has to stop any process outside that group.
SIGKILL and SIGQUIT (Ctrl-\\ in the terminal) end the loop without stopping what it
started. claim.py and do-task keep running, and hold the claims until do-task ends.
"""
import argparse
import os
import re
import signal
import subprocess
import sys
import tempfile
import time

READY, NOTHING, WAITING = 0, 3, 4    # exit codes of the ready command
GRACE = 60
UNCHANGED = 3    # more than 1, because a run may save a checkpoint for the next one
# claim.py run exits with 1 for a refused claim and also when its command does. This starts
# do-task after writing to a file, so an empty file shows that do-task never started. Python
# ignores two signals at startup, and do-task would inherit that and never end some pipelines.
START = """import os, signal, sys
for name in ("SIGPIPE", "SIGXFSZ"):
    if hasattr(signal, name):
        signal.signal(getattr(signal, name), signal.SIG_DFL)
try:
    with open(sys.argv[1], "r+") as f:
        f.write("started")
except OSError as e:
    print(f"error: {e}", file=sys.stderr)
    sys.exit(2)
os.execvp(sys.argv[2], sys.argv[2:])"""

signalled = 0    # the handler only sets this, so a second signal can't interrupt a stop


class Error(Exception):
    pass


def on_signal(number, _):
    global signalled
    signalled = signalled or number


def supervised(task, paths, started):
    """The command that holds a task's claims while do-task runs."""
    claim = os.path.join(os.path.dirname(os.path.abspath(__file__)), "claim.py")
    return [sys.executable, claim, "run", task, *paths, "--",
            sys.executable, "-I", "-c", START, started, "./do-task", task]


def send(p, sig):
    """Signal a process group. False if it has gone."""
    try:
        os.killpg(p.pid, sig)
        return True
    except (ProcessLookupError, PermissionError):  # macOS raises PermissionError for zombies
        return False


def execute(command, minutes, stdout=None):
    """Run a command. Returns its exit code, or None if the time limit or a signal stopped it."""
    p = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=stdout, start_new_session=True)
    end = time.monotonic() + minutes * 60
    while p.poll() is None and not signalled and time.monotonic() < end:
        time.sleep(0.1)
    code = p.returncode
    send(p, signal.SIGTERM)      # even after a normal exit, because it may have left processes
    end = time.monotonic() + GRACE
    while p.poll() is None or send(p, 0):
        if time.monotonic() >= end:
            send(p, signal.SIGKILL)
            p.wait()
            break
        time.sleep(0.1)
    return code


def parse(output):
    """[(task, paths)] from the ready command's output. The text is untrusted."""
    try:
        lines = re.sub(r"\n\Z", "", output.decode()).split("\n")
    except UnicodeDecodeError:
        raise Error("the ready check's output isn't UTF-8")
    tasks = []
    for line in lines:
        task, *paths = line.split("\t")
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", task) or not all(
                re.fullmatch(r"path:(?!-)[^\x00-\x1f\x7f-\x9f]+", p) for p in paths):
            raise Error(f"the ready check printed a malformed line: {line!a}")
        tasks.append((task, [p.encode() for p in paths]))    # the same bytes in any locale
    return tasks


def check_ready(command, minutes):
    """(exit code, output) of the ready command."""
    with tempfile.TemporaryFile() as f:      # a process that is left over can't block a file
        code = execute(["sh", "-c", command], minutes, f)
        f.seek(0)
        return code, f.read()


def run_first(tasks, minutes):
    """Run the first task whose claims aren't refused. Returns (exit code, reason to stop or None)."""
    for task, paths in tasks:
        began = time.monotonic()
        with tempfile.TemporaryDirectory() as d:
            started = os.path.join(d, "started")
            with open(started, "w") as f:    # stays readable if do-task deletes the folder
                code = execute(supervised(task, paths, started), minutes)
                ran = os.fstat(f.fileno()).st_size > 0
        refused = code == 1 and not ran
        result = ("claims refused" if refused else f"exit code {code}" if code is not None
                  else "stopped by a signal" if signalled else "time limit")
        print(f"{task}: {result} after {time.monotonic() - began:.0f} seconds", flush=True)
        if signalled:
            return 128 + signalled, f"signal {signalled}"
        if code is None:
            return 6, f"{task} reached the time limit"
        if not ran and not refused:
            raise Error(f"{task} stopped before do-task started")
        if not refused:
            return (5, f"{task} failed") if code else (0, None)
    return 8, "the claims for every ready task were refused"


def loop(ready, runs, minutes):
    """Returns (exit code, reason)."""
    done, last, same = 0, None, 0
    while True:
        code, output = check_ready(ready, minutes)
        if signalled:
            return 128 + signalled, f"signal {signalled}"
        if code == NOTHING:
            return 0, "nothing is ready"
        if code == WAITING:
            return 4, "only items waiting for a person are left"
        if code != READY:
            raise Error("the ready check " + ("timed out" if code is None else f"failed with exit code {code}"))
        tasks = parse(output)
        same = same + 1 if output == last else 0
        last = output
        if same == UNCHANGED:
            return 7, f"{same} runs in a row left the ready check's output unchanged"
        if done == runs:
            return 3, "the limit on runs was reached"
        code, reason = run_first(tasks, minutes)
        if reason:
            return code, reason
        done += 1


def positive(kind):
    def convert(text):
        value = kind(text)
        if not 0 < value < float("inf"):
            raise ValueError
        return value
    convert.__name__ = f"positive {kind.__name__}"     # argparse shows this in its error
    return convert


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--ready", required=True, help="command that lists the ready tasks")
    p.add_argument("--runs", type=positive(int), default=10, help="most times to run do-task (default 10)")
    p.add_argument("--minutes", type=positive(float), default=60, help="time limit for each run and ready check (default 60)")
    a = p.parse_args()
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        if s != signal.SIGHUP or signal.getsignal(s) != signal.SIG_IGN:     # nohup ignores SIGHUP
            signal.signal(s, on_signal)
    try:
        code, reason = loop(a.ready, a.runs, a.minutes)
    except (Error, OSError) as e:
        code, reason = 2, f"error: {e}"
    print(f"stopped: {reason}", flush=True)
    return code


if __name__ == "__main__":
    sys.exit(main())
