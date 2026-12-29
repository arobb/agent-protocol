#!/usr/bin/env python3
# Copyright 2026 Andy Robb
# SPDX-License-Identifier: Apache-2.0
"""Saves unfinished work on a claimed task, so that another agent can resume it.

  checkpoint.py save   T-014 [path:<file> ...] --meta <json file, or - for stdin>
                                       save the working tree and print the checkpoint's id
  checkpoint.py list   T-014           show id, Unix time, identity and status, oldest first
  checkpoint.py show   <id>            print a checkpoint's metadata as JSON
  checkpoint.py verify <id>            exit 0 only if the checkpoint is complete
  checkpoint.py resume T-014 <id>      restore it on a new local branch, under a new claim
  checkpoint.py drop   T-014           delete the task's checkpoints, after it is merged

CHECKPOINT_TO has no default, and every command fails until you set it:
  remote             a ref for the task on CLAIM_REMOTE. The remote gets all of the work.
  /absolute/folder   a Git bundle and a manifest for each checkpoint. No project content
                     goes to any remote.
Claims contain resource names, such as path:<file>, and always go to CLAIM_REMOTE. If those
names can't be public, CLAIM_REMOTE must also be an authorized private remote.

The metadata file needs these fields:
  {"status": "...", "checks": [{"command": "...", "exit_code": 1}],
   "known_failures": ["..."], "next_action": "..."}
Use null as the exit code of a check that hasn't run. `save` adds the format version, task,
identity, time, target branch, base, head and previous checkpoint.

save, resume and drop need AGENT_ID to hold a live claim on the task. `save` doesn't extend
the claim. It includes untracked files and lists them, but never includes ignored files. It
refuses changed submodules, nested repositories and Git LFS files, because their content
isn't in the commit. It doesn't change HEAD, the index or any file.

A checkpoint is a commit whose first parent is HEAD and whose second parent is the previous
checkpoint. In remote mode, the checkpoint and the claims change in one atomic push, so the
remote rejects a worker that lost its claim. A folder can't do that. `save` checks the claim
just before it completes a checkpoint, and a worker that loses its claim after that check
can still add one, but never replaces another. A folder checkpoint survives the loss of the
workspace only if the folder does.

Exit codes are 0 for yes, 1 for no (the claim was lost, or a checkpoint is missing,
incomplete or corrupt) and 2 for an error, where the outcome may be unknown.

Environment: AGENT_ID, CHECKPOINT_TO, CHECKPOINT_PREFIX (refs/checkpoints/, or a prefix under
refs/heads/ for a host that accepts only branches), CLAIM_REMOTE and CLAIM_PREFIX.
"""
import argparse
import contextlib
import hashlib
import json
import os
import re
import signal
import sys
import tempfile
import time

import claim
from claim import Error, git

PREFIX = os.environ.get("CHECKPOINT_PREFIX", "refs/checkpoints/")
TIP = "refs/checkpoint/tip"      # the ref's name in bundles and scratch repositories
LONG = 1800                      # seconds allowed for copying a repository
FORMAT = 1
GIVEN = {"status": str, "checks": list, "known_failures": list, "next_action": str}
ADDED = {"format": int, "task": str, "identity": str, "time": (int, float), "branch": str,
         "base": (str, type(None)), "head": str, "previous": (str, type(None))}


class Refused(Exception):
    pass


def say(text):
    print(text, file=sys.stderr)


def key_for(task):
    return hashlib.sha256(task.encode()).hexdigest()[:20]


def problem(meta, fields):
    """What is wrong with the metadata, or None."""
    if not isinstance(meta, dict):
        return "the metadata isn't a JSON object"
    for name, kind in fields.items():
        if not isinstance(meta.get(name, ...), kind):
            return f"the metadata field {name} is missing or has the wrong type"
        if kind is str and not meta[name].strip():
            return f"the metadata field {name} is empty"
    for c in meta["checks"]:
        if not (isinstance(c, dict) and isinstance(c.get("command"), str)
                and type(c.get("exit_code", ...)) in (int, type(None))):
            return "each check needs a command and an exit_code"
    return None


