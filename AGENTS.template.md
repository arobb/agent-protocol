# Agents

Word limit: 150.

Continue <project>.

If `do-task` started you, do only the task and role it gave you, and never run `claim.py run` or `do-task`. A worker follows `WORKER.md`. A verifier follows section 6 of `PROTOCOL.md` and only returns pass or fail.

Otherwise, run one task:

1. Read `PROJECT.md`. If it is missing or not approved, follow `TAILORING.md` instead.
2. Pick an `open` task whose dependencies are `done`.
3. Run `claim.py run <task> path:<file> -- ./do-task <task>`, with a `path:` claim for every file the task touches that `PROJECT.md` lists as unmergeable. The command holds the claims while `do-task` starts a worker, then a verifier, then merges. If a claim is refused before `do-task` starts, pick another task.
4. Stop when the command ends, and report the result.

If you can't run git, read `hosted/README.md` before any work.

Read `PROTOCOL.md` the first time you work on this project.
