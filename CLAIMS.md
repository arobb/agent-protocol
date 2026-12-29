# Claim rules

A claim gives one agent the exclusive right to work on a task or file for a limited time. These rules apply to every claim backend. A backend stores the claims, and `claim.py`, which stores them as Git refs, is the only backend that currently passes.

## Operations

| Operation | Succeeds only when | Result |
|---|---|---|
| acquire | The resource has no live claim | A new identity that no earlier claim used |
| renew | The identity's claim is live | The same claim with a later expiry |
| check | The identity's claim is live | No change |
| release | The identity owns the current claim | The resource is free |
| list | The backend can be reached | Every claim, with its owner and expiry |
| publish | Every claim that the identity needs is live, and the new commit contains the current target branch | The target branch and the claims change together, or neither changes |

## Rules

1. When agents race for a resource, the backend gives the claim to exactly one of them.
2. Renewing never acquires. A lost or expired claim needs a new acquisition.
3. An old identity can't renew, release or publish after another agent takes the claim. The backend must enforce this in the write itself, because a separate check leaves a gap.
4. An agent that needs several resources starts work only when it holds all of them, and releases the ones it took if any is refused.
5. An operation reports success, refusal or an unknown outcome. After an unknown outcome, the agent reads the state again and looks for its own identity before it does anything else.
6. When a backend can't confirm a claim, work stops before the claim expires. No agent falls back to a local or advisory lock.

## What expiry means

Expiry lets other agents take a claim over. A write that was sent before expiry can still finish after it, but only if no other agent has taken the claim. Agents compare expiry with their own clocks, so the clocks must agree to within a small part of the claim's lifetime.

## Supervision

A supervisor starts the worker, renews its claims, and stops it before the claims expire. `claim.py run` does this for a local command. If the supervisor dies, the worker can keep running, so rule 3 has to stop it from publishing.

A supervisor for hosted agents must show that it can stop a worker by a deadline. If it can only ask the worker to stop, report supervision as cooperative.

## Backend status

A backend is supported only after it passes `tests/conformance.sh` against a real remote with concurrent clients. Report any other backend as blocked, and name the operations that it can't enforce.

| Backend | Claims | Publish | Supervision |
|---|---|---|---|
| `claim.py` over Git | Supported | Enforced for agents that use `claim.py publish`. Direct pushes to the target branch need separate access limits | Enforced for local commands |
| ChatGPT GitHub connector | Blocked until tested against a real repository | Blocked, because the connector can't update two refs in one step | Blocked until a hard stop is demonstrated |
