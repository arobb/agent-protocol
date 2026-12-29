#!/usr/bin/env python3
# Copyright 2026 Andy Robb
# SPDX-License-Identifier: Apache-2.0
"""Run one claim request for an agent that can't run git.

Reads a JSON request on stdin, optionally after a first line that contains only
/claim-request, and prints a JSON result. README.md in this folder has both formats.
Run it inside a full clone of the project. It uses the claim.py in the folder above its
own, and never runs or checks out files from a requested commit.

Each request id is recorded in its own ref on the remote before the action starts, so
the action runs at most once. Sending the same request again returns the recorded result.

Environment: BROKER_BRANCH (where publish pushes, main), BROKER_PREFIX (refs/broker/),
and the CLAIM_REMOTE and CLAIM_PREFIX that claim.py reads.
"""
import contextlib
import importlib.util
import io
import json
import os
import re
import sys
import tempfile
import time
import uuid

sys.dont_write_bytecode = True   # leave the clone unchanged
spec = importlib.util.spec_from_file_location("claim", os.path.join(
    os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "claim.py"))
claim = importlib.util.module_from_spec(spec)
spec.loader.exec_module(claim)

BRANCH = os.environ.get("BROKER_BRANCH") or "main"
RECORDS = os.environ.get("BROKER_PREFIX") or "refs/broker/"
MARKER = "/claim-request"
OUTCOMES = ["ok", "refused", "unknown", "invalid"]   # the index is the exit code
MAX_BYTES, MAX_RESOURCES, MAX_OUTPUT = 8192, 10, 20000
MIN_TTL, DEFAULT_TTL, MAX_TTL = 5, 30, 240           # minutes
DEADLINE = 180   # seconds for the action, less than MIN_TTL so new claims outlast it

# The fields each action needs, besides id and action. Only the actions in TTL accept a ttl.
FIELDS = {
    "claim": {"name", "resources"},
    "renew": {"identity", "resources"},
    "check": {"identity", "resources"},
    "release": {"identity", "resources"},
    "publish": {"identity", "resources", "commit"},
    "list": set(),
}
TTL = {"claim", "renew", "publish"}
PATTERNS = {
    "id": r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}",
    "name": r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}",
    "identity": r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}",
    "commit": r"[0-9a-f]{40}",
}
RESOURCE = r"[A-Za-z0-9]([A-Za-z0-9 ._:/@+-]{0,198}[A-Za-z0-9._:/@+-])?"


class Invalid(Exception):
    pass


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def unique(pairs):
    if len(dict(pairs)) != len(pairs):
        raise ValueError("repeated field")
    return dict(pairs)


def parse(data):
    """The JSON object in a request, before its fields are checked."""
    if len(data) > MAX_BYTES:
        raise Invalid(f"the request is longer than {MAX_BYTES} bytes")
    try:
        text = data.decode()
        first, _, rest = text.partition("\n")
        request = json.loads(rest if first.rstrip("\r") == MARKER else text,
                             object_pairs_hook=unique)
    except (ValueError, RecursionError):
        raise Invalid("the request is not valid JSON, or repeats a field")
    if not isinstance(request, dict):
        raise Invalid("the request is not a JSON object")
    return request


def validate(request):
    """Check every field, and fill in the default ttl."""
    action = request.get("action")
    if not isinstance(action, str) or action not in FIELDS:
        raise Invalid("action must be one of " + ", ".join(FIELDS))
    needed = FIELDS[action] | {"id", "action"}
    if action in TTL:
        request.setdefault("ttl", DEFAULT_TTL)
        needed = needed | {"ttl"}
    if set(request) != needed:
        raise Invalid(f"{action} takes exactly these fields: " + ", ".join(sorted(needed)))
    for field in needed & set(PATTERNS):
        if not matches(PATTERNS[field], request[field]):
            raise Invalid(f"{field} must match {PATTERNS[field]}")
    if "resources" in needed:
        r = request["resources"]
        if not isinstance(r, list) or not 1 <= len(r) <= MAX_RESOURCES:
            raise Invalid(f"resources must be a list of 1 to {MAX_RESOURCES} strings")
        if not all(matches(RESOURCE, x) for x in r) or len(set(r)) != len(r):
            raise Invalid(f"resources must be different strings that match {RESOURCE}")
    if "ttl" in needed:
        # type() also rejects true and false, and the comparison rejects NaN.
        if type(request["ttl"]) not in (int, float) or not MIN_TTL <= request["ttl"] <= MAX_TTL:
            raise Invalid(f"ttl must be a number of minutes from {MIN_TTL} to {MAX_TTL}")


def make_result(request_id, code, output="", error=""):
    if len(output) > MAX_OUTPUT:
        output = output[:MAX_OUTPUT]
        error = f"the output was cut after {MAX_OUTPUT} characters. {error}".strip()
    return {"id": request_id, "exit": code, "outcome": OUTCOMES[code], "output": output,
            "error": error[:2000], "finished": round(time.time(), 3)}


