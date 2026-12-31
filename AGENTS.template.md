# Agents

Word limit: 150.

Continue <project>.

If `do-task` started you, do only the task and role it gave you, and never run `claim.py run` or `do-task`. A worker follows `WORKER.md`. A verifier follows section 6 of `PROTOCOL.md`.

Otherwise, run one task:

1. Pick an `open` task whose dependencies are `done`.
2. Run `claim.py run <task> path:<file> -- ./do-task <task>`, with a `path:` claim for every unmergeable file the task touches. `claim.py run` holds the claims while `do-task` starts a worker, then a verifier, then merges. If it prints `refused`, pick another task.
3. Stop when the command ends, and report the result.

If you can't run git, read `hosted/README.md` before any work.

Read `PROTOCOL.md` and `PROJECT.md` the first time you work on this project, and whenever a situation named in `WORKER.md` sends you there.
