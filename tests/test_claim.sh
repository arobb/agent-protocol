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
  for i in $(seq 16); do (cd "c$i" && as "a$i" claim "race-$n" >/dev/null; echo $? > "$W/rc$i") & pids+=($!); done
  wait "${pids[@]}"
  [ "$(cat "$W"/rc* | sort | uniq -c | tr -s ' \n' ' ')" = " 1 0 15 1 " ] || bad=$((bad + 1))
done
expect "16 agents, one winner, no errors, 10 rounds" $bad 0

cd c1 || exit 2
# Basics
X=$(as x claim T); expect "claim" $? 0
as "$X" check T; expect "holder passes check" $? 0
as x claim T; expect "the same name can't claim twice" $? 1
as x check T; expect "a name alone doesn't pass check" $? 1
as y check T; expect "other agent fails check" $? 1
as y release T; expect "other agent can't release" $? 1
as "$X" renew T; expect "holder can renew" $? 0
as "$X" release T; expect "release" $? 0
as "$X" renew T; expect "a released claim can't be renewed" $? 1

# Expiry
X=$(as x claim T --ttl 0.03); sleep 2.5
as "$X" check T; expect "expired claim fails check" $? 1
as "$X" renew T; expect "expired claim can't be renewed" $? 1
Y=$(as x claim T); expect "expired claim can be taken over" $? 0
as "$X" renew T; expect "old identity can't renew the new claim" $? 1
as "$X" release T; expect "old identity can't release the new claim" $? 1
as "$Y" release T

# A claim that changes between renewal's read and its write
python3 - <<'PY'; expect "renewal never takes back a lost claim" $? 0
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
real = c.new_claim
def after(change):
    """Run change just before the next renewal writes."""
    def once(*args):
        c.new_claim = real
        change()
        return real(*args)
    c.new_claim = once
def drop(): c.swap(c.ref_for("T"), c.current("T")[0], "")
def cycle(): drop(); c.take("T", "new", 60); c.release("T", "new")
def taken(): drop(); c.take("T", "new", 60)
for change in (drop, cycle, taken):
    assert c.take("T", "old", 60)[0]
    after(change)
    assert not c.renew("T", "old", 60), change.__name__
    claim = c.current("T")[1]
    assert claim is None or claim["owner"] == "new", change.__name__
c.release("T", "new")
c.take("T", "old", 60)
after(lambda: c.renew("T", "old", 60))
assert c.renew("T", "old", 60), "a second renewal by the owner should not lose the claim"
c.release("T", "old")
PY

python3 - <<'PY'; expect "a claim that changes while it is being read is read again" $? 0
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
real = c.remote_refs
assert c.take("T", "a", 60)[0]
def change(then):
    """Change the claim just after the next listing."""
    def refs(pattern):
        c.remote_refs = real
        found = real(pattern)
        then()
        c.git("reflog", "expire", "--expire=now", "--all"); c.git("gc", "-q", "--prune=now")
        return found
    c.remote_refs = refs
change(lambda: os.system("cd ../c3 && python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import claim as c; c.renew(\"T\", \"a\", 90)' " + os.path.dirname(os.environ["CLAIM"])))
assert c.take("T", "b", 60) == (False, "a")
change(lambda: os.system("cd ../c3 && AGENT_ID=a python3 $CLAIM release T"))
assert c.current("T") == ("", None)
PY

python3 - <<'PY'; expect "release succeeds when a renewal lands while it is being sent" $? 0
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
assert c.take("T", "a", 60)[0]
real = c.swap
def swap(*args, **kw):
    c.swap = real
    assert c.renew("T", "a", 90)
    return real(*args, **kw)
c.swap = swap
assert c.release("T", "a") and c.current("T")[1] is None
PY

