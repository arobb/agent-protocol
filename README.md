# agent-protocol

This repository holds a small, reusable protocol for several coding agents working in one git repository. Agents ask a human to approve actions that leave the repository or can't be undone, and changes to the project's goals.

Every project uses the same `PROTOCOL.md`. After prototyping, each project researches its needs and records its own settings in `PROJECT.md`.

This is version 0.2. The claim tool is tested, but no real project has used the whole protocol yet.

| File | Purpose |
|---|---|
| `PROTOCOL.md` | Rules that are the same in every project |
| `WRITING.md` | How agents write docs, task notes, commit messages and replies |
| `TAILORING.md` | How to turn a prototype into an approved `PROJECT.md` |
| `PROJECT.template.md` | What tailoring fills in |
| `CLAIMS.md` | Rules that any claim backend must follow, and which backends pass |
| `claim.py` | Gives each task to exactly one agent. Needs only Python 3 and git |
| `checkpoint.py` | Saves unfinished work so that another agent can resume it. Needs `claim.py` |
| `hosted/` | Runs `claim.py` in GitHub Actions for agents that can write to GitHub but can't run git |

## Use it in a project

1. Build a rough prototype first.
2. Copy `PROTOCOL.md`, `TAILORING.md`, `PROJECT.template.md`, `CLAIMS.md`, `WRITING.md`, `claim.py` and `checkpoint.py` into the project. If you redistribute it, include `LICENSE` too.
3. Tell one agent: "Follow TAILORING.md for this project."
4. Confirm the goals when it asks, then approve `PROJECT.md`.
5. Write `do-task`, the project's script that runs a worker, then a verifier, then the merge.

To upgrade, replace the copied files. Replacing them leaves your project-specific rules in `PROJECT.md` unchanged.

## Claims

```
claim.py run T-014 -- ./do-task T-014
claim.py publish T-014    # inside do-task, to merge
claim.py list
```

Claims are refs on the git remote under `refs/claims/`. If your host rejects those, set `CLAIM_PREFIX=refs/heads/claims/`. `claim.py --help` lists all commands and exit codes. For agents that can't run git, see `hosted/README.md`.

## Checkpoints

```
export CHECKPOINT_TO=remote    # or the absolute path of a folder
checkpoint.py save T-014 --meta status.json
checkpoint.py list T-014
checkpoint.py resume T-014 <id>
```

Nothing is saved or sent until you set `CHECKPOINT_TO`. `checkpoint.py --help` describes what each destination receives.

## Tests

```
tests/test_claim.sh
tests/test_checkpoint.sh
tests/test_broker.sh
tests/conformance.sh <disposable-remote> [claim command]
```

`test_claim.sh` tests `claim.py`. It takes about a minute and covers racing agents, expiry, crashes, lost claims, stale publishing and remote outages against a temporary local repository. `conformance.sh` tests any claim backend against `CLAIMS.md`, and pushes to main in the repository that you give it unless you set `BRANCH`.

## License

Copyright 2026 Andy Robb. Licensed under the [Apache License 2.0](LICENSE).
