# Agents

Word limit: 150.

Continue <project>.

Follow `WRITING.md`, also in chat replies.

If you can't run git, read `hosted/README.md` first.

If `do-task` started you, do only the task and role it gave, and never run `claim.py run` or `do-task`. Workers follow `WORKER.md`. Verifiers follow section 6 of `PROTOCOL.md` and only return pass or fail.

Otherwise, run one task:

1. Read `PROTOCOL.md` if new here, then `PROJECT.md`. Without an approved `PROJECT.md`, follow `TAILORING.md` instead.
2. On current main, pick an `open` task in `tasks/` whose dependencies are `done`. Include tasks with work left behind (section 5 of `PROTOCOL.md`).
3. Run `claim.py run <task> path:<file> -- ./do-task <task>`, with a `path:` claim for each unmergeable file it touches. If a claim is refused before `do-task` starts, pick another task. If none is left, stop and report.
4. When the command ends, finish the cleanup in section 6 of `PROTOCOL.md` and report.
