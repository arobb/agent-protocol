#!/usr/bin/env bash
# Tests claim.py against a temporary local repository.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export CLAIM="$ROOT/claim.py" PYTHONDONTWRITEBYTECODE=1
W=$(mktemp -d); export W
trap 'rm -rf "$W"' EXIT
cd "$W" || exit 2
failed=0
c() { python3 "$CLAIM" "$@" 2>/dev/null; }
as() { local id=$1; shift; AGENT_ID=$id python3 "$CLAIM" "$@" 2>/dev/null; }
expect() { # name, actual, wanted
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got $2, wanted $3"; failed=1; fi
}

git init -q --bare origin.git
for i in $(seq 16); do git clone -q origin.git "c$i" 2>/dev/null; done

# Racing agents
bad=0
for n in $(seq 10); do
  pids=()
  for i in $(seq 16); do (cd "c$i" && as "a$i" claim "race-$n"; echo $? > "$W/rc$i") & pids+=($!); done
  wait "${pids[@]}"
  [ "$(cat "$W"/rc* | sort | uniq -c | tr -s ' \n' ' ')" = " 1 0 15 1 " ] || bad=$((bad + 1))
done
expect "16 agents, one winner, no errors, 10 rounds" $bad 0

cd c1 || exit 2
# Basics
as x claim T; expect "claim" $? 0
as x check T; expect "holder passes check" $? 0
as y check T; expect "other agent fails check" $? 1
as y claim T; expect "other agent is refused" $? 1
as y release T; expect "other agent can't release" $? 1
as x claim T; expect "holder can renew" $? 0
as x release T; expect "release" $? 0

# Expiry
as x claim T --ttl 0.03; sleep 2.5
as x check T; expect "expired claim fails check" $? 1
as y claim T; expect "expired claim can be taken over" $? 0
as x release T; expect "old holder can't release the new claim" $? 1
as y release T

# run
c run T path:b --ttl 0.05 -- sh -c 'sleep 7; python3 "$CLAIM" check T && python3 "$CLAIM" check path:b && exit 7'
expect "run renews past expiry and returns the exit code" $? 7
as y claim T; expect "run releases at exit" $? 0
as y release T
as y claim path:b
c run T path:b -- true; expect "run is refused if any claim is taken" $? 1
as z claim T; expect "a refused run keeps nothing" $? 0
as z release T; as y release path:b

# Losing a claim: delete it, then let another agent take it
c run T --ttl 0.1 -- sh -c 'sleep 15; touch "$W/survived"' & pid=$!
sleep 1.5
ref=refs/claims/$(python3 -c 'import hashlib; print(hashlib.sha256(b"T").hexdigest()[:20])')
git push -q origin ":$ref" 2>/dev/null
as thief claim T
wait $pid; expect "run stops when its claim is lost" $? 1
[ ! -e "$W/survived" ]; expect "the command was stopped too" $? 0
as thief check T; expect "the new holder is untouched" $? 0
as thief release T

# Crashes
python3 "$CLAIM" run T --ttl 0.05 -- sleep 20 2>/dev/null & pid=$!
sleep 1.5; kill -9 $pid; wait $pid 2>/dev/null
as x claim T; expect "claim survives a crash until it expires" $? 1
sleep 3.5
as x claim T; expect "then it can be claimed" $? 0
as x release T
python3 "$CLAIM" run T -- sh -c 'sleep 4; touch "$W/orphan"' 2>/dev/null & pid=$!
sleep 1.5; kill $pid; wait $pid 2>/dev/null
as x claim T; expect "a normal kill releases the claim" $? 0
sleep 4; [ ! -e "$W/orphan" ]; expect "and stops the command" $? 0
as x release T

# Outages
mv ../origin.git ../gone
as x claim T; expect "an unreachable remote is an error, not a refusal" $? 2
mv ../gone ../origin.git
c run T --ttl 0.08 -- sh -c 'mv "$W/origin.git" "$W/gone"; sleep 30'
expect "run stops before its claim expires in an outage" $? 1
mv ../gone ../origin.git

CLAIM_PREFIX=refs/heads/claims/ as x claim T; expect "claims can live under refs/heads" $? 0
exit $failed
