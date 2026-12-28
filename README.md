# agent-protocol

A small, reusable protocol for several coding agents working in one git repository, with a human involved only where it matters.

Every project uses the same `PROTOCOL.md`. After prototyping, each project researches its needs and records its own settings in `PROJECT.md`.

**Status: v0.1.** The claim tool is tested. The protocol as a whole has not yet been used on a real project.

| File | Purpose |
|---|---|
| `PROTOCOL.md` | Rules that are the same in every project |
| `WRITING.md` | How agents write docs, task notes, commit messages and replies |
| `TAILORING.md` | How to turn a prototype into an approved `PROJECT.md` |
| `PROJECT.template.md` | What tailoring fills in |
| `claim.py` | Gives each task to exactly one agent. Needs Python 3 and git, nothing else |

## Use it in a project

1. Build a rough prototype first.
2. Copy `PROTOCOL.md`, `TAILORING.md`, `PROJECT.template.md`, `WRITING.md` and `claim.py` into the project. If you redistribute it, include `LICENSE` too.
3. Tell one agent: *"Follow TAILORING.md for this project."*
4. Confirm the goals when it asks, then approve `PROJECT.md`.
5. Write `do-task`, the project's script that runs a worker, then a verifier, then the merge.

To upgrade, replace the copied files. Project-specific rules live only in `PROJECT.md`, so nothing is lost.

## Claims

```
claim.py run T-014 -- ./do-task T-014
claim.py list
```

Claims are refs on the git remote under `refs/claims/`. If your host rejects those, set `CLAIM_PREFIX=refs/heads/claims/`. Run `claim.py --help` for the rest.

## Tests

```
tests/test_claim.sh
```

Takes about a minute. It covers racing agents, expiry, crashes, lost claims and remote outages, all against a temporary local repository.

## License

Copyright 2026 Andy Robb. Licensed under the [Apache License 2.0](LICENSE).
