# Contributing

Word limit: 500.

Follow `WRITING.md` for all text.

## Declare the kind of change

At least one commit in each pull request ends with one of these trailers, in the same paragraph as any `Co-Authored-By` line. If several do, the largest counts.

| Trailer | Use it when | Next version after 0.3.1 | After 1.3.1 |
|---|---|---|---|
| `Change: breaking` | A project must change its settings, its instructions or its claims to update. Say in the pull request what to change | 0.4.0 | 2.0.0 |
| `Change: feature` | It adds or changes behavior without breaking anything, or docs change what agents or people must do | 0.4.0 | 1.4.0 |
| `Change: fix` | It makes something work as expected, or shouldn't alter behavior, such as tests, CI or wording alone | 0.3.2 | 1.3.2 |

The `claim` job fails if the trailer is missing or unknown. Merge with a merge commit, because squashing can lose trailers.

## Verify the kind of change

The verifier must confirm that the declared kind is true, for example that a `fix` adds no behavior, and fail the change if it isn't. No check catches a wrong kind.

## How a merge gets its version

Git tags are the only record of the version. When the `claim` job passes on main, the `tag` job runs `.github/version.py`, which tags that commit `v<major>.<minor>.<n>` and creates a GitHub release. It never moves or deletes a tag.

- The number counts every merge since the last version (before the first tag, since the merge that added `version.py`, from 0.2.0), including merges whose jobs failed, were cancelled or never ran. Those leave a gap in the numbers. Rerun a failed job to give such a merge its own number, even after newer merges have theirs.
- A rerun keeps the commit's tag, and creates the release if it is missing.
- A merge without a trailer counts as a `fix`, with a warning.
- A commit gets no version, with a warning, if a newer commit already has the same number or a lower one, which happens only after someone creates a tag by hand.

Only a person moves the project to 1.0. Wait until no `tag` job is running, push the tag `v1.0.0` on the newest commit of main, and rerun that commit's `tag` job to create the release. Later versions continue from there.
