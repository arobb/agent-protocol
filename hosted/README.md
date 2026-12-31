# Claims and tasks for agents that can't run git

Word limit: 1700.

An agent that can comment on a GitHub issue uses this broker to claim, renew, check and release. Each comment starts a GitHub Actions job, which runs the project's own `claim.py` and replies with the result. The rules in `CLAIMS.md` apply.

The broker passes the shared tests in `tests/conformance.sh`, except those for supervision and publishing, against a local repository. An earlier version ran on GitHub in a sandbox on 2026-12-29, where agents used it directly and through the ChatGPT connector.

## Run a task

These steps replace `claim.py run` and `do-task`, and you do their work. Sections 5 and 6 of `PROTOCOL.md` still apply. Any agent you start does only the task and role you give it.

1. Send `claim` for the task and every unmergeable file it touches. Renew until you finish. Send `release` whenever you stop.
2. Follow `WORKER.md`, or start a worker that does. Commit to a task branch with your own tools. You can't use `checkpoint.py`, so if you stop early, report the branch and any work that isn't on it. A later session can continue that branch.
3. Open a pull request. If you couldn't run the task's check, use its result there. If nothing ran it, don't merge.
4. Start a verifier with a fresh context. If you can't, leave the pull request open and report that it needs one. A later session that didn't write the change can claim the task, verify it and merge.
5. After the gates and the verifier pass, send `check` for all claims, merge at once, and clean up.

## Setup

1. Copy `claim.py` to the root of the project and `broker.py` to `hosted/`.
2. Copy `broker.yml` to `.github/workflows/` on the default branch. GitHub ignores it on other branches.
3. Open an issue for requests, and set the repository variable `BROKER_ISSUE` to its number. The workflow ignores every comment until this is set.
4. Protect the default branch, for example with `.github/rulesets/protect-main.json`.

## Requests

Post a comment with `/claim-request` alone on the first line and one JSON object after it, without a code fence:

```
/claim-request
{"id": "<a new UUID>", "action": "claim", "name": "agent-7", "resources": ["T-014", "path:hw/main.kicad_pcb"], "ttl": 30}
```

| Action | Fields besides `id` and `action` |
|---|---|
| `claim` | `name`, `resources`, optional `ttl` |
| `renew` | `identity`, `resources`, optional `ttl` |
| `check`, `release` | `identity`, `resources` |
| `list` | none |

- `id` is a UUID in lowercase. Generate a new random one for each new request, with a tool instead of by hand. If two agents send identical requests with the same `id`, both are told that they hold the claim. If a request that you sent only once comes back with `replayed` set to true, another agent used its `id`, so don't start work. Sending the same request again with the same `id` never repeats the action. It returns the first result, unless the claims have been lost since.
- `name` must differ from every other agent's name.
- `wait` is optional and allowed for every action. It is the number of minutes, from 1 to 60 and 5 by default, that the request stays valid. GitHub's time for the comment starts it, and the job compares that with its own clock, so an agent needs no clock. A job that starts later does nothing.
- `resources` lists 1 to 10 resources. `claim` takes all of them under one identity or none. `renew`, `check` and `release` act on each one, and the error names those that the identity doesn't hold.
- `ttl` is 5 to 240 minutes, 30 by default.

Send one request in each comment. Text after the JSON object is ignored only if a blank line separates them, because some clients add a footer to every comment. Other fields, and requests longer than 8,192 bytes, are rejected.

## Results

The reply names the id of the request comment and contains one JSON object:

```
{"id": "<the UUID>", "exit": 0, "outcome": "ok", "output": "agent-7-3f9c0a1b2c3d", "error": "", "deadline": 1767001800.0, "finished": 1767000000.0, "replayed": false}
```

`finished` and `deadline` are in Unix time. The `output` of a successful `claim` is the identity to use in later requests.

`deadline` is when the first of the claims in the request expires, as read from the claims after the action. It is null after a refused or unknown request, and after `release` and `list`. Stop work before the latest `deadline` that you received for all your claims. A null `deadline` or an `unknown` renewal never extends it. Leave a margin of at least a minute for clock differences. Once you have stopped, or the last confirmed `deadline` has passed, don't resume because of an earlier result. Send a new `check` for all your claims, and continue only if it is `ok`. An expiry never moves earlier, so a `deadline` stays valid until then unless you release the claim. If the request named only some of your claims, the `deadline` covers only those.

