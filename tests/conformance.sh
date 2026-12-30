#!/usr/bin/env bash
# Tests a claim backend against the rules in CLAIMS.md, using only its command line.
#
#   tests/conformance.sh <remote> [claim command]
#
# The tests push to BRANCH (default main), so use a disposable repository or branch.
# The claim command defaults to claim.py. TTL sets the short lifetime in seconds
# (default 3), and a slow remote needs a longer one.
#
# FAULTS is a command that runs a claim command with a fault, like git_faults.sh. A
# backend that doesn't use git needs its own. Without it, the fault tests fail.
# Set SUPERVISOR=no for a backend that has no run command, and PUBLISH=no for one that has no
# publish command. A pass then doesn't cover the part that was skipped.
if [ -z "$1" ]; then sed -n '2,15s/^# \{0,1\}//p' "$0"; exit 2; fi
ROOT=$(cd "$(dirname "$0")/.." && pwd)
REMOTE=$1
export CLAIM_CMD=${2:-"python3 $ROOT/claim.py"} PYTHONDONTWRITEBYTECODE=1
FAULTS=${FAULTS-$ROOT/tests/git_faults.sh}
SUPERVISOR=${SUPERVISOR:-yes}; PUBLISH=${PUBLISH:-yes}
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

if [ "$PUBLISH" = yes ]; then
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
else
  echo "SKIP the publish tests, because PUBLISH is $PUBLISH"
fi
as "$Y" release "$A"

if [ "$SUPERVISOR" = yes ]; then
as run run "$A" "$B" --ttl "$short" -- sh -c "sleep $((TTL * 2)); $CLAIM_CMD check \"\$A\" && exit 7"
expect "run renews past expiry and returns the exit code" $? 7
Y=$(as y claim "$A"); expect "run releases at exit" $? 0
as "$Y" release "$A"
Y=$(as y claim "$B")
as run run "$A" "$B" -- touch "$W/started"; expect "run is refused if any claim is taken" $? 1
[ ! -e "$W/started" ]; expect "a refused run never starts its command" $? 0
Z=$(as z claim "$A"); expect "a refused run keeps nothing" $? 0
as "$Z" release "$A"; as "$Y" release "$B"
else
  echo "SKIP the run tests, because SUPERVISOR is $SUPERVISOR"
fi

# Faults. `with` runs a claim command with one fault.
with() { local name=$1; shift; AGENT_ID=$name $FAULTS "$@" 2>/dev/null; }
one_of() { case " $2 " in *" $1 "*) echo yes;; *) echo "$1";; esac; }
if [ -z "$FAULTS" ]; then echo "FAIL fault tests: no FAULTS command"; exit 1; fi
[ "$PUBLISH" != yes ] || { git fetch -q origin; git reset -q --hard "origin/$BRANCH"; }

X=$(with x lose-reply $CLAIM_CMD claim "$A"); expect "acquire succeeds when only the reply is lost" $? 0
as "$X" check "$A"; expect "and the identity is live" $? 0
with "$X" lose-reply $CLAIM_CMD renew "$A"; expect "renew succeeds when only the reply is lost" $? 0
if [ "$PUBLISH" = yes ]; then
commit "reply $id"
with "$X" lose-reply $CLAIM_CMD publish --branch "$BRANCH" "$A" >/dev/null; expect "publish succeeds when only the reply is lost" $? 0
[ "$(tip)" = "$(git rev-parse HEAD)" ]; expect "and main has the commit" $? 0
with "$X" drop $CLAIM_CMD publish --branch "$BRANCH" "$A" >/dev/null; expect "publishing the same commit again is a separate operation" $? 2
commit "drop $id"; was=$(tip)
with "$X" drop $CLAIM_CMD publish --branch "$BRANCH" "$A" >/dev/null; expect "a dropped publish is an unknown outcome" $? 2
[ "$(tip)" = "$was" ]; expect "and main does not change" $? 0
fi
as "$X" release "$A"
with x drop $CLAIM_CMD claim "$A" >/dev/null; expect "a dropped acquire is an unknown outcome" $? 2
X=$(as x claim "$A"); expect "and the resource is still free" $? 0
with "$X" drop $CLAIM_CMD renew "$A"; expect "a dropped renew is an unknown outcome" $? 2

