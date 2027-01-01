#!/usr/bin/env python3
# Copyright 2026 Andy Robb
# SPDX-License-Identifier: Apache-2.0
"""Gives every merge to main a version number. CONTRIBUTING.md has the rules.

  version.py check <commit> [branch]   fail unless the commits that <commit> adds to the branch
                                       on the remote (default main) declare the kind of change
  version.py tag                       tag HEAD on the remote and create its GitHub release

.github/workflows/test.yml runs both. `tag` refuses to run for anything except a push to main.
"""
import os
import re
import subprocess
import sys

TRIES = 5
KINDS = ("fix", "feature", "breaking")    # from smallest to largest
START = (0, 2, 0)    # the version to count from before the first tag
HELP = """End the message of a commit with one of these lines, in the same paragraph as any Co-Authored-By line:
  Change: breaking
  Change: feature
  Change: fix
CONTRIBUTING.md says which one to use. """


class Error(Exception):
    pass


def git(*args):
    return subprocess.run(["git", *args], check=True, stdout=subprocess.PIPE, text=True).stdout


def need_history():
    if git("rev-parse", "--is-shallow-repository").strip() != "false":
        raise Error("this needs the full history, so set fetch-depth to 0")


def declared(*commits):
    """The value of every Change trailer in the commits that `git log` lists."""
    return [v for v in git("log", "--format=%(trailers:key=Change,valueonly,unfold)", *commits).splitlines() if v]


def check(commit, branch="main"):
    need_history()
    added = f"refs/remotes/origin/{branch}..{commit}"
    values = declared(added)
    unknown = [v for v in values if v not in KINDS]
    if unknown:
        raise Error(f"unknown kind of change: {unknown[0]!a}. {HELP}Change the message of the commit that has it.")
    if not values and git("rev-list", "-1", added):
        raise Error(f"no commit declares the kind of change. {HELP}`git commit --allow-empty` can add one.")


def kind(commit):
    """The largest kind that a commit on main declares, or None. For a merge, its branch declares it."""
    parents = git("rev-parse", f"{commit}^@").split()
    values = declared(f"{parents[0]}..{parents[1]}") if len(parents) > 1 else declared("-1", commit)
    return max((v for v in values if v in KINDS), key=KINDS.index, default=None)


def merges(since):
    """(commit, kind) of each merge to main after a version, oldest first.

    Without a version, this starts at the merge that added this script."""
    after = [f"^refs/tags/{name(since)}"] if since else []
    commits = git("rev-list", "--first-parent", "--reverse", "HEAD", *after).split()
    return [(c, kind(c)) for c in commits if since or git("ls-tree", c, ".github/version.py")]


def raised(version, change):
    major, minor, n = version
    if change == "breaking" and major > 0:
        return major + 1, 0, 0
    if change in ("breaking", "feature"):
        return major, minor + 1, 0
    return major, minor, n + 1


def versions(*which):
    """The version tags that `git tag` lists, as sorted (major, minor, n)."""
    number = r"(0|[1-9][0-9]*)"
    found = (re.fullmatch(rf"v{number}\.{number}\.{number}", t) for t in git("tag", "--list", *which).splitlines())
    return sorted(tuple(map(int, m.groups())) for m in found if m)


def name(version):
    return "v{}.{}.{}".format(*version)


def last_before_head():
    """The highest version of an older commit, or None."""
    older = set(versions("--merged", "HEAD")) - set(versions("--points-at", "HEAD"))
    return max(older, default=None)


def next_version():
    """The number that HEAD gets if each merge since the last version counts, tagged or not."""
    last = last_before_head()
    version = last or START
    for commit, change in merges(last):
        if change is None:
            print(f"::warning::{commit} doesn't declare the kind of change, so it counts as a fix")
        version = raised(version, change)
    return version


def tag_head():
    """Returns the version of HEAD, or None if it can't have one."""
    for _ in range(TRIES):
        git("fetch", "-q", "--prune", "origin", "+refs/tags/*:refs/tags/*")
        here = versions("--points-at", "HEAD")
        if here:
            return here[-1]
        new = next_version()
        newer = versions("--contains", "HEAD")
        if newer and newer[0] <= new:
            print(f"::warning::This commit gets no version, because a newer one already has {name(newer[0])}")
            return None
        # Without --force, git refuses to move a tag that was created since the fetch. The next
        # round reads the result, which is also correct if the remote's reply was lost.
        subprocess.run(["git", "push", "-q", "origin", f"HEAD:refs/tags/{name(new)}"])
    raise Error(f"could not create a tag in {TRIES} tries")


def release(version):
    """Create the GitHub release of a tag, unless an earlier run did."""
    tag = name(version)
    if subprocess.run(["gh", "release", "view", tag], stdout=subprocess.DEVNULL).returncode == 0:
        return
    command = ["gh", "release", "create", tag, "--verify-tag", "--generate-notes",
               f"--latest={str(version == versions()[-1]).lower()}"]
    last = last_before_head()
    if last:
        command += ["--notes-start-tag", name(last)]
    if any(change == "breaking" for _, change in merges(last)):
        command += ["--title", f"{tag} (breaking)",
                    "--notes", "This version has a breaking change. Read the pull requests below before you update."]
    subprocess.run(command, check=True)


def tag():
    if (os.environ.get("GITHUB_EVENT_NAME"), os.environ.get("GITHUB_REF")) != ("push", "refs/heads/main"):
        raise Error("only a push to main gets a version")
    need_history()
    version = tag_head()
    if version:
        print(name(version), flush=True)
        release(version)


def main():
    command, *args = sys.argv[1:] or [""]
    try:
        if command == "check" and len(args) in (1, 2):
            check(*args)
        elif command == "tag" and not args:
            tag()
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except (Error, OSError, subprocess.CalledProcessError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
