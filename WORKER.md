## Worker (v0.2)

Word limit: 400.

One page for an ordinary task. Read it each session. Read other files only when a named situation below calls for them.

## Each session

1. Pick an open task in `tasks/` whose dependencies are done. Claim it:
   `claim.py run T-NNN path:<unmergeable files> -- ./do-task T-NNN`
   If the claim is refused, pick another task.
2. Read the task file and the contracts it touches.
3. Make the change. Run the task's check and the workstream's gates. Don't weaken a check to get past it.
4. Push the branch and open a pull request:
   `claim.py publish T-NNN path:<same files> --branch <task branch>`
   Wait for the gates and the verifier to pass. Run `claim.py check` for each claim, then merge while the claims are still live. Run `checkpoint.py drop T-NNN` after the merge.
5. Follow `WRITING.md` for task notes, commits and pull request descriptions.

## When you stop before the merge

Save a checkpoint before a planned stop, a handoff or a context reset, and at least every 15 minutes during a long task:
`checkpoint.py save T-NNN path:<files> --meta status.json`
Write what was tried and learned in the task file. Report the checkpoint's id, or say why none could be saved. If `CHECKPOINT_TO` is unset, the save fails; don't send the work elsewhere.

## Stop and report the whole run when

- A budget is used up.
- Main is broken and one repair attempt failed.
- A check is found to be wrong.
- A whole cycle ended with no merged work.

## Named situations

| Situation | Read |
|---|---|
| First time in this project | `PROTOCOL.md`, then `PROJECT.md` |
| No approved `PROJECT.md` | `TAILORING.md`, and run it |
| Change needs a human, or might change the goals | `PROTOCOL.md` section 8 |
| Change touches `contracts/` | `PROTOCOL.md` section 7 |
| Verifying another worker's change | `PROTOCOL.md` section 6 |
| Can't run git | `hosted/README.md` |
| Replacing the claim tool | `CLAIMS.md` |
