#!/usr/bin/env bash
# Tests .github/version.py with a stand-in for gh, against temporary local repositories.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export VERSION="$ROOT/.github/version.py" PYTHONDONTWRITEBYTECODE=1
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main
W=$(mktemp -d "${TMPDIR:-/tmp}/version.XXXXXX"); export W
trap 'rm -rf "${W:?}"' EXIT
failed=0
expect() { # name, actual, wanted
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got $2, wanted $3"; sed 's/^/     /' "$W/out"; failed=1; fi
}
# version <command> leaves its exit code in rc
version() { rc=0; python3 "$VERSION" "$@" > "$W/out" 2>&1 || rc=$?; }
commit() { # subject, then the kind of change if it declares one
  git add .; git -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$1" -m "${2:+Change: $2
}Co-Authored-By: t <t@t>"
}
merged() { # name. Merges the branch topic into main, and names the merge so that a test can return to it
  git checkout -q main
  git -c user.name=t -c user.email=t@t merge -q --no-ff -m "Merge $1" topic
  git push -q origin main; git update-ref "refs/commits/$1" HEAD
}
merge() { # name, then the kind of change in each commit of its pull request
  local n=$1 k; shift
  git checkout -q -B topic main; for k in "$@"; do commit "work on $n" "$k"; done; merged "$n"
}
at() { git checkout -q "refs/commits/$1"; }
tags() { # each tag on the remote with the name of its commit
  local sha ref
  git ls-remote origin 'refs/tags/*' | while read -r sha ref; do
    echo "${ref#refs/tags/}=$(git for-each-ref --points-at "$sha" --format='%(refname:lstrip=2)' refs/commits/)"
  done | paste -s -d ' ' -
}
start() { # a new remote, with history from before the numbering
  cd "$W"; rm -rf origin.git work releases; mkdir releases
  git init -q --bare -b main origin.git; git init -q -b main work; cd work
  git remote add origin ../origin.git; commit base; merge old feature; merge older ""
  mkdir .github; touch .github/version.py    # the next commit adds it, and the numbering starts there
}
options() { cat "$W/releases/$1"; }

mkdir "$W/bin"
cat > "$W/bin/gh" <<'SH'
#!/bin/sh
# Keeps each release as a file that holds the options it was created with.
set -eu
[ "$1" = release ]; action=$2 tag=$3; shift 3
case $action in
  view) [ -e "$W/releases/$tag" ] ;;
  create) [ ! -e "$W/gh-fails" ]; [ ! -e "$W/releases/$tag" ]
    git ls-remote --exit-code origin "refs/tags/$tag" > /dev/null; echo "$*" > "$W/releases/$tag" ;;
  *) exit 1 ;;
esac
SH
# While $W/before-push exists, git runs it once after the fetch and before the push.
cat > "$W/bin/git" <<'SH'
#!/bin/sh
if [ "$1" = push ] && [ -e "$W/before-push" ]; then
  mv "$W/before-push" "$W/once"; "$W/once"; "$REAL_GIT" "$@"; rc=$?
  [ ! -e "$W/lose-reply" ] || exit 1
  exit $rc
fi
exec "$REAL_GIT" "$@"
SH
chmod +x "$W/bin/gh" "$W/bin/git"
REAL_GIT=$(command -v git); export REAL_GIT PATH="$W/bin:$PATH"
before_push() { printf '#!/bin/sh\n%s\n' "$1" > "$W/before-push"; chmod +x "$W/before-push"; }
notes="--verify-tag --generate-notes"
breaking="(breaking) --notes This version has a breaking change. Read the pull requests below before you update."

