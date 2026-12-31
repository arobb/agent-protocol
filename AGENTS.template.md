# Agents

Word limit: 150.

Continue <project>.

If you can't run git, read `hosted/README.md` before any work.

If `do-task` started you, do only the task and role it gave you, and never run `claim.py run` or `do-task`. Workers follow `WORKER.md`. Verifiers follow section 6 of `PROTOCOL.md` and only return pass or fail.

Otherwise, run one task:

1. Read `PROTOCOL.md` if you are new here, then `PROJECT.md`. If `PROJECT.md` is missing or not approved, follow `TAILORING.md` instead.
2. On current main, pick an `open` task in `tasks/` whose dependencies are `done`.
3. Run `claim.py run <task> path:<file> -- ./do-task <task>`, with a `path:` claim for every unmergeable file the task touches. If a claim is refused before `do-task` starts, pick another task. If no ready task is left, stop and report.
4. When the command ends, finish the cleanup in section 6 of `PROTOCOL.md` and report.