@contextlib.contextmanager
def scratch():
    """An empty repository, so that a read can't be satisfied by local objects."""
    with tempfile.TemporaryDirectory(prefix="checkpoint-") as repo:
        git("init", "-q", "--bare", "--template=",
            "--object-format=" + git("rev-parse", "--show-object-format"), repo)
        # Keep the remote's address and credentials, but copy every object.
        config = os.path.abspath(git("rev-parse", "--git-common-dir")) + "/config"
        git("--git-dir", repo, "config", "include.path", config)
        git("--git-dir", repo, "config", f"remote.{claim.REMOTE}.promisor", "false")
        yield repo


def copy_in(repo, source, ref):
    git("--git-dir", repo, "fetch", "-q", "--no-tags", "--no-filter", source, f"+{ref}:{TIP}",
        limit=LONG)
    git("--git-dir", repo, "rev-list", "--objects", "--quiet", TIP, limit=LONG)


def copy_out(repo):
    """Copy the scratch repository's objects into the user's, without making a ref."""
    git("fetch", "-q", "--no-tags", "--no-write-fetch-head", repo, TIP, limit=LONG)


def read_commit(repo, id, key):
    """(metadata, None, previous id) or (None, what is wrong, a possible previous id)"""
    parents, _, message = git("--git-dir", repo, "log", "-1", "--format=%P%n%B", id).partition("\n")
    parents = parents.split()
    try:
        meta = json.loads(message)
    except ValueError:
        meta = None
    bad = problem(meta, {**ADDED, **GIVEN})
    if not bad and meta["format"] != FORMAT:
        bad = f"format {meta['format']} is not supported"
    if not bad and key_for(meta["task"]) != key:
        bad = "it belongs to another task"
    if not bad and parents != [p for p in (meta["head"], meta["previous"]) if p]:
        bad = "the commit's parents don't match its metadata"
    if bad:
        return None, bad, parents[-1] if parents else None
    return meta, None, meta["previous"]


def check_claims(resources, owner):
    for r in resources:
        if not claim.held_by(claim.current(r)[1], owner):
            raise Refused(f"you have no live claim on {r}")


class Remote:
    """Each task has one ref. Its newest checkpoint leads to the older ones."""

    def key_of(self, id):
        """The key of the task that has this checkpoint, or None."""
        refs, unread = claim.remote_refs(PREFIX + "*"), None
        for ref, tip in refs.items():
            if tip == id:
                return ref[len(PREFIX):]
        for ref in refs:
            try:
                with scratch() as repo:
                    if id in self.ids(ref[len(PREFIX):], repo):
                        return ref[len(PREFIX):]
            except Error as e:
                unread = e
        if unread:
            raise unread
        return None

    def ids(self, key, repo):
        """The task's checkpoints, oldest first. Copies them all into repo."""
        ref = PREFIX + key
        if ref not in claim.remote_refs(ref):
            return []
        try:
            copy_in(repo, claim.REMOTE, ref)
        except Error as e:
            raise Error(f"can't read all of {ref}, so none of its checkpoints can be used: {e}")
        found, id, guessed = [], git("--git-dir", repo, "rev-parse", TIP), False
        while id:
            _, bad, previous = read_commit(repo, id, key)
            if bad and guessed:      # a bad checkpoint's parent isn't a checkpoint
                break
            found.append(id)
            id, guessed = previous, bool(bad)
        return found[::-1]

    def read(self, key, id, repo):
        return read_commit(repo, id, key)[:2]

    def load(self, key, id, repo):
        pass                         # ids has copied it

    def save(self, key, id, meta, resources, owner):
        ok, info = claim.publish(resources, owner, None, "the checkpoint ref", id, PREFIX + key)
        if not ok:
            raise Refused(info)

    def drop(self, key, task, owner):
        if not claim.remote_refs(PREFIX + key):
            raise Refused("the task has no checkpoints")
        ok, info = claim.publish([task], owner, None, "the checkpoint ref", "", PREFIX + key)
        if not ok:
            raise Refused(info)


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while block := f.read(1 << 20):
            h.update(block)
    return h.hexdigest()


