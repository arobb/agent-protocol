#!/usr/bin/env python3
"""Gives hosted/broker.py the command line of claim.py, so that conformance.sh can test it.

It has every command except run, because the broker can't supervise a worker. It lowers the
broker's shortest ttl, so that the tests don't have to wait 5 minutes for a claim to expire.
It pushes HEAD to a side branch before publish, as an agent would.
"""
import argparse
import datetime
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import time
import uuid

HOSTED = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "hosted")
# A fault should hit the claim, not this script's own pushes or the broker's records.
SHIM = """#!/bin/sh
case "$*" in *refs/broker/*) exec "$FAULT_GIT" "$@";; esac
exec "$FAULT_DIR/git" "$@"
"""


def main():
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=["claim", "renew", "check", "release", "publish", "list"])
    p.add_argument("resources", nargs="*")
    p.add_argument("--ttl", type=float, default=30)
    p.add_argument("--branch", default="main")
    a = p.parse_args()
    request = {"id": str(uuid.uuid4()), "action": a.action}
    if a.action != "list":
        request["resources"] = a.resources
        request["name" if a.action == "claim" else "identity"] = os.environ.get("AGENT_ID", "")
    if a.action in ("claim", "renew", "publish"):
        request["ttl"] = a.ttl
    git = os.environ.get("FAULT_GIT", "git")
    if a.action == "publish":
        request["commit"] = subprocess.run([git, "rev-parse", "HEAD"], check=True, text=True,
                                           capture_output=True).stdout.strip()
        subprocess.run([git, "push", "-q", "-f", "origin", f"HEAD:refs/heads/work-{request['id']}"],
                       check=True, capture_output=True)
    now = datetime.datetime.fromtimestamp(time.time(), datetime.timezone.utc)
    env = {**os.environ, "BROKER_BRANCH": a.branch, "REQUESTED_AT": now.strftime("%Y-%m-%dT%H:%M:%SZ")}
    with tempfile.TemporaryDirectory() as d:
        if "FAULT_DIR" in env:
            with open(d + "/git", "w") as f:
                f.write(SHIM)
            os.chmod(d + "/git", 0o755)
            env["PATH"] = d + os.pathsep + env["PATH"]
        code = f"import sys; sys.path.insert(0, {HOSTED!r}); import broker; broker.MIN_TTL = 0; broker.main()"
        done = subprocess.run([sys.executable, "-c", code], input=json.dumps(request), text=True,
                              capture_output=True, env=env)
    if done.returncode:
        raise RuntimeError(f"the broker crashed: {done.stderr}")
    result = json.loads(done.stdout)
    if result["output"]:
        print(result["output"])
    print(result["error"], file=sys.stderr)
    return result["exit"]


if __name__ == "__main__":
    try:
        code = main()
    except Exception as e:       # 1 would look like a refusal
        print(e, file=sys.stderr)
        code = 99
    sys.exit(code)