# What a pull request declares
start
declares() { # name, wanted exit code, kinds
  local n=$1 wanted=$2 k; shift 2
  git checkout -q -B topic main; for k in "$@"; do commit work "$k"; done
  version check "$(git rev-parse HEAD)"; expect "$n" $rc "$wanted"
}
for k in breaking feature fix; do declares "check accepts $k" 0 $k; done
declares "one commit of several is enough" 0 "" fix ""
declares "check refuses a missing kind" 1 "" ""
expect "and says how to fix it" "$(grep -c 'Change: feature\|allow-empty' "$W/out")" 2
declares "check refuses an unknown kind" 1 feature minor
expect "and names it" "$(grep -c "unknown kind of change: 'minor'" "$W/out")" 1
declares "check refuses a kind with other text" 1 "fix, mostly"
git checkout -q -B topic main; commit "$(printf 'work\n\nChange: fix')" ""; version check HEAD
expect "check refuses a kind outside the last paragraph" $rc 1
version check main; expect "check accepts a branch that adds nothing" $rc 0
git checkout -q -B topic main; commit work ""; merge b feature
git checkout -q topic; git checkout -q -B mine 'topic^1'; commit mine ""
git -c user.name=t -c user.email=t@t merge -q -m "Merge main" main; version check HEAD
expect "commits merged in from main don't count" $rc 1
git checkout -q -B temporary main; git -c user.name=t -c user.email=t@t merge -q --no-ff -m "Temporary" -m "Change: fix" mine
version check "$(git rev-parse mine)"; expect "the head counts, not GitHub's temporary merge" $rc 1
git push -q origin main:release; git checkout -q -B topic main; commit work ""; git push -q origin HEAD:main; git fetch -q
version check HEAD release; expect "another base branch is compared with itself" $rc 1
git clone -q --depth 1 "file://$W/origin.git" ../shallow; cd ../shallow; version check HEAD
expect "check needs the full history" "$rc $(grep -c fetch-depth "$W/out")" "1 1"; cd ../work; rm -rf ../shallow

# Numbers
start; merge a feature; version tag
expect "the first version counts from 0.2.0 and leaves older history alone" "$rc $(tags)" "0 v0.3.0=a"
expect "its release has generated notes" "$(options v0.3.0)" "$notes --latest=true"
version tag; expect "a rerun changes nothing" "$rc $(tags) $(ls "$W/releases")" "0 v0.3.0=a v0.3.0"
merge b fix; version tag; expect "a fix raises the third number" "$(git tag --points-at HEAD)" v0.3.1
expect "the notes start at the version before" "$(options v0.3.1)" "$notes --latest=true --notes-start-tag v0.3.0"
merge c feature; version tag; expect "a feature raises the second and resets the third" "$(git tag --points-at HEAD)" v0.4.0
merge d fix; version tag; merge e feature breaking fix; version tag
expect "the largest kind counts, and breaking raises the second number before 1.0" "$(git tag --points-at HEAD)" v0.5.0
expect "the release says that it is breaking" "$(options v0.5.0)" \
  "$notes --latest=true --notes-start-tag v0.4.1 --title v0.5.0 $breaking"
merge f fix feature fix; version tag; expect "a feature is larger than a fix" "$(git tag --points-at HEAD)" v0.6.0
git push -q origin HEAD:refs/tags/v0.6.9; for c in g h; do merge $c fix; version tag; done
expect "numbers are compared as numbers" "$(git tag --points-at HEAD)" v0.6.11
expect "also to find the latest" "$(options v0.6.11)" "$notes --latest=true --notes-start-tag v0.6.10"
git push -q origin HEAD:refs/tags/v9.0.0-rc HEAD:refs/tags/v9.0.00 HEAD:refs/tags/other
merge i fix; version tag; expect "other tags don't count" "$(git tag --points-at HEAD)" v0.6.12
git checkout -q -B mine main; commit mine fix; merge j feature; version tag
git checkout -q -B topic mine; git -c user.name=t -c user.email=t@t merge -q -m "Merge main" main; merged k; version tag
expect "a fix that merged main in is still a fix" "$(git tag --points-at HEAD)" v0.7.1
merge l ""; version tag
expect "a merge without a kind counts as a fix" "$rc $(git tag --points-at HEAD) $(grep -c "^::warning::$(git rev-parse HEAD) " "$W/out")" "0 v0.7.2 1"
merge m minor; version tag; expect "so does one with an unknown kind" "$rc $(git tag --points-at HEAD)" "0 v0.7.3"
git checkout -q main; commit direct feature; git push -q origin main; version tag
expect "a commit without a merge declares its own kind" "$(git tag --points-at HEAD)" v0.8.0

# A person moves to 1.0
start; merge a feature; version tag; merge b fix; version tag
git push -q origin refs/commits/a:refs/tags/v1.0.0; merge c fix; version tag
expect "versions continue from v1.0.0" "$(git tag --points-at HEAD)" v1.0.2
merge d feature; version tag; expect "a feature after 1.0" "$(git tag --points-at HEAD)" v1.1.0
merge e breaking; version tag; expect "breaking raises the first number after 1.0" "$(git tag --points-at HEAD)" v2.0.0
expect "and its release says so" "$(options v2.0.0)" "$notes --latest=true --notes-start-tag v1.1.0 --title v2.0.0 $breaking"
start; merge a feature; version tag; merge b fix; version tag
git push -q origin HEAD:refs/tags/v1.0.0; version tag
expect "a rerun creates the release for v1.0.0" "$(options v1.0.0)" "$notes --latest=true --notes-start-tag v0.3.0"