as "$X" release "$A"
X=$(with x cut-off $CLAIM_CMD claim "$A"); expect "acquire reports an unknown outcome when it can't read the result" $? 2
as "$X" check "$A"; expect "and prints the identity that it tried" $? 0

printf '#!/bin/sh\nsleep %s\n' "$((TTL + 1))" > "$W/wait"; chmod +x "$W/wait"
with x before "$W/wait" $CLAIM_CMD claim "$B" --ttl "$short" >/dev/null
expect "acquire doesn't report success after its own expiry" "$(one_of $? "1 2")" yes
both="renew accepts"
[ "$PUBLISH" != yes ] || { commit "short $id"; both="renew and publish accept"; }
expiry() { as x list | awk -F '\t' -v a="$A" '$1 == a {print $3}'; }
was=$(expiry)
as "$X" renew "$A" --ttl "$short" &&
  { [ "$PUBLISH" != yes ] || as "$X" publish --branch "$BRANCH" "$A" --ttl "$short" >/dev/null; }
expect "$both a shorter ttl" $? 0
[ -n "$was" ] && awk -v a="$was" -v b="$(expiry)" 'BEGIN {exit !(b >= a)}'; expect "and never move the expiry earlier" $? 0
as "$X" release "$A"; X=$(as x claim "$A"); git fetch -q origin

# Another agent takes the claim after the backend's own check and before its write
cat > "$W/takeover" <<'S'
#!/bin/sh
AGENT_ID=$OLD $CLAIM_CMD release "$A"
AGENT_ID=new $CLAIM_CMD claim "$A" > "$W/new"
S
cat > "$W/takeover-publish" <<'S'
#!/bin/sh
"$W/takeover"
AGENT_ID=$(cat "$W/new") $CLAIM_CMD publish --branch "$BRANCH" "$A" >/dev/null
S
chmod +x "$W/takeover" "$W/takeover-publish"; export BRANCH
actions="renew release"; [ "$PUBLISH" != yes ] || actions="$actions publish"
for action in $actions; do
  export OLD=$X; was=$(tip)
  case $action in publish) args="--branch $BRANCH";; *) args=;; esac
  with "$X" before "$W/takeover" $CLAIM_CMD $action $args "$A" >/dev/null
  expect "a stale $action is refused by the write itself" "$(one_of $? "1 2")" yes
  as "$(cat "$W/new")" check "$A" && [ "$(tip)" = "$was" ]
  expect "and the new holder and main are unchanged" $? 0
  as "$(cat "$W/new")" release "$A"; X=$(as x claim "$A")
done
if [ "$PUBLISH" = yes ]; then
export OLD=$X
with "$X" before "$W/takeover-publish" $CLAIM_CMD publish --branch "$BRANCH" "$A" >/dev/null
expect "publish doesn't report another agent's push as its own" "$(one_of $? "1 2")" yes
as "$(cat "$W/new")" release "$A"
else
  as "$X" release "$A"
fi

if [ "$SUPERVISOR" != yes ]; then exit $failed; fi

# The backend stops answering while the worker runs and ignores SIGTERM.
cat > "$W/worker" <<'S'
#!/bin/sh
trap "" TERM
while :; do python3 -c 'import time; print(time.time())' >> "$W/beats"; touch "$W/hang"; sleep 0.1; done
S
chmod +x "$W/worker"
with x hang "$W/hang" $CLAIM_CMD run "$A" --ttl "$short" -- "$W/worker" & pid=$!
for i in $(seq 600); do [ -e "$W/hang" ] && break; kill -0 $pid 2>/dev/null || break; sleep 0.1; done
if [ ! -e "$W/hang" ]; then
  echo "FAIL a worker stops before its claim's recorded expiry when renewal hangs: it never started"
  kill $pid 2>/dev/null; wait $pid; exit 1
fi
sleep 0.5; expires=$(expiry)      # read after renewals have stopped, while the claim exists
sleep "$((TTL + 4))"
tail -n 1 "$W/beats" | awk -v e="$expires" '{exit !(e != "" && $1 < e)}'
expect "a worker stops before its claim's recorded expiry when renewal hangs" $? 0
rm -f "$W/hang"; wait $pid
exit $failed
