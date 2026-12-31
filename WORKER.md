# Worker (v0.2)

Word limit: 400.

The harness runs each task under `claim.py run`, which holds the claim and starts `do-task`. `do-task` starts you, waits for you to finish, opens the pull request and merges it. You never call `claim.py` yourself. Read this each session, and read other files only when a named situation below calls for them.

## Each session

1. Read the task file in `tasks/` named by the id `do-task` passed you, and read the contracts it touches.
2. If a checkpoint exists for the task, resume the latest id and re-run the recorded checks:
   `checkpoint.py list <task>`
   `checkpoint.py resume <task> <id>`
   If the checkpoint is missing or corrupt, pick an older id or start on current main. Section 5 of `PROTOCOL.md` has the resume rules.
3. Make the change. Run the task's check and the workstream's gates listed in `PROJECT.md`. Don't weaken a check to get past it.
4. Hand the task id, the diff and the check output back to `do-task`. `do-task` runs `claim.py publish`, waits for the gates and the verifier to pass, and runs `claim.py check` for every claim before the merge.
5. Follow `WRITING.md` for task notes, commits and pull request descriptions.

## When you stop before the merge

Save a checkpoint before a planned stop, a handoff or a context reset, and at least every 15 minutes during a long task:
`checkpoint.py save <task> path:<files> --meta status.json`
`checkpoint.py --help` lists the fields of `status.json`.
Write in the task file what you tried and learned. Report the checkpoint id, or say why none could be saved. If `CHECKPOINT_TO` is unset, the save fails; don't send the work elsewhere.

## Stop the whole run and report when

- The budget is used up.
- Main is broken and one repair attempt failed.
- A check is found to be wrong.
- A whole cycle ended with no merged work.

## Named situations

| Situation | Read |
|---|---|
| First time in this project | `PROTOCOL.md`, then `PROJECT.md` |
| No approved `PROJECT.md` | `TAILORING.md`, and run it |
| Change needs a human, or might change the goals | Section 8 of `PROTOCOL.md` |
| Change touches `contracts/` | Section 7 of `PROTOCOL.md` |
| Verifying another worker's change | Section 6 of `PROTOCOL.md` |
| Can't run git | `hosted/README.md` |
| Replacing the claim tool | `CLAIMS.md` |