# Only main
start; merge a feature
for e in "pull_request refs/heads/main" "push refs/heads/topic" "push refs/tags/main" "workflow_dispatch refs/heads/main" " "; do
  GITHUB_EVENT_NAME=${e% *} GITHUB_REF=${e#* } version tag
  expect "no tag for the event '$e'" "$rc $(tags)" "1 "
done
git clone -q --depth 1 "file://$W/origin.git" ../shallow; cd ../shallow; version tag; cd ../work
expect "no tag without the full history" "$rc $(tags)" "1 "; rm -rf ../shallow

# Merges whose job failed, was cancelled or is late
merge b ""; merge c fix; version tag
expect "merges before the first tag count" "$rc $(tags)" "0 v0.3.2=c"
merge d breaking; merge e fix; version tag
expect "untagged merges count" "$rc $(tags)" "0 v0.3.2=c v0.4.1=e"
expect "and the release says that one was breaking" "$(options v0.4.1)" \
  "$notes --latest=true --notes-start-tag v0.3.2 --title v0.4.1 $breaking"
at d; version tag; expect "a late job gets the number before the newer one" "$rc $(tags)" "0 v0.3.2=c v0.4.0=d v0.4.1=e"
expect "but not the latest release" "$(options v0.4.0)" \
  "$notes --latest=false --notes-start-tag v0.3.2 --title v0.4.0 $breaking"
at c; version tag; expect "a rerun for an older commit changes nothing" "$rc $(tags)" "0 v0.3.2=c v0.4.0=d v0.4.1=e"
merge f feature; merge g fix; git push -q origin HEAD:refs/tags/v0.4.2; at f; version tag
expect "an older commit never gets a higher version" "$rc $(tags)" "0 v0.3.2=c v0.4.0=d v0.4.1=e v0.4.2=g"
expect "and the run shows a warning" "$(cat "$W/out")" "::warning::This commit gets no version, because a newer one already has v0.4.2"

# Changes between the fetch and the push
start; merge a feature; merge b fix; at b
before_push '"$REAL_GIT" push -q origin refs/commits/a:refs/tags/v0.3.1'; version tag
expect "a tag that appears is never moved" "$rc $(tags)" "0 v0.3.1=a v0.3.2=b"
start; merge a feature; before_push '"$REAL_GIT" push -q origin refs/commits/a:refs/tags/v0.3.0'; version tag
expect "two runs for one commit create one tag" "$rc $(tags)" "0 v0.3.0=a"
start; merge a feature; before_push 'exit 0'; touch "$W/lose-reply"; version tag; rm "$W/lose-reply"
expect "a lost reply doesn't create a second tag" "$rc $(tags) $(ls "$W/releases")" "0 v0.3.0=a v0.3.0"
start; merge a feature; printf '#!/bin/sh\nexit 1\n' > ../origin.git/hooks/pre-receive; chmod +x ../origin.git/hooks/pre-receive
version tag; expect "a remote that refuses the tag fails the job" "$rc $(tags)" "1 "

# A release that fails after its tag exists
start; merge a feature; touch "$W/gh-fails"; version tag; rm "$W/gh-fails"
expect "a failed release fails the job" "$rc $(tags) $(ls "$W/releases")" "1 v0.3.0=a "
merge b fix; version tag; at a; version tag
expect "a rerun creates only the release" "$rc $(tags) $(ls "$W/releases" | paste -s -d ' ' -)" "0 v0.3.0=a v0.3.1=b v0.3.0 v0.3.1"

# The workflow
Y="$ROOT/.github/workflows/test.yml"
claim=$(sed -n '/^  claim:$/,/^  tag:$/p' "$Y"); job=$(sed -n '/^  tag:$/,$p' "$Y")
expect "the claim job checks the real head, with the full history" "$(grep -cx -e '          fetch-depth: 0 .*' \
  -e '        run: .github/version.py check "$HEAD" "${GITHUB_BASE_REF:-main}"' \
  -e '          HEAD: ${{ github.event.pull_request.head.sha || github.sha }}' <<< "$claim")" 3
expect "the tag job waits for claim and runs only on main" "$(grep -cx -e '    needs: claim' \
  -e "    if: github.event_name == 'push' && github.ref == 'refs/heads/main'" <<< "$job")" 2
expect "only the tag job can write" "$(grep -c 'contents: write' <<< "$job") $(grep -c ': write' "$Y")" "1 1"
expect "GitHub can't cancel a waiting job" "$(grep -c '^ *concurrency:' "$Y" || true)" 0
exit $failed
