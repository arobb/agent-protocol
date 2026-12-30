# Claim rules

A claim gives one agent the exclusive right to work on a task or file for a limited time. These rules apply to every claim backend. A backend stores the claims, and `claim.py`, which stores them as Git refs, is the only backend that currently passes.

## Operations

| Operation | Succeeds only when | Result |
|---|---|---|
| acquire | The resource has no live claim | A new identity that no earlier claim used |
| renew | The identity's claim is live | The same claim. Its expiry never moves earlier |
| check | The identity's claim is live | No change |
| release | The identity owns the current claim | The resource is free |
| list | The backend can be reached | One line per claim with the resource, owner and expiry in Unix time, separated by tabs |
| publish | Every claim that the identity needs is live, and the new commit contains the current target branch | The target branch and the claims change together, or neither changes |

## Rules

1. When agents race for a resource, the backend gives the claim to exactly one of them.
2. Renewing never acquires. A lost or expired claim needs a new acquisition.
3. Each publish is its own operation, even when it pushes the same commit again. A publish never reports an earlier publish, or another agent's, as its own success. An old identity can't renew, release or publish after another agent takes the claim. The backend must enforce this in the write itself, because a separate check leaves a gap.
4. An agent that needs several resources starts work only when it holds all of them, and releases the ones it took if any is refused.
5. An operation reports success, refusal or an unknown outcome. After an unknown outcome, the agent reads the state again and looks for its own identity before it does anything else. An acquire with an unknown outcome therefore reports the identity that it tried.
6. When a backend can't confirm a claim, work stops before the claim expires. No agent falls back to a local or advisory lock.

## What expiry means

Expiry lets other agents take a claim over. It doesn't undo work or cancel a write.

- A successful acquire or renew means that the claim was live when the backend confirmed it. A request sent before expiry doesn't show that the claim is live.
- A write that was sent before expiry can still finish after it, but only if no other agent has taken the claim. No backend here prevents that, because the remote compares the claim's value and can't read its expiry time.
- A worker whose supervisor died can keep working after expiry. Rule 3 stops it from using `claim.py publish` after a takeover, but nothing stops its other actions, such as merging a pull request.

Treat a claim as exclusive control of the claim and of the branch that `claim.py publish` pushes. It doesn't control a merge by the host, and it doesn't guarantee that an old worker has stopped.

Agents compare expiry with their own clocks, so the clocks must agree to within a small part of the claim's lifetime.

## Supervision

A supervisor starts the worker, renews its claims, and stops it before the claims expire. `claim.py run` does this for a local command. If the supervisor dies, the worker can keep running. Rule 3 then stops it from using `claim.py publish`, but not from merging a pull request.

The `run` tests cover only local commands. A supervisor for hosted agents must show separately that it can stop a worker by a deadline. If it can only ask the worker to stop, report supervision as cooperative.

## Publishing for a ledger backend

A ledger keeps every claim in one branch. Its publisher must update the target branch and the ledger in one atomic push, and that push must require the exact ledger commit that the publisher read when it authorized the change. Workers must not be able to push to the target branch themselves.

## Backend status

A backend is supported only after it passes `tests/conformance.sh` against a real remote with concurrent clients, including its fault tests. Report any other backend as blocked, and name the operations that it can't enforce. Merging through the host isn't a backend. It is the standard route, and the table shows what it doesn't enforce.

| Backend | Claims | Publish | Supervision |
|---|---|---|---|
| `claim.py` over Git | Supported | Enforced for agents that use `claim.py publish`. Direct pushes to the target branch need separate access limits | Enforced for local commands |
| Pull requests merged by the host, the standard route | Same as the tool that holds the claims | Not enforced. The host requires passing checks and an up-to-date branch, but doesn't check claims. Section 6 of `PROTOCOL.md` describes the remaining risk | Same as the tool that holds the claims |
| ChatGPT GitHub connector, by itself | Blocked. Its ref updates picked one winner in every race in a sandbox, but no claim tool uses them | Blocked, because the connector can't update two refs in one step | Blocked until a hard stop is demonstrated |
| `hosted/broker.py`, which runs `claim.py` in a GitHub Actions job | Passes the shared tests against a local remote. Races through the ChatGPT connector gave one winner in a sandbox | Optional. It uses `claim.py publish`, and needs a deploy key where main accepts only pull requests, which hasn't been tested | Blocked until a hard stop is demonstrated |

Agents that can comment on a GitHub issue but can't run git send their requests to the broker. `hosted/README.md` has the setup, the request format and the limits.
