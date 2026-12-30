# Orca adapter

Word limit: 600.

Orca is an orchestration layer. It starts chats as workers, routes mail between them, and wakes a coordinator chat when a worker reports. A project uses it to run the task loop in `PROTOCOL.md` without a person starting each session.

Orca is not a git host, a claim backend or a checkpoint store. The project still uses the host for pull requests, `claim.py` for claims, and whatever `CHECKPOINT_TO` points at for checkpoints.

## Mapping to the core

| Core action | Orca form |
|---|---|
| Start a worker on a task | `orchestration worker-start --worktree new-child --name <task> --spec-file <file>` |
| Start a verifier with fresh context | A second `worker-start`, with a different agent (`--agent codex`) or model, and no access to the worker's chat |
| Supervisor stops a worker before its claim expires | The coordinator sends `orchestration send --interrupt`, or waits for `worker_done` |
| Hand work back to the worker after a fail verdict | `orchestration send` the verifier's evidence to the worker's dispatch id |
| Checkpoint before a context reset | The worker runs `checkpoint.py save` in its workspace, as `PROTOCOL.md` section 5 describes |

Claims still live on the git remote as `refs/claims/`. Orca stores none of them. A worker that loses its claim is stopped by `claim.py run`, not by Orca.

## Roles under Orca

- Coordinator: the chat that reads the driving issue, dispatches the worker and the verifier, and merges the pull request after both pass. It must not edit the files the worker or verifier touch, so that it can remain the verifier's sender without breaking invariant 4.
- Worker: a worker started with `--worktree new-child` to isolate its edits. Its spec lists the task, the change, the files it may edit, and the evidence that proves it is done. It opens a pull request when the change passes the gates.
- Verifier: a separate worker started by the coordinator with no access to the worker's chat and preferably a different agent or model. Its spec lists the pass criteria, points at section 6 of `PROTOCOL.md`, and tells it not to merge. The worker never starts its own verifier.

## Autonomous progression

The coordinator can chain steps without waking a person every time:

1. Dispatch a worker for the first unchecked step of the driving issue.
2. When the worker reports done, dispatch a verifier for the resulting pull request.
3. On a pass verdict, merge the pull request and check off the step.
4. On a fail verdict, send the verifier's evidence back to the worker with `orchestration send`. After a second fail, stop and ask a person.

The coordinator stops and asks a person when invariant 1 applies, when the verifier fails twice in a row, or when the issue has no unchecked steps left.

## What Orca does not do

- Orca does not approve anything in invariant 1. A worker that reaches a publish, release or external contact asks a person through the coordinator.
- Orca does not enforce claims. A worker that runs outside `claim.py run` can edit files without a claim, so the project's `do-task` must call `claim.py run` itself.
- Orca does not keep a merge from happening while a claim is lost. `claim.py check` before the merge, as section 6 describes, is still required.
