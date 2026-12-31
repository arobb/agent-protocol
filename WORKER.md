# Worker (v0.2)

Word limit: 400.

`claim.py run` holds the task's claims while `do-task` starts you, then a verifier, then merges. Never call `claim.py`. Read this each session, and other files only when it calls for them.

## Each session

1. Read the file in `tasks/` named by your task id, and the contracts it touches. If the task isn't `open` on current main, stop and report.
2. If `do-task` gave you a branch, or your workspace holds this run's work, continue there. Otherwise resume the latest checkpoint, if any, and re-run the recorded checks:
   `checkpoint.py list <task>`
   `checkpoint.py resume <task> <id>`
   If it is missing or corrupt, pick an older id or start on current main. If `resume` refuses a checkpoint saved under your current claim, stop and report that resuming needs a new `claim.py run`. Section 5 of `PROTOCOL.md` has the resume rules.
3. Make the change. Run the task's check and the workstream's gates listed in `PROJECT.md`. Never weaken a check.
4. When they pass, set `status: done` in the task file and commit everything, because uncommitted work isn't published.
5. Give the task id, what changed and the check output to `do-task`.

Follow `WRITING.md` for all text.

## When you stop before the merge

Before a planned stop, a handoff or a context reset, and at least every 15 minutes during a long task:

1. Write in the task file what you tried and learned. Change `status: done` back to `open`.
2. Run `checkpoint.py save <task> path:<files> --meta -`, with the JSON that `checkpoint.py --help` describes on stdin. Name only `path:` claims that `do-task` listed, or `save` refuses.
3. Report the checkpoint id and any files that `save` warns it left out. If `save` fails, report why, and don't send the work elsewhere.

## Stop the whole run and report when

- A budget is used up.
- Main is broken and one repair attempt failed.
- A check is found to be wrong.
- A whole cycle ended with no merged work.

## Named situations

| Situation | Read |
|---|---|
| First time in this project | `PROTOCOL.md`, then `PROJECT.md` |
| No approved `PROJECT.md`, unless the task is part of tailoring | Nothing. Stop and report |
| Change needs a human, or might change the goals | Section 8 of `PROTOCOL.md` |
| Change touches `contracts/` | Section 7 of `PROTOCOL.md` |