# Publish
commit() { git -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$1"; }
tip() { git ls-remote origin refs/heads/main | cut -f1; }
commit base; git push -q origin HEAD:refs/heads/main
X=$(as x claim T); B=$(as x claim path:b); commit one
git -c user.name=t -c user.email=t@t tag -a -m t local-tag; git config push.followTags true
as "$X" publish T >/dev/null; expect "holder can publish" $? 0
[ "$(tip)" = "$(git rev-parse HEAD)" ]; expect "publish moves main" $? 0
[ -z "$(git ls-remote --tags origin)" ]; expect "publish sends no local tags" $? 0; git config --unset push.followTags
as "$X" check T; expect "publish keeps the claim" $? 0
commit two; was=$(tip)
as "$X" publish T path:b; expect "publish needs every claim" $? 1
as "$X" release T; Y=$(as y claim T)
as "$X" publish T >/dev/null; expect "old identity can't publish" $? 1
[ "$(tip)" = "$was" ]; expect "a refused publish leaves main alone" $? 0
git -C ../c2 fetch -q; git -C ../c2 checkout -q -B main origin/main
(cd ../c2 && commit other && git push -q origin main 2>/dev/null)
as "$Y" publish T >/dev/null; expect "publish is refused when main has moved" $? 1
git fetch -q; git reset -q --hard origin/main; commit three
as "$Y" publish T >/dev/null; expect "publish works after updating" $? 0
as "$Y" release T; as "$B" release path:b
python3 - <<'PY'; expect "publish is refused if the claim is lost just before the push" $? 0
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
real, before = c.contains, c.remote_refs("refs/heads/main")
c.take("T", "old", 60)
c.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-m", "stale")
def steal(*args):
    c.contains = real
    c.swap(c.ref_for("T"), c.current("T")[0], "")
    c.take("T", "new", 60)
    return real(*args)
c.contains = steal
assert not c.publish(["T"], "old", 60, "main")[0]
assert c.remote_refs("refs/heads/main") == before
c.release("T", "new")
PY

# git's pre-push hook runs after git has checked the claim and before it sends the push,
# so the remote has to reject this one.
K=$(python3 -c 'import hashlib; print("refs/claims/" + hashlib.sha256(b"T").hexdigest()[:20])')
X=$(as x claim T); commit late; was=$(tip)
printf '#!/bin/sh\nrm "$0"\ngit push -q origin ":%s"\nAGENT_ID=y python3 "$CLAIM" claim T > "$W/new"\n' "$K" > .git/hooks/pre-push
chmod +x .git/hooks/pre-push
as "$X" publish T; expect "the remote rejects a claim lost during the push" $? 1
[ ! -e .git/hooks/pre-push ] && [ "$(tip)" = "$was" ]; expect "and main does not change" $? 0
as "$(cat "$W/new")" release T; expect "the new holder keeps its claim" $? 0

# A push that is still waiting when the claim expires
printf '#!/bin/sh\n[ -e "$W/slowpush" ] && sleep 4\nexit 0\n' > .git/hooks/pre-push; chmod +x .git/hooks/pre-push
for action in renew publish; do
  X=$(as x claim T --ttl 0.05); was=$(tip); ref=$(git ls-remote origin "$K")
  touch "$W/slowpush"; as "$X" $action T --ttl 1 >/dev/null; rc=$?; rm "$W/slowpush"
  [ $rc != 0 ] && [ "$(tip)" = "$was" ] && [ "$(git ls-remote origin "$K")" = "$ref" ]
  expect "$action gives up when its claim expires during the push" $? 0
  as "$X" release T
done
touch "$W/slowpush"; as x claim T --ttl 0.03 >/dev/null; expect "claim reports an unknown outcome if it expires during the push" $? 2
rm "$W/slowpush" .git/hooks/pre-push

# Another agent takes the claim and publishes the same commit during the push
X=$(as x claim T); commit same
printf '#!/bin/sh\nrm "$0"\nexport AGENT_ID=%s\npython3 "$CLAIM" release T\nexport AGENT_ID=$(python3 "$CLAIM" claim T)\necho "$AGENT_ID" > "$W/new"\npython3 "$CLAIM" publish T >/dev/null\n' "$X" > .git/hooks/pre-push
chmod +x .git/hooks/pre-push
as "$X" publish T >/dev/null; [ $? != 0 ]; expect "publish doesn't take credit for another agent's push" $? 0
as "$(cat "$W/new")" check T; expect "and the other agent keeps its claim" $? 0
as "$(cat "$W/new")" release T

# Pushes that succeed but report failure, with a renewal landing before the reply is checked
python3 - <<'PY'; expect "claim prints the identity it tried when the outcome is unknown" $? 0
import contextlib, io, os, sys
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
real, os.environ["AGENT_ID"] = c.git, "x"
def cut(*args, **kw):
    """Let the first push land, then fail every git call."""
    if args[0] == "push":
        real(*args, **kw)
        c.git = lost
        raise c.Error("reply lost")
    return real(*args, **kw)
def lost(*args, **kw): raise c.Error("offline")
c.git, sys.argv, out = cut, ["claim.py", "claim", "T"], io.StringIO()
try:
    with contextlib.redirect_stdout(out):
        c.main()
    sys.exit("claim should have failed")
except c.Error:
    c.git = real
owner = out.getvalue().strip()
assert owner and c.held_by(c.current("T")[1], owner), repr(owner)
c.release("T", owner)
PY
python3 - <<'PY'; expect "a lost reply is recognised by claim identity" $? 0
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
real = c.git
def lossy(after=lambda: None):
    """Let the next push land, then report failure."""
    def git(*args, **kw):
        out = real(*args, **kw)
        if args[0] == "push":
            c.git = real
            after()
            raise c.Error("reply lost")
        return out
    c.git = git
def main(): return c.remote_refs("refs/heads/main")["refs/heads/main"]
def commit(): real("-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-m", "lossy")
lossy(); assert c.take("T", "a", 60)[0]
lossy(); assert c.renew("T", "a", 60)
commit(); lossy(); assert c.publish(["T"], "a", 60, "main")[0]
commit(); lossy(lambda: c.renew("T", "a", 60)); assert c.publish(["T"], "a", 60, "main")[0]
def drop(*args, **kw):
    """Fail the next push without sending it."""
    if args[0] == "push":
        c.git = real
        raise c.Error("push dropped")
    return real(*args, **kw)
c.git = drop
try:
    ok = c.publish(["T"], "a", 60, "main")[0]
except c.Error:
    ok = None
assert ok is None, "publishing the same commit again is a separate operation"
def stolen(): c.release("T", "a"); c.take("T", "b", 60)
commit(); lossy(stolen)
try:
    ok = c.publish(["T"], "a", 60, "main")[0]
except c.Error:
    ok = None
assert ok is None, "the push landed, but the claim is gone, so the outcome is unknown"
c.release("T", "b")
PY
python3 - <<'PY'; expect "publish tries again when a renewal gets in first, and gives up after three" $? 0
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
c.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-m", "busy")
real, main, head = c.contains, c.remote_refs("refs/heads/main"), c.git("rev-parse", "HEAD")
assert c.take("T", "a", 60)[0]
def busy(times):
    """Renew the claim between the next publish's read and its push, this many times."""
    left = [times]
    def contains(*args):
        if left[0]:
            left[0] -= 1
            assert c.renew("T", "a", 60)
        return real(*args)
    c.contains = contains
busy(3)
assert not c.publish(["T"], "a", 60, "main")[0]
assert c.remote_refs("refs/heads/main") == main and c.held_by(c.current("T")[1], "a")
busy(2)
assert c.publish(["T"], "a", 60, "main") == (True, head)
assert c.remote_refs("refs/heads/main") == {"refs/heads/main": head}
c.release("T", "a")
PY
# With a 3-second claim, a slow machine can't always renew in time, and renewals can take all
# of publish's tries. run first renews after 3.75 seconds, close to when publish starts.
# The last check comes after the expiry that publish set, so run has to have renewed since.
python3 "$CLAIM" run T --ttl 0.25 -- sh -c 'sleep 3.5; python3 "$CLAIM" publish T --ttl 0.25 >/dev/null && sleep 16 && python3 "$CLAIM" check T' 2> "$W/err"
rc=$?; expect "a command under run can publish while run renews" $rc 0
[ $rc = 0 ] || cat "$W/err"

# A shorter ttl never moves the expiry earlier
expiry() { as x list | awk -F '\t' '$1 == "T" {print $3}'; }
X=$(as x claim T --ttl 1); was=$(expiry); commit shorter
as "$X" renew T --ttl 0.03; expect "renew accepts a shorter ttl" $? 0
[ "$(expiry)" = "$was" ]; expect "and keeps the later expiry" $? 0
as "$X" publish T --ttl 0.03 >/dev/null; expect "publish accepts a shorter ttl" $? 0
[ "$(expiry)" = "$was" ]; expect "and keeps the later expiry too" $? 0
as "$X" release T

# run
# A slow machine needs several seconds for one renewal, so the claim lasts longer than that.
c run T path:b --ttl 0.25 -- sh -c 'sleep 20; python3 "$CLAIM" check T && python3 "$CLAIM" check path:b && exit 7'
expect "run renews past expiry and returns the exit code" $? 7
Y=$(as y claim T); expect "run releases at exit" $? 0
as "$Y" release T
Y=$(as y claim path:b)
c run T path:b -- true; expect "run is refused if any claim is taken" $? 1
Z=$(as z claim T); expect "a refused run keeps nothing" $? 0
as "$Z" release T; as "$Y" release path:b

# What run tells its command. The names are compared as bytes.
cat > ../resources <<'PY'
import json, os, sys
raw = os.environb.get(b"CLAIM_RESOURCES", b"[]")
try:
    names = [n.encode() for n in json.loads(raw)]
except ValueError:
    names = None
sys.exit(0 if raw.isascii() and names == [os.fsencode(a) for a in sys.argv[1:]] else 1)
PY
odd=$(printf 'path:caf\303\251 \360\237\222\273 "b"\\c')
c run T path:b "$odd" T -- python3 ../resources T path:b "$odd"
expect "run passes every requested resource once, in order" $? 0
LC_ALL=C c run T "$odd" -- python3 ../resources T "$odd"; expect "and the same names in the C locale" $? 0
c run T path:z path:a -- python3 ../resources T path:z path:a; expect "unsorted names keep their order" $? 0
CLAIM_RESOURCES='["path:stale"]' c run T -- python3 ../resources T; expect "run replaces an inherited CLAIM_RESOURCES" $? 0
c run T path:b -- sh -c 'python3 "$CLAIM" run U -- python3 ../resources U'
expect "a nested run passes only its own resources" $? 0
c run T path:b -- sh -c 'python3 "$CLAIM" run U -- true && python3 ../resources T path:b'
expect "and the outer command keeps its list" $? 0
c run T path:b -- sh -c 'git push -q origin ":$1" && ! python3 "$CLAIM" check path:b && python3 ../resources T path:b' sh \
  "refs/claims/$(python3 -c 'import hashlib; print(hashlib.sha256(b"path:b").hexdigest()[:20])')"
expect "the list still has a claim that was lost" $? 0

# Delete a held claim, then let another agent take it
c run T --ttl 0.1 -- sh -c 'sleep 15; touch "$W/survived"' & pid=$!
sleep 1.5
ref=refs/claims/$(python3 -c 'import hashlib; print(hashlib.sha256(b"T").hexdigest()[:20])')
git push -q origin ":$ref" 2>/dev/null
H=$(as thief claim T)
wait $pid; expect "run stops when its claim is lost" $? 1
[ ! -e "$W/survived" ]; expect "the command was stopped too" $? 0
as "$H" check T; expect "the new holder is untouched" $? 0
as "$H" release T

# Crashes
python3 "$CLAIM" run T --ttl 0.05 -- sleep 20 2>/dev/null & pid=$!
sleep 1.5; kill -9 $pid; wait $pid 2>/dev/null
as x claim T; expect "claim survives a crash until it expires" $? 1
sleep 3.5
X=$(as x claim T); expect "then it can be claimed" $? 0
as "$X" release T
python3 "$CLAIM" run T -- sh -c 'sleep 4; touch "$W/orphan"' 2>/dev/null & pid=$!
sleep 1.5; kill $pid; wait $pid 2>/dev/null
X=$(as x claim T); expect "a normal kill releases the claim" $? 0
sleep 4; [ ! -e "$W/orphan" ]; expect "and stops the command" $? 0
as "$X" release T

# Outages
mv ../origin.git ../gone
as x claim T >/dev/null; expect "an unreachable remote is an error, not a refusal" $? 2
mv ../gone ../origin.git

# A git call that hangs, and a command that ignores SIGTERM
mkdir ../slow
printf '#!/bin/sh\n[ -e "$W/hang" ] && sleep 60\nexec "%s" "$@"\n' "$(command -v git)" > ../slow/git
chmod +x ../slow/git
# `now` and the claim's expiry are both in seconds, with fractions.
now='import time; print(time.time())'
(PATH="$W/slow:$PATH"; c run T --ttl 0.15 -- sh -c 'trap "" TERM; touch "$W/hang"; while :; do python3 -c "$1" > "$W/beat" && mv "$W/beat" "$W/alive"; sleep 0.1; done' sh "$now") & pid=$!
sleep 11
python3 - <<'PY'; expect "a stalled renewal stops the command before the claim's recorded expiry" $? 0
import os, sys, time
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
last, expires = float(open(os.environ["W"] + "/alive").read()), c.current("T")[1]["expires"]
print(f"     the command stopped {expires - last:.1f} seconds before expiry", file=sys.stderr)
sys.exit(not last < expires < time.time())
PY
rm "$W/hang"; wait $pid

# A supervisor that dies leaves its command running
commit orphan; was=$(tip)
python3 "$CLAIM" run T --ttl 0.05 -- sh -c 'sleep 6; python3 "$CLAIM" publish T; echo $? > "$W/orphan-rc"' >/dev/null 2>&1 & pid=$!
sleep 1.5; kill -9 $pid; wait $pid 2>/dev/null; sleep 3
Y=$(as y claim T); sleep 4
[ "$(cat "$W/orphan-rc")" = 1 ] && [ "$(tip)" = "$was" ]; expect "an orphaned command can't publish after a takeover" $? 0
as "$Y" release T

c run T --ttl 0.08 -- sh -c 'mv "$W/origin.git" "$W/gone"; sleep 30'
expect "run stops before its claim expires in an outage" $? 1
mv ../gone ../origin.git

# Unexpected exceptions. Exit code 1 would mean that the claim was refused.
python=$(python3 -c 'import sys; print(sys.executable)'); mkdir ../nogit
X=$(PATH="$W/nogit" AGENT_ID=x "$python" "$CLAIM" claim E 2>/dev/null); expect "a missing git is an error" $? 2
[ -n "$X" ]; expect "and claim prints the identity it tried" $? 0
PATH="$W/nogit" "$python" "$CLAIM" run E -- /usr/bin/touch "$W/ran" 2> "$W/err"; expect "it is an error for run too" $? 2
grep -q '^error: ' "$W/err" && ! grep -q Traceback "$W/err" && [ ! -e "$W/ran" ]; expect "which prints it and doesn't start the command" $? 0
c run E -- ./missing; expect "a missing command is an error" $? 2
X=$(as x claim E); expect "and its claim is released" $? 0
as "$X" release E
broken=$(git -c user.name=t -c user.email=t@t commit-tree -m 'not JSON' "$(git mktree </dev/null)"); export broken
ref=refs/claims/$(python3 -c 'import hashlib; print(hashlib.sha256(b"E").hexdigest()[:20])'); export ref
c run E path:b --ttl 0.25 -- sh -c 'git push -q --force origin "$broken:$ref"; sleep 30; touch "$W/continued"'
expect "a claim that can't be read during a run is an error" $? 2
[ ! -e "$W/continued" ]; expect "and stops the command" $? 0
X=$(as x claim path:b); expect "and the other claim is released" $? 0
as "$X" release path:b
c run E -- true; expect "run can't take a claim that it can't read" $? 2
git push -q origin ":$ref"

CLAIM_PREFIX=refs/heads/claims/ as x claim T >/dev/null; expect "claims can live under refs/heads" $? 0
exit $failed
