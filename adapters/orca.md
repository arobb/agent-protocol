# Orca adapter

Word limit: 600.

This design runs the task loop in section 5 of `PROTOCOL.md` with Orca workers. The commands match the help of Orca 1.4.329, but no task has run this way.

## Who holds the claims

Start each task from an Orca terminal without an agent, because `do-task` reads that terminal's mail:

```
claim.py run T-014 path:hw/pcb/main.kicad_pcb -- ./do-task T-014
```

`claim.py run` takes every claim, renews them, and releases them when `do-task` exits. `do-task` is the coordinator, and stays running through every wait, retry and the merge.

If several coordinators try one task on the same `CLAIM_REMOTE`, the remote accepts one claim. The others exit before `do-task` starts, so they dispatch nothing. This holds only if `do-task` alone starts workers, and exits first if `claim.py check T-014` fails.

`do-task` gets the claims' identity as `AGENT_ID`, but not the list of claims. At the start, it saves every resource that `claim.py list` shows for that identity.

## What do-task runs

Prefix each command with `orca orchestration`, and add `--environment local --json`.

| Step | Command |
|---|---|
| Create a mailbox | `run-create --objective T-014` |
| Start the worker | `worker-start --run <run> --agent <agent> --worktree new-child --name T-014 --spec-file <file>` |
| Wait for a report | `check --run <run> --wait --types worker_done,question,escalation --timeout-ms <n>` |
| Start the verifier | `worker-start` with another name and `--base-branch <task branch>` |
| Return a failure | `send --to dispatch:<id> --subject <title> --body-file <evidence>` |
| Stop a worker | `worker-stop --dispatch <id>` |

1. Start the worker and wait. A timeout doesn't show that the worker stopped, so wait again until the project's time limit.
2. In the worker's worktree, run `claim.py publish --branch <task branch>` with every saved claim, then open the pull request.
3. Start a new verifier for each attempt and wait.
4. After a pass, wait for the gates, run `claim.py check` for every saved claim, and merge at once.
5. After a fail, send the evidence to the worker and repeat from the wait in step 1, up to the project's attempt limit.

On a question, an escalation or a limit, have the worker save a checkpoint if it can, then exit. A later run takes new claims and follows the resume rules in section 5.

Before any exit, stop every worker that `worker-list --run <run>` shows. If `worker-stop` exits 1, it couldn't prove that the agent stopped. Keep `do-task` running to hold the claims, and tell a person.

## What the specs say

Orca workers don't inherit `do-task`'s environment. Each spec says that `do-task` started the agent, and names its role and task.

- The worker's spec gives the files it may edit, and the `AGENT_ID`, `CHECKPOINT_TO` and `CLAIM_*` values that `checkpoint.py` needs.
- The verifier's spec gives what section 6 lists and asks for `pass` or `fail`. Orca's `succeeded` outcome means only that the verifier finished, so `do-task` treats any answer except `pass` as a fail.

## Limits

- Supervision is cooperative. An Orca worker isn't a child process of `claim.py run`, so stopping `do-task` doesn't stop it. `do-task` should trap SIGTERM and run `worker-stop` for each worker, but gets at most 10 seconds before SIGKILL. No Orca run has shown that this is enough. If `do-task` is killed, nothing stops the worker, which can keep editing after another agent takes the task.
- `send --interrupt` ends a turn, not the worker, so it isn't a deadline stop.
- Orca doesn't enforce invariants 1 or 4. Withhold the credentials that invariant 2 covers.