def claim_all(resources, owner, ttl):
    """Take every claim under one identity, or release the ones already taken."""
    for i, r in enumerate(resources):
        ok, info = claim.take(r, owner, ttl)
        if not ok:
            error = f"refused: {r} is held by {info}"
            for taken in resources[:i]:
                try:
                    claim.release(taken, owner)
                except claim.Error as e:
                    error += f"\nrelease failed, {taken} will expire: {e}"
            return 1, "", error
    return 0, owner, ""


def publish(commit, resources, owner, ttl):
    """Publish a commit from a temporary worktree whose files are never written."""
    try:
        claim.git("fetch", "-q", "--no-write-fetch-head", claim.REMOTE, commit)
        if claim.git("rev-parse", "--verify", commit + "^{commit}") != commit:
            return 1, "", "refused: the requested object is not a commit"
    except claim.Error as e:
        return 1, "", f"refused: the commit could not be fetched: {e}"
    home = os.getcwd()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
        claim.git("worktree", "prune")   # forget the worktrees of earlier requests
        claim.git("worktree", "add", "-q", "--detach", "--no-checkout", d + "/w", commit)
        os.chdir(d + "/w")               # claim.publish pushes this worktree's HEAD
        try:
            ok, info = claim.publish(resources, owner, ttl, BRANCH)
        finally:
            os.chdir(home)
    return (0, f"published {info}", "") if ok else (1, "", f"refused: {info}")


def perform(request, owner):
    """Run the action. Returns (exit code, output, error)."""
    action, ttl = request["action"], request.get("ttl", 0) * 60
    if action == "list":
        sys.argv = ["claim.py", "list"]
        with contextlib.redirect_stdout(io.StringIO()) as out:
            code = claim.main()
        return code, out.getvalue().strip(), ""
    resources = request["resources"]
    if action == "claim":
        return claim_all(resources, owner, ttl)
    if action == "publish":
        return publish(request["commit"], resources, owner, ttl)
    one = {"renew": lambda r: claim.renew(r, owner, ttl),
           "check": lambda r: claim.held_by(claim.current(r)[1], owner),
           "release": lambda r: claim.release(r, owner)}[action]
    lost = [r for r in resources if not one(r)]
    return (1, "", "refused: this identity doesn't hold " + ", ".join(lost)) if lost else (0, "", "")


def record(request, result, *parent):
    """Create a commit that holds a request and its result."""
    # Without the nonce, two runs could create the same commit and both think they own the id.
    body = json.dumps({"request": request, "result": result, "nonce": uuid.uuid4().hex})
    return claim.git("-c", "user.name=broker", "-c", "user.email=broker@localhost",
                     "commit-tree", *parent, "-m", body, claim.git("mktree"))


def replay(request, ref):
    """The recorded result of an id that was used before."""
    try:
        earlier = claim.read(ref, claim.remote_refs(ref)[ref])
        if earlier["request"] == request:
            return earlier["result"]
    except Exception as e:
        return make_result(request["id"], 2, "", "this id was used before, but its result "
                           f"can't be read. Send the same request again: {e}")
    return make_result(request["id"], 3, "", "this id was already used for a different request")


def handle(request):
    ref, owner, attempted = RECORDS + request["id"], request.get("identity"), ""
    if request["action"] == "claim":
        owner = attempted = claim.identity(request["name"])
    claim.stop_at = time.time() + DEADLINE
    try:
        started = record(request, make_result(
            request["id"], 2, attempted, "an earlier run started this request and hasn't "
            "stored a result. It is still running or was interrupted"))
        if not claim.swap(ref, "", started):
            return replay(request, ref)
    except Exception as e:
        return make_result(request["id"], 2, attempted, "this run couldn't record the request, "
                           f"so it didn't start the action. Send the same request again: {e}")
    try:
        code, output, error = perform(request, owner)
    except Exception as e:     # the action may have changed the remote
        code, output, error = 2, attempted, f"error: {e or type(e).__name__}"
    result = make_result(request["id"], code, output, error)
    claim.stop_at = time.time() + 30
    try:
        if not claim.swap(ref, started, record(request, result, "-p", started)):
            raise claim.Error("the record was changed")
    except Exception as e:
        result["error"] += f"\nthe result was not stored, so a repeat will report unknown: {e}"
    return result


def main():
    request_id = None
    try:
        request = parse(sys.stdin.buffer.read(MAX_BYTES + 1))
        if matches(PATTERNS["id"], request.get("id")):
            request_id = request["id"]
        validate(request)
    except Invalid as e:
        result = make_result(request_id, 3, "", f"invalid: {e}")
    else:
        result = handle(request)
    print(json.dumps(result))


if __name__ == "__main__":
    main()
