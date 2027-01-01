# agent-protocol

Word limit: 700.

This repository holds a small, reusable protocol for several coding agents working in one git repository. Agents ask a human to approve actions that leave the repository or can't be undone, and changes to the project's goals.

Every project uses the same `PROTOCOL.md`. After prototyping, each project researches its needs and records its own settings in `PROJECT.md`.

This is version 0.2. The claim tool is tested, but no real project has used the whole protocol yet.

| File | Purpose |
|---|---|
| `PROTOCOL.md` | Rules that are the same in every project |
| `WORKER.md` | One page for an ordinary task, pointing to other files for named situations |
| `WRITING.md` | How agents write docs, task notes, commit messages and replies |
| `TAILORING.md` | How to turn a prototype into an approved `PROJECT.md` |
| `PROJECT.template.md` | What tailoring fills in |
| `AGENTS.template.md` | Starting point for an agent. A project copies it as `AGENTS.md`, so "Continue \<project\>" is enough to start a session |
| `CLAIMS.md` | Rules that any claim backend must follow, and which backends pass |
| `claim.py` | Gives each task to exactly one agent. Needs only Python 3 and git |
| `checkpoint.py` | Saves unfinished work so that another agent can resume it. Needs `claim.py` |
| `loop.py` | Runs `do-task` for each ready task, within limits |
| `hosted/` | Runs `claim.py` in GitHub Actions for agents that can write to GitHub but can't run git |
| `adapters/` | Maps the core to other tools. `orca.md` covers Orca, and is untested |

## Use it in a project

1. Build a rough prototype first.
2. Copy `PROTOCOL.md`, `WORKER.md`, `AGENTS.template.md`, `TAILORING.md`, `PROJECT.template.md`, `CLAIMS.md`, `WRITING.md`, `claim.py`, `checkpoint.py` and `loop.py` into the project. Step 4 of `TAILORING.md` copies `AGENTS.template.md` as `AGENTS.md`. If any agent can't run git, copy `hosted/README.md` too. If you redistribute the protocol, include `LICENSE`.
3. Tell one agent: "Follow TAILORING.md for this project."
4. Confirm the goals when it asks, then approve `PROJECT.md`.
5. Write `do-task`, the project's script that does what sections 5 and 6 of `PROTOCOL.md` assign to it. It must tell each agent it starts that `do-task` started it, and give its task id and role.

To upgrade, replace the copied files. Your project-specific rules in `PROJECT.md` stay unchanged.

## Claims

```
claim.py run T-014 -- ./do-task T-014
claim.py publish T-014 --branch task/T-014    # inside do-task, before a pull request
claim.py list
```

Claims are refs on the git remote under `refs/claims/`. If your host rejects those, set `CLAIM_PREFIX=refs/heads/claims/`. `claim.py --help` lists all commands and exit codes. For agents that can't run git, see `hosted/README.md`.

## Checkpoints

```
export CHECKPOINT_TO=remote    # or the absolute path of a folder
checkpoint.py save T-014 --meta -    # JSON on stdin
checkpoint.py list T-014
checkpoint.py resume T-014 <id>
```

Nothing is saved or sent until you set `CHECKPOINT_TO`. `checkpoint.py --help` describes what each destination receives.

## Protect main on GitHub

`.github/rulesets/protect-main.json` is a ruleset for GitHub. It requires a pull request, a branch that is up to date with main, and a passing `claim` check, and it blocks force pushes and deletion. It doesn't require an approval, so agents can merge verified work without a human.

The file has no effect until a person with admin access imports it. In the repository, open Settings, then Rulesets, then New ruleset, choose Import a ruleset, select the file, and select Create. GitHub Free supports rulesets only on public repositories.

In another project, replace `claim` with the name of a job that runs on every pull request. If a path filter skips the whole workflow, the check stays pending and blocks the merge.

Section 6 of `PROTOCOL.md` describes how agents merge while the ruleset is active, and the small risk that remains because GitHub doesn't check claims.

## Tests

```
tests/test_claim.sh
tests/test_checkpoint.sh
tests/test_loop.sh
tests/test_broker.sh
tests/conformance.sh <disposable-remote> [claim command]
```

`test_claim.sh` tests `claim.py`. It takes 2 to 4 minutes and covers racing agents, expiry, crashes, lost claims, stale publishing and remote outages against a temporary local repository. `conformance.sh` tests any claim backend against `CLAIMS.md`, and pushes to main in the repository that you give it unless you set `BRANCH`.

## License

Copyright 2026 Andy Robb. Licensed under the [Apache License 2.0](LICENSE).