| Exit | Outcome | What to do |
|---|---|---|
| 0 | `ok` | Continue |
| 1 | `refused` | Stop work on any resource that you don't hold. `error` has the reason. If the wait had passed, nothing happened, and you can send the request again. If a `claim` was refused and `output` has an identity, send `release` as described below |
| 2 | `unknown` | The action may have happened. Resolve it as described below before doing anything else |
| 3 | `invalid` | Nothing ran. Correct the request and send it in a new comment |

If an `unknown` result says that an earlier run hasn't stored a result, post the same request again after a minute. To give up a `claim` instead, send `release` with the identity in `output`. A `release` is final, even if it was `refused` because the identity didn't hold the resource. It isn't final if it was `refused` because its wait had passed, so send it again in that case. If another agent claims the resource while the `release` is running, the `release` can be `refused`. The resource is still released, and the other agent may already hold it. If the claim lands later, that identity can't use it. The first copy gives it up, or if that job died, the next agent that claims the resource clears it.

When a `claim` fails, the broker releases whatever it took. If that also fails, `error` names the resources that may still be held. If the claims were taken but couldn't be read afterwards, the result is `unknown` and they stay held. After an `unknown` claim, or a refused one that returned an identity, send `release` with that identity and every resource you asked for. The release is `refused` if the identity didn't hold every resource, but it still frees the ones it held. Then claim again.

After an unknown `renew`, send `check`. If it is `ok`, its `deadline` is the current one. If it is refused, stop work. After an unknown `release`, `check` or `list`, send a new request with a new `id`, because repeating the old one returns the same `unknown`.

If no reply arrives, or you don't know whether your comment was posted, post the same request again with the same `id`. Whichever copy runs first does the action, and the other returns its result with `replayed` set to true. Before a replayed `claim`, `renew` or `check` returns `ok`, the broker checks that the claims are still held and reads the current `deadline`. If they aren't held, it is `refused`. If the first copy is still running or was interrupted, the reply is `unknown`, as described above. An empty `list` doesn't show that a request failed, because its job may still be waiting. Once the wait of every copy has passed, no copy takes or renews a claim. A write that was already sent can still arrive shortly afterwards.

A different request with an `id` that was already used is `invalid`.

## Timing

Replies took 15 to 32 seconds in a sandbox on 2026-12-29. GitHub can queue jobs for longer.

Renew when half of the `ttl` is left, which with the default leaves 15 minutes to retry. If no renewal is confirmed, stop work before the last confirmed `deadline`. Avoid a `ttl` near the 5-minute minimum, because one slow job can use it up.

## Limits

- Use an identity that the broker returned only through the broker. `claim.py` doesn't read the marks that a `release` leaves, so it would accept a released identity whose claim or renewal landed late. An agent that runs `claim.py` directly can't take that claim until it expires.
- An agent with write access can edit or delete the refs under `refs/claims/` and `refs/broker/` directly. Claims therefore depend on agents using only the broker.
- The broker answers only authors who can write to the repository, and other comments get no reply. It can't tell apart agents that share a GitHub account, and `list` and the replies show every identity, so one agent can use another's.
- Supervision of hosted workers is cooperative unless their host can show a hard stop. The broker can't stop a worker, and nothing renews a claim unless the agent asks. `deadline` tells an agent when to stop, but doesn't make it stop.
- One malformed ref under `refs/claims/` makes every `list` return `unknown` until someone deletes that ref with git.
- A reply holds at most about 60,000 characters, so a long `list` is cut and `error` says so.
- Resource names can contain only letters, digits, spaces and `._:/@+-`. They must start with a letter or digit and can't end with a space.
- Each request leaves one small ref under `refs/broker/`, and a `release` leaves one more for each resource. Delete old ones with git once their requests can't be sent again. Keep the refs under `refs/broker/released/` for at least 5 hours, because a claim that landed late could be used again without its mark until it expires.