def sync(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


class Folder:
    """Files are named <task key>-<time in ms>-<id>. The manifest is written last."""

    def __init__(self, path):
        self.path = path

    def files(self, key):
        """Map of (time, id) to the names of the files that exist."""
        found = {}
        for name in os.listdir(self.path):
            m = re.fullmatch(r"([0-9a-f]{20})-(\d+)-([0-9a-f]{40,64})\..+", name)
            if m and key in (None, m[1]):
                found.setdefault((int(m[2]), m[3]), []).append(name)
        return found

    def key_of(self, id):
        return next((names[0][:20] for (_, i), names in self.files(None).items() if i == id), None)

    def ids(self, key, repo):
        return [id for _, id in sorted(self.files(key))]

    def bundle(self, key, id):
        time_ms = next(t for t, i in self.files(key) if i == id)
        return os.path.join(self.path, f"{key}-{time_ms}-{id}.bundle")

    def read(self, key, id, repo):
        bundle = self.bundle(key, id)
        try:
            with open(bundle[:-len("bundle")] + "json") as f:
                manifest = json.load(f)
        except FileNotFoundError:
            return None, "it is incomplete, because it has no manifest"
        except ValueError:
            return None, "its manifest is corrupt"
        if not os.path.exists(bundle):
            return None, "its bundle is missing"
        if manifest != {"format": FORMAT, "id": id, "bundle": os.path.basename(bundle),
                        "sha256": digest(bundle)}:
            return None, "its bundle doesn't match its manifest"
        return self.read_bundle(bundle, key, id)

    def read_bundle(self, bundle, key, id):
        with scratch() as repo:
            try:
                copy_in(repo, bundle, TIP)
            except Error as e:
                return None, f"its bundle can't be read: {e}"
            if git("--git-dir", repo, "rev-parse", TIP) != id:
                return None, "its bundle holds another commit"
            return read_commit(repo, id, key)[:2]

    def load(self, key, id, repo):
        copy_in(repo, self.bundle(key, id), TIP)

    def save(self, key, id, meta, resources, owner):
        stem = os.path.join(self.path, f"{key}-{int(meta['time'] * 1000)}-{id}")
        bundle, manifest = stem + ".bundle", stem + ".json"
        temporary = [bundle + ".tmp", manifest + ".tmp"]
        if any(os.path.exists(p) for p in [bundle, manifest, *temporary]):
            raise Error(f"{stem} already exists")
        try:
            with scratch() as repo:
                with open(repo + "/objects/info/alternates", "w") as f:
                    f.write(os.path.abspath(git("rev-parse", "--git-path", "objects")) + "\n")
                git("--git-dir", repo, "update-ref", TIP, id)
                git("--git-dir", repo, "bundle", "create", "-q", temporary[0], TIP, limit=LONG)
            sync(temporary[0])
            with open(temporary[1], "w") as f:
                json.dump({"format": FORMAT, "id": id, "bundle": os.path.basename(bundle),
                           "sha256": digest(temporary[0])}, f)
            sync(temporary[1])
            bad = self.read_bundle(temporary[0], key, id)[1]
            if bad:
                raise Error(f"the new checkpoint is not usable: {bad}")
            check_claims(resources, owner)
            os.rename(temporary[0], bundle)
            os.rename(temporary[1], manifest)
            sync(self.path)
        except BaseException:
            for p in temporary:
                with contextlib.suppress(FileNotFoundError):
                    os.remove(p)
            raise

    def drop(self, key, task, owner):
        check_claims([task], owner)
        names = [n for group in self.files(key).values() for n in group]
        if not names:
            raise Refused("the task has no checkpoints")
        for name in sorted(names, key=lambda n: not n.endswith(".json")):   # manifests first
            os.remove(os.path.join(self.path, name))
        sync(self.path)


def destination():
    to = os.environ.get("CHECKPOINT_TO", "")
    if to == "remote":
        p, q = PREFIX, claim.PREFIX
        if not re.fullmatch(r"refs/([\w-]+/)+", p) or p.startswith(q) or q.startswith(p):
            raise Error("CHECKPOINT_PREFIX must look like refs/checkpoints/ and be separate "
                        "from CLAIM_PREFIX")
        return Remote()
    if not os.path.isabs(to):
        raise Error("set CHECKPOINT_TO to `remote` or to the absolute path of a local folder. "
                    "Nothing was saved or sent")
    if not os.path.isdir(to):
        raise Error(f"the checkpoint folder {to} doesn't exist")
    folder = os.path.realpath(to)
    for inside in (os.getcwd(), git("rev-parse", "--git-common-dir")):
        inside = os.path.realpath(inside)
        if os.path.commonpath([inside, folder]) == inside:
            raise Error(f"the checkpoint folder {to} is in the workspace, which can be lost")
    return Folder(folder)


def last_complete(store, key, ids, repo):
    return next((id for id in reversed(ids) if not store.read(key, id, repo)[1]), None)


def usable(store, key, id, repo):
    """The checkpoint's metadata. Raises Refused if it is not complete."""
    ids = store.ids(key, repo)
    meta, bad = store.read(key, id, repo) if id in ids else (None, "it doesn't exist")
    if bad:
        last = last_complete(store, key, ids, repo)
        raise Refused(f"checkpoint {id} can't be used: {bad}. " + (
            f"The task's last complete checkpoint is {last}. To use it, name it yourself."
            if last else "The task has no complete checkpoint."))
    if id != ids[-1]:
        say(f"checkpoint {id} is not the newest. {ids[-1]} is newer")
    return meta


def snapshot(head):
    """Write the working tree as a git tree, using a copy of the index. Returns its id."""
    if git("rev-parse", "--is-shallow-repository") == "true":
        raise Error("this clone is shallow. Run git fetch --unshallow first")
    if os.path.exists(git("rev-parse", "--git-path", "MERGE_HEAD")):
        say("a merge is in progress. The checkpoint keeps the files but not the merge's parents")
    new = git("ls-files", "-z", "--others", "--exclude-standard").split("\0")[:-1]
    say(f"{len(new)} untracked files included" + "".join(f"\n  {json.dumps(n)}" for n in new))
    with tempfile.TemporaryDirectory(prefix="checkpoint-") as d:
        env = {"GIT_INDEX_FILE": d + "/index"}
        with contextlib.suppress(FileNotFoundError):
            with open(git("rev-parse", "--git-path", "index"), "rb") as a, \
                    open(d + "/index", "wb") as b:
                b.write(a.read())
        git("add", "-A", env=env, limit=LONG)
        tree = git("write-tree", env=env)
        dirty = git("diff-files", "--raw", "-z", "--ignore-submodules=none", env=env)
    # Each change is ":<old mode> <new mode> <old id> <new id> <status>", then its path.
    changed = git("diff-tree", "-r", "-z", "--raw", "--no-renames", head, tree)
    fields = (changed + dirty).split("\0")
    changes = [(c.split()[1], p) for c, p in zip(fields[::2], fields[1::2]) if not c.endswith("D")]
    paths = [p for _, p in changes]
    nested = [p for mode, p in changes if mode == "160000"]
    if nested:
        raise Error("can't save changed submodules or nested repositories: " + json.dumps(nested))
    if paths:
        out = git("check-attr", "-z", "--stdin", "filter", stdin="\0".join(paths) + "\0")
        out = out.split("\0")
        lfs = [p for p, value in zip(out[::3], out[2::3]) if value == "lfs"]
        if lfs:
            raise Error("can't save the content of changed Git LFS files: " + json.dumps(lfs))
    return tree


def save(store, resources, owner, given, branch):
    task, key = resources[0], key_for(resources[0])
    bad = problem(given, GIVEN)
    if bad:
        raise Error(bad)
    if set(given) & set(ADDED):
        raise Error("save sets these metadata fields itself: " + ", ".join(set(given) & set(ADDED)))
    check_claims(resources, owner)
    head = git("rev-parse", "HEAD")
    tree = snapshot(head)
    tip = claim.branch_tip(f"refs/heads/{branch}")
    try:
        base = git("merge-base", head, tip) if tip else None
    except Error:
        base = None                  # HEAD and the branch share no history
    with scratch() as repo:
        ids = store.ids(key, repo)
        previous = last_complete(store, key, ids, repo)
        if ids and previous != ids[-1]:
            say(f"checkpoint {ids[-1]} is not usable. The new one follows {previous}")
        if previous:
            store.load(key, previous, repo)
            copy_out(repo)
    meta = {"format": FORMAT, "task": task, "identity": owner, "time": round(time.time(), 3),
            "branch": branch, "base": base, "head": head, "previous": previous, **given}
    parents = [x for p in (head, previous) if p for x in ("-p", p)]
    id = git("-c", "user.name=checkpoints", "-c", "user.email=checkpoints@localhost",
             "commit-tree", tree, *parents, stdin=json.dumps(meta, indent=1))
    store.save(key, id, meta, resources, owner)
    try:
        with scratch() as repo:
            usable(store, key, id, repo)
    except (Error, Refused) as e:
        raise Error(f"checkpoint {id} was sent, but reading it back failed: {e}")
    print(id)


def show_all(store, key):
    with scratch() as repo:
        ids, complete = store.ids(key, repo), 0
        for id in ids:
            meta, bad = store.read(key, id, repo)
            complete += not bad
            print(f"{id}\tunusable: {bad}" if bad else "\t".join(
                [id, f"{meta['time']:.3f}", meta["identity"], " ".join(meta["status"].split())]))
        if not ids:
            raise Refused("the task has no checkpoints")
        if complete < len(ids):
            raise Refused(f"{len(ids) - complete} checkpoints can't be used. The last complete one "
                          f"is {last_complete(store, key, ids, repo)}")


def resume(store, task, owner, id):
    check_claims([task], owner)
    if git("status", "--porcelain", "--untracked-files=all"):
        raise Error("the working tree has changes. Resume in a clean clone")
    key = key_for(task)
    with scratch() as repo:
        meta = usable(store, key, id, repo)
        if meta["identity"] == owner:
            raise Refused("this checkpoint was saved under your current claim. Take a new claim")
        store.load(key, id, repo)
        copy_out(repo)
    name = f"checkpoint-{id[:12]}"
    git("checkout", "-q", "--no-track", "-b", name, meta["head"], limit=LONG)
    # The index keeps the snapshot too, so that no file in it can become an ignored file.
    git("read-tree", "-m", "-u", "HEAD", id, limit=LONG)
    print(json.dumps(meta, indent=1))
    say(f"restored on the local branch {name}, with the unfinished changes staged")
    branch, tip = meta["branch"], claim.branch_tip(f"refs/heads/{meta['branch']}")
    if not tip or not meta["base"]:
        say(f"can't compare with {branch}, because it is missing or the checkpoint has no base")
    elif tip == meta["base"]:
        say(f"{branch} is still at the checkpoint's base")
    else:
        say(f"{branch} has moved from {meta['base']} to {tip}. Update to it, and check the "
            "task's dependencies and contracts again")
    say("A checkpoint is not an approval. Run every gate again before you publish")


def main():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("action", choices=["save", "list", "show", "verify", "resume", "drop"])
    p.add_argument("name", nargs="+", help="a task, a checkpoint id, or both")
    p.add_argument("--meta", help="save: JSON file, or - for stdin")
    p.add_argument("--branch", default="main", help="save: where publish will push (default main)")
    a = p.parse_args()
    if a.action != "save" and len(a.name) != (2 if a.action == "resume" else 1):
        p.error(f"wrong number of arguments for {a.action}")
    if a.action == "save" and not a.meta:
        p.error("save needs --meta")
    owner = os.environ.get("AGENT_ID", "")
    if a.action in ("save", "resume", "drop") and not owner:
        p.error("set AGENT_ID to the claim's identity")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))    # so that temporary files go
    given = None
    if a.meta:
        try:
            with contextlib.nullcontext(sys.stdin) if a.meta == "-" else open(a.meta) as f:
                given = json.load(f)
        except ValueError as e:
            raise Error(f"the metadata is not valid JSON: {e}")
    os.chdir(git("rev-parse", "--show-toplevel"))
    store, name = destination(), a.name[0]
    if a.action == "save":
        save(store, list(dict.fromkeys(a.name)), owner, given, a.branch)
    elif a.action == "list":
        show_all(store, key_for(name))
    elif a.action == "resume":
        resume(store, name, owner, a.name[1])
    elif a.action == "drop":
        store.drop(key_for(name), name, owner)
    else:
        key = store.key_of(name)
        if not key:
            raise Refused(f"checkpoint {name} doesn't exist. Run list to see a task's checkpoints")
        with scratch() as repo:
            meta = usable(store, key, name, repo)
        if a.action == "show":
            print(json.dumps(meta, indent=1))


if __name__ == "__main__":
    try:
        main()
    except Refused as e:
        say(f"refused: {e}")
        sys.exit(1)
    except (Error, OSError) as e:
        say(f"error: {e}")
        sys.exit(2)
