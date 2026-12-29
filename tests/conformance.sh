#!/usr/bin/env bash
# Tests a claim backend against the rules in CLAIMS.md, using only its command line.
#
#   tests/conformance.sh <remote> [claim command]
#
# The tests push to BRANCH (default main), so use a disposable repository or branch.
# The claim command defaults to claim.py. TTL sets the short lifetime in seconds
# (default 3), and a slow remote needs a longer one.
if [ -z "$1" ]; then sed -n '2,9s/^# \{0,1\}//p' "$0"; exit 2; fi
ROOT=$(cd "$(dirname "$0")/.." && pwd)
REMOTE=$1
export CLAIM_CMD=${2:-"python3 $ROOT/claim.py"} PYTHONDONTWRITEBYTECODE=1
TTL=${TTL:-3}; BRANCH=${BRANCH:-main}
short=$(awk "BEGIN {print $TTL / 60}")
id=$(date +%s)-$$; A=task-$id; B=path:$id
W=$(mktemp -d); export W A
trap 'rm -rf "$W"' EXIT
cd "$W" || exit 2
failed=0
as() { local name=$1; shift; AGENT_ID=$name $CLAIM_CMD "$@" 2>/dev/null; }
expect() { # name, actual, wanted
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got $2, wanted $3"; failed=1; fi
}
commit() { git -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$1"; }
tip() { git ls-remote origin "refs/heads/$BRANCH" | cut -f1; }
for i in $(seq 8); do git clone -q "$REMOTE" "c$i" 2>/dev/null || exit 2; done

bad=0
for n in $(seq 5); do
  pids=()
  for i in $(seq 8); do (cd "c$i" && as "a$i" claim "race-$id-$n" > "$W/id$i"; echo $? > "$W/rc$i") & pids+=($!); done
  wait "${pids[@]}"
  [ "$(cat "$W"/rc* | sort | uniq -c | tr -s ' \n' ' ')" = " 1 0 7 1 " ] || bad=$((bad + 1))
  (cd c1 && as "$(cat "$W"/id*)" release "race-$id-$n")
done
expect "8 agents, one winner, no errors, 5 rounds" $bad 0

cd c1 || exit 2
X=$(as x claim "$A"); expect "acquire" $? 0
as "$X" check "$A"; expect "holder passes check" $? 0
as x claim "$A"; expect "the same name can't acquire twice" $? 1
as y check "$A"; expect "another agent fails check" $? 1
as y release "$A"; expect "another agent can't release" $? 1
as "$X" renew "$A"; expect "holder can renew" $? 0
as "$X" list | grep -q "$A"; expect "list shows the claim" $? 0
as "$X" release "$A"; expect "holder can release" $? 0
as "$X" renew "$A"; expect "a released claim can't be renewed" $? 1

X=$(as x claim "$A" --ttl "$short"); sleep "$((TTL + 1))"
as "$X" check "$A"; expect "expired claim fails check" $? 1
as "$X" renew "$A"; expect "expired claim can't be renewed" $? 1
Y=$(as x claim "$A"); expect "expired claim can be taken over" $? 0
[ "$X" != "$Y" ]; expect "a takeover gets a new identity" $? 0
as "$X" renew "$A"; expect "old identity can't renew" $? 1
as "$X" release "$A"; expect "old identity can't release" $? 1

git checkout -q -B work "$(git rev-parse -q --verify origin/$BRANCH)" 2>/dev/null || git checkout -q --orphan work
commit "conformance $id"; was=$(tip)
as "$X" publish --branch "$BRANCH" "$A" >/dev/null; expect "old identity can't publish" $? 1
[ "$(tip)" = "$was" ]; expect "a refused publish leaves main alone" $? 0
as "$Y" publish --branch "$BRANCH" "$A" "$B" >/dev/null; expect "publish needs every claim" $? 1
as "$Y" publish --branch "$BRANCH" "$A" >/dev/null; expect "holder can publish" $? 0
[ "$(tip)" = "$(git rev-parse HEAD)" ]; expect "publish moves main" $? 0
as "$Y" check "$A"; expect "publish keeps the claim" $? 0
git commit -q --amend --allow-empty -m "conformance $id, rewritten" --author="t <t@t>" 2>/dev/null ||
  git -c user.name=t -c user.email=t@t commit -q --amend --allow-empty -m "conformance $id, rewritten"
as "$Y" publish --branch "$BRANCH" "$A" >/dev/null; expect "publish is refused when main has other commits" $? 1
as "$Y" release "$A"

as run run "$A" "$B" --ttl "$short" -- sh -c "sleep $((TTL * 2)); $CLAIM_CMD check \"\$A\" && exit 7"
expect "run renews past expiry and returns the exit code" $? 7
Y=$(as y claim "$A"); expect "run releases at exit" $? 0
as "$Y" release "$A"
Y=$(as y claim "$B")
as run run "$A" "$B" -- touch "$W/started"; expect "run is refused if any claim is taken" $? 1
[ ! -e "$W/started" ]; expect "a refused run never starts its command" $? 0
Z=$(as z claim "$A"); expect "a refused run keeps nothing" $? 0
as "$Z" release "$A"; as "$Y" release "$B"
exit $failed
