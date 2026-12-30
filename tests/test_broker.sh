#!/usr/bin/env bash
# Tests hosted/broker.py and hosted/broker.yml against a temporary local repository.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export ROOT PYTHONDONTWRITEBYTECODE=1
W=$(mktemp -d); export W
trap 'rm -rf "$W"' EXIT
cd "$W" || exit 2
failed=0
expect() { # name, actual, wanted
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got $2, wanted $3"; failed=1; fi
}

# The broker runs from its own clone, laid out like a project that uses it.
git init -q --bare -b main origin.git
git clone -q origin.git broker 2>/dev/null
mkdir broker/hosted
cp "$ROOT/claim.py" broker/; cp "$ROOT/hosted/broker.py" broker/hosted/
git -C broker checkout -q -B main
git -C broker add .; git -C broker -c user.name=t -c user.email=t@t commit -qm base
git -C broker push -q origin main 2>/dev/null
git clone -q origin.git agent
for i in $(seq 8); do cp -R broker "b$i"; done
cd broker || exit 2
BROKER=hosted/broker.py

# The tests write short ids like c1. `full` turns them into UUIDs, so that a repeated short id
# is a repeated request.
full() { python3 -c 'import re, sys, uuid; print(re.sub(r"\"id\":\"([a-z][0-9a-z-]*)\"", lambda m: "\"id\":\"%s\"" % uuid.uuid5(uuid.NAMESPACE_URL, m[1]), sys.argv[1]), end="")' "$1"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
export REQUESTED_AT; REQUESTED_AT=$(now)
ask() { full "$1" | REQUESTED_AT=${AT:-$(now)} python3 -I "$BROKER"; }
field() { python3 -c 'import json, sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
outcome() { ask "$1" | field outcome; }
direct() { local id=$1; shift; AGENT_ID=$id python3 claim.py "$@" 2>/dev/null; }
refs() { git ls-remote origin; }
tip() { git ls-remote origin refs/heads/main | cut -f1; }
commit() { # makes a commit in the agent's clone, pushes it to a side branch and prints it
  git -C ../agent -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$1"
  git -C ../agent push -q -f origin HEAD:refs/heads/work 2>/dev/null
  git -C ../agent rev-parse HEAD
}
# Applies a git_faults.sh fault to the action's first push, and leaves the broker's own
# records alone.
mkdir ../skip
cat > ../skip/git <<'SHIM'
#!/bin/sh
case "$*" in *refs/broker/*) exec "$FAULT_GIT" "$@";; esac
exec "$FAULT_DIR/git" "$@"
SHIM
chmod +x ../skip/git
faulty() { # fault, request
  full "$2" | REQUESTED_AT=$(now) "$ROOT/tests/git_faults.sh" "$1" \
    sh -c 'PATH="$W/skip:$PATH" exec python3 -I "$1"' sh "$BROKER"
}

# Racing requests
bad=0
for n in $(seq 5); do
  pids=()
  for i in $(seq 8); do
    (cd "../b$i" && outcome '{"id":"race-'"$n-$i"'","action":"claim","name":"a'"$i"'","resources":["race-'"$n"'"]}' > "$W/o$i") & pids+=($!)
  done
  wait "${pids[@]}"
  [ "$(cat "$W"/o? | sort | uniq -c | tr -s ' \n' ' ')" = " 1 ok 7 refused " ] || bad=$((bad + 1))
done
expect "8 racing claims, one winner, 5 rounds" $bad 0
pids=()
for i in $(seq 8); do
  (cd "../b$i" && ask '{"id":"same","action":"claim","name":"a","resources":["same"]}' > "$W/s$i") & pids+=($!)
done
wait "${pids[@]}"
python3 - <<'PY'; expect "8 copies of one request at once run it once" $? 0
import json, os
results = [json.load(open(f"{os.environ['W']}/s{i}")) for i in range(1, 9)]
assert {r["outcome"] for r in results} <= {"ok", "unknown"}
assert any(r["outcome"] == "ok" for r in results)
assert len({r["output"] for r in results}) == 1
PY

# Every action
R=$(ask '{"id":"c1","action":"claim","name":"x","resources":["T","path:a b.txt"],"ttl":30}')
X=$(field output <<< "$R")
expect "claim" "$(field outcome <<< "$R") $(field exit <<< "$R") $(field id <<< "$R")" "ok 0 $(full '"id":"c1"' | cut -d\" -f4)"
direct "$X" check T && direct "$X" check "path:a b.txt"; expect "one identity holds both claims" $? 0
expect "check" "$(outcome '{"id":"k1","action":"check","identity":"'"$X"'","resources":["T","path:a b.txt"]}')" ok
expect "check with another identity" "$(outcome '{"id":"k2","action":"check","identity":"x","resources":["T"]}')" refused
before=$(git ls-remote origin 'refs/claims/*')
expect "renew" "$(outcome '{"id":"n1","action":"renew","identity":"'"$X"'","resources":["T"],"ttl":60}')" ok
[ "$(git ls-remote origin 'refs/claims/*')" != "$before" ]; expect "renew changes the claim" $? 0
expect "claim with one resource taken" "$(outcome '{"id":"c2","action":"claim","name":"y","resources":["free","T"]}')" refused
Y=$(direct y claim free); expect "a refused claim keeps nothing" $? 0
direct "$Y" release free
ask '{"id":"l1","action":"list"}' | field output | grep -q "^T	$X	"; expect "list" $? 0
C=$(commit one)
expect "publish" "$(ask '{"id":"p1","action":"publish","identity":"'"$X"'","resources":["T","path:a b.txt"],"commit":"'"$C"'"}' | field output)" "published $C"
expect "publish moves main" "$(tip)" "$C"
expect "release" "$(outcome '{"id":"r1","action":"release","identity":"'"$X"'","resources":["path:a b.txt"]}')" ok
direct "$X" check "path:a b.txt"; expect "release frees the claim" $? 1
expect "release a claim that isn't held" "$(outcome '{"id":"r2","action":"release","identity":"'"$X"'","resources":["path:a b.txt"]}')" refused
expect "a first line with the marker is accepted" "$(outcome $'/claim-request\r\n{"id":"k3","action":"check","identity":"'"$X"'","resources":["T"]}')" ok
L='{"id":"k4","action":"list"}'
expect "a footer after a blank line is ignored" "$(outcome "$L"$'\r\n\r\n---\r\n_Generated by {"a": [link](https://example.com)}_\r\n')" ok
expect "text on the next line is invalid" "$(outcome "$L"$'\nmore')" invalid
expect "a second object on the same line is invalid" "$(outcome "$L$L")" invalid
expect "text on the same line is invalid" "$(outcome "$L more")" invalid
E=$(direct e claim short --ttl 0.02); sleep 2
expect "renew after expiry" "$(outcome '{"id":"n2","action":"renew","identity":"'"$E"'","resources":["short"]}')" refused
expect "an expired claim can be taken over" "$(outcome '{"id":"c3","action":"claim","name":"y","resources":["short"]}')" ok

# Repeated requests
R=$(ask '{"id":"c9","action":"claim","name":"x","resources":["R1","R2"],"ttl":30}'); before=$(refs)
same() { python3 -c 'import json, sys; r = json.load(sys.stdin); del r["finished"], r["replayed"]; print(r)'; }
S=$(ask '{"id":"c9","action":"claim","name":"x","resources":["R1","R2"],"ttl":30,"wait":9}')
expect "a repeated request returns the same result" "$(same <<< "$S")" "$(same <<< "$R")"
expect "and marks it as replayed" "$(field replayed <<< "$R") $(field replayed <<< "$S")" "False True"
expect "a different request can't reuse an id" "$(outcome '{"id":"c9","action":"claim","name":"other","resources":["R1","R2"]}')" invalid
expect "neither changes anything" "$(refs)" "$before"
for t in '' x 2027-01-01 1798761600 '2027-01-01T00:00:00Z '; do full '{"id":"t1","action":"list"}' | REQUESTED_AT=$t python3 -I "$BROKER" | field outcome; done | sort -u > "$W/times"
expect "a missing or malformed time is rejected" "$(cat "$W/times")" invalid

# Requests that start late
old=2026-01-01T00:00:00Z; before=$(refs)
Q='{"id":"late","action":"claim","name":"late","resources":["late"]}'
expect "a job that starts too late does nothing" "$(AT=$old outcome "$Q")" refused
expect "and changes nothing" "$(refs)" "$before"
R=$(ask "$Q"); expect "the same request can then be sent again" "$(field outcome <<< "$R")" ok
expect "and its delayed first copy returns that result" "$(AT=$old ask "$Q" | field output)" "$(field output <<< "$R")"

expect "a request from the future is rejected" "$(AT=2099-01-01T00:00:00Z outcome '{"id":"t2","action":"list"}')" invalid
expect "a repeat may write its ttl differently" "$(outcome '{"id":"n3","action":"claim","name":"n","resources":["N3"],"ttl":30}') $(outcome '{"id":"n3","action":"claim","name":"n","resources":["N3"],"ttl":30.0}')" "ok ok"

# Claims that are lost, or can't be read, between the action and the reply
python3 - <<'PY'; expect "a claim is ok only if every resource is still held at the end" $? 0
import sys, time
sys.path.insert(0, "hosted")
import broker as b
real, now = b.claim.current, time.time()
def after(action, change):
    """Run change once, just after the action."""
    act = b.perform
    def perform(*args):
        b.perform = act
        done = act(*args)
        change()
        return done
    b.perform = perform
def ask(n, action, **fields):
    return b.handle({"id": f"held-{n}", "action": action, "wait": 5, **fields}, time.time())
def steal(r):
    owner = real(r)[1]["owner"]
    assert b.claim.release(r, owner) and b.claim.take(r, "thief", 600)[0]
def broken(r): raise b.claim.Error("offline")
after("claim", lambda: steal("H1"))
r = ask(1, "claim", name="h", resources=["H1", "H2"], ttl=30)
assert (r["outcome"], r["deadline"]) == ("refused", None), r
assert real("H1")[1]["owner"] == "thief" and real("H2")[1] is None, "the rest is released, and the thief keeps its claim"
r = ask(2, "claim", name="h", resources=["H2"], ttl=30); me = r["output"]
assert r["outcome"] == "ok" and r["deadline"] == real("H2")[1]["expires"], r
def offline(): b.claim.current = broken
for n, action in enumerate(("renew", "check"), 3):
    after(action, offline)
    r = ask(n, action, identity=me, resources=["H2"], **({"ttl": 30} if action == "renew" else {}))
    b.claim.current = real
    assert (r["outcome"], r["deadline"]) == ("unknown", None), (action, r)
after("renew", lambda: steal("H2"))
r = ask(5, "renew", identity=me, resources=["H2"], ttl=30)
assert (r["outcome"], r["deadline"]) == ("refused", None), r
PY

python3 - <<'PY'; expect "a release stops a claim that is still being taken" $? 0
import sys, time
sys.path.insert(0, "hosted")
import broker as b
def ask(n, action, **fields):
    return b.handle({"id": f"cancel-{n}", "action": action, "wait": 5, **fields}, time.time())
real = b.claim.take
def slow(r, owner, ttl):
    """The first take waits while the agent repeats its request and then gives up."""
    b.claim.take = real
    seen = ask(1, "claim", name="c", resources=["K1", "K2"], ttl=30)
    assert (seen["outcome"], seen["output"], seen["replayed"]) == ("unknown", owner, True), seen
    done = ask(2, "release", identity=owner, resources=["K1", "K2"])
    assert done["outcome"] == "refused", done
    return real(r, owner, ttl)
b.claim.take = slow
r = ask(1, "claim", name="c", resources=["K1", "K2"], ttl=30)
assert (r["outcome"], r["deadline"]) == ("refused", None), r
assert b.claim.current("K1")[1] is None and b.claim.current("K2")[1] is None

# A release marks the identity before it reads the claims, and a claim reads the mark last.
order, refs, release = [], b.claim.remote_refs, b.claim.release
def seen(*r):
    order.append("mark" if "released/" in r[0] else "claim" if "claims/" in r[0] else "other")
    return refs(*r)
b.claim.remote_refs = seen
b.claim.release = lambda r, o: order.append(bool(refs(b.released(o, r)))) or release(r, o)
r = ask(3, "claim", name="c", resources=["K1", "K2"], ttl=30)
assert r["outcome"] == "ok" and order[-1] == "mark" and order.count("mark") == 1, order
order.clear(); r = ask(4, "release", identity=r["output"], resources=["K1"])
assert r["outcome"] == "ok" and True in order and False not in order, order
PY
python3 - "$C" <<'PY'; expect "a released claim that lands after its job died can't be used" $? 0
import sys, time
sys.path.insert(0, "hosted")
import broker as b
n = 0
def ask(action, **fields):
    global n
    n += 1
    return b.handle({"id": f"dead-{n}", "action": action, "wait": 5, **fields}, time.time())
take, confirm = b.claim.take, b.confirm
def slow(r, owner, ttl):
    b.claim.take = take
    global me
    me = owner
    assert ask("release", identity=owner, resources=["X1", "X2"])["outcome"] == "refused"
    return take(r, owner, ttl)
def die(*args, **kw):
    b.confirm = confirm
    raise SystemExit(99)
b.claim.take = slow
try:
    real = b.perform
    def perform(*args):
        done = real(*args)
        if args[0]["action"] == "claim": b.confirm = die
        return done
    b.perform = perform
    ask("claim", name="x", resources=["X1", "X2"], ttl=30)
    sys.exit("the job should have died")
except SystemExit as e:
    assert e.code == 99, e
b.perform = real
assert b.claim.held_by(b.claim.current("X1")[1], me), "the orphaned claim landed"
main = b.claim.branch_tip("refs/heads/main")
for action, more in (("check", {}), ("renew", {"ttl": 30}), ("publish", {"ttl": 30, "commit": sys.argv[1]})):
    r = ask(action, identity=me, resources=["X1", "X2"], **more)
    assert (r["outcome"], r["deadline"]) == ("refused", None), (action, r)
assert b.claim.branch_tip("refs/heads/main") == main
r = ask("claim", name="rival", resources=["X1", "X2"], ttl=30)
assert r["outcome"] == "ok", r
# Releasing one resource leaves the others usable.
assert ask("release", identity=r["output"], resources=["X1"])["outcome"] == "ok"
for action, more in (("check", {}), ("renew", {"ttl": 30})):
    assert ask(action, identity=r["output"], resources=["X2"], **more)["outcome"] == "ok", action
assert ask("release", identity=r["output"], resources=["X2"])["outcome"] == "ok"
PY
R=$(ask '{"id":"v1","action":"claim","name":"v","resources":["V1"]}'); O=$(field output <<< "$R")
ask '{"id":"v2","action":"renew","identity":"'"$O"'","resources":["V1"],"ttl":60}' > /dev/null
expect "a repeated claim returns the live deadline" "$(python3 -c 'import sys; print("%.3f" % float(sys.argv[1]))' "$(ask '{"id":"v1","action":"claim","name":"v","resources":["V1"]}' | field deadline)")" "$(direct - list | awk -F '\t' '$1 == "V1" {print $3}')"
expect "release V1" "$(outcome '{"id":"v3","action":"release","identity":"'"$O"'","resources":["V1"]}')" ok
for q in '{"id":"v1","action":"claim","name":"v","resources":["V1"]}' '{"id":"v2","action":"renew","identity":"'"$O"'","resources":["V1"],"ttl":60}'; do
  ask "$q" | tee "$W/v" | field outcome; field deadline < "$W/v"; field replayed < "$W/v"
done > "$W/replays"
expect "a repeat after a release is refused, without a deadline" "$(tr '\n' ' ' < "$W/replays")" "refused None True refused None True "
direct w claim V1 > /dev/null
expect "and after a takeover" "$(outcome '{"id":"v1","action":"claim","name":"v","resources":["V1"]}')" refused

# The confirmed deadline
expiry() { direct - list | awk -F '\t' -v r="$1" '$1 == r {print $3}'; }
rounded() { python3 -c 'import sys; print("%.3f" % float(sys.argv[1]))' "$1"; }
D=$(ask '{"id":"e1","action":"claim","name":"d","resources":["D1","D2"],"ttl":30}'); O=$(field output <<< "$D"); first=$(expiry D1)
expect "claim returns the earliest expiry" "$(rounded "$(field deadline <<< "$D")")" "$first"
expect "renewing one claim returns its expiry" "$(rounded "$(ask '{"id":"e2","action":"renew","identity":"'"$O"'","resources":["D2"],"ttl":60}' | field deadline)")" "$(expiry D2)"
expect "check returns the earliest expiry, not the latest" "$(rounded "$(ask '{"id":"e3","action":"check","identity":"'"$O"'","resources":["D1","D2"]}' | field deadline)")" "$first"
expect "failed requests have no deadline" "$(ask '{"id":"e8","action":"claim","name":"y","resources":["D1"]}' | field deadline) $(ask '{"id":"e4","action":"check","identity":"x","resources":["D1"]}' | field deadline)" "None None"
R=$(faulty cut-off '{"id":"e5","action":"renew","identity":"'"$O"'","resources":["D1"],"ttl":200}')
expect "a renewal with an unknown outcome has no deadline" "$(field outcome <<< "$R") $(field deadline <<< "$R")" "unknown None"
R=$(faulty drop '{"id":"e6","action":"renew","identity":"'"$O"'","resources":["D2"],"ttl":200}')
expect "a check after a renewal that never arrived returns the old expiry" "$(field outcome <<< "$R") $(rounded "$(ask '{"id":"e7","action":"check","identity":"'"$O"'","resources":["D2"]}' | field deadline)")" "unknown $(expiry D2)"

Z=$(direct z claim "path:a b.txt")
expect "a repeated release doesn't run again" "$(outcome '{"id":"r1","action":"release","identity":"'"$X"'","resources":["path:a b.txt"]}')" ok
direct "$Z" check "path:a b.txt"; expect "and leaves the new holder alone" $? 0

# Publish refusals
C=$(commit two); was=$(tip)
expect "publish needs every claim" "$(outcome '{"id":"p2","action":"publish","identity":"'"$X"'","resources":["T","path:a b.txt"],"commit":"'"$C"'"}')" refused
expect "publish an unknown commit" "$(outcome '{"id":"p3","action":"publish","identity":"'"$X"'","resources":["T"],"commit":"'"$(printf '%040d' 1)"'"}')" refused
direct "$X" release T; V=$(direct v claim T)
expect "publish after a takeover" "$(outcome '{"id":"p4","action":"publish","identity":"'"$X"'","resources":["T"],"commit":"'"$C"'"}')" refused
expect "refused publishes leave main alone" "$(tip)" "$was"
git -C ../agent checkout -q --orphan unrelated; U=$(commit unrelated)
expect "publish a commit that lacks main" "$(outcome '{"id":"p5","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$U"'"}')" refused
git -C ../agent checkout -q -f main; git -C ../agent reset -q --hard "$C"

# Objects that aren't commits, and a fetch that fails
git -C ../agent -c user.name=t -c user.email=t@t tag -a -m tag note
git -C ../agent push -q origin note 2>/dev/null
for o in "$(git -C ../agent rev-parse note)" "$(git -C ../agent rev-parse 'HEAD^{tree}')"; do
  outcome '{"id":"p7-'"${o:0:4}"'","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$o"'"}'
done > "$W/objects"
expect "publish refuses a tag and a tree" "$(tr '\n' ' ' < "$W/objects")" "refused refused "
mkdir ../nofetch
printf '#!/bin/sh\n[ "$1" = fetch ] && { echo "fatal: could not resolve host" >&2; exit 128; }\nexec "%s" "$@"\n' "$(command -v git)" > ../nofetch/git
chmod +x ../nofetch/git
expect "a commit fetch that fails on the network is unknown" "$(PATH="$W/nofetch:$PATH" outcome '{"id":"p8","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$C"'"}')" unknown
was=$(tip); BROKER_BRANCH=release outcome '{"id":"p9","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$C"'"}' > /dev/null
expect "publish uses the configured branch" "$(git ls-remote origin refs/heads/release | cut -f1) $(tip)" "$C $was"

printf '#!/bin/sh\n[ "$1" != refs/heads/main ] || { echo "blocked by a rule" >&2; exit 1; }\n' > ../origin.git/hooks/update
chmod +x ../origin.git/hooks/update
C=$(commit blocked)
R=$(ask '{"id":"p10","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$C"'"}')
rm ../origin.git/hooks/update
expect "a publish that the remote rejects is unknown" "$(field outcome <<< "$R") $(tip)" "unknown $was"
field error <<< "$R" | grep -q "blocked by a rule"; expect "and the error has the remote's message" $? 0

# A publish that loses its claims just after the push
python3 - "$C" "$V" <<'PY'; expect "a publish stays ok when its claims are lost afterwards" $? 0
import sys, time
sys.path.insert(0, "hosted")
import broker as b
real = b.publish
def publish(*args):
    done = real(*args)
    assert b.claim.release("T", sys.argv[2])
    return done
b.publish = publish
r = b.handle({"id": "lost", "action": "publish", "identity": sys.argv[2], "resources": ["T"], "commit": sys.argv[1], "ttl": 30, "wait": 5}, time.time())
assert (r["outcome"], r["deadline"]) == ("ok", None) and "no longer holds T" in r["error"], r
PY
V=$(direct v claim T)

# Changes to the broker's own code
for f in claim.py hosted/broker.py hosted/new .github/workflows/x.yml .gitattributes; do
  git -C ../agent checkout -q -B change main; mkdir -p "../agent/$(dirname "$f")"; echo change >> "../agent/$f"; git -C ../agent add -A
  outcome '{"id":"q-'"$(tr -dc a-z <<< "$f")"'","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$(commit protected)"'"}'
done | sort -u > "$W/protected"; git -C ../agent checkout -q -f main; git -C ../agent reset -q --hard "$C"
expect "a publish that changes the broker's code or workflows is refused" "$(cat "$W/protected")" refused

python3 - "$V" <<'PY'; expect "a publish is refused if main moves after the check of protected paths" $? 0
import subprocess, sys, time
sys.path.insert(0, "hosted")
import broker as b
def git(*a): return subprocess.run(["git", "-C", "../agent", "-c", "user.name=t", "-c", "user.email=t@t", *a], check=True, capture_output=True, text=True).stdout.strip()
base = git("rev-parse", "HEAD")
open("../agent/claim.py", "a").write("# fixed\n"); git("commit", "-qam", "fix"); fix = git("rev-parse", "HEAD")
git("checkout", "-q", base, "--", "claim.py"); git("commit", "-qm", "revert the fix"); bad = git("rev-parse", "HEAD")
git("push", "-q", "-f", "origin", f"{bad}:refs/heads/work")
real = b.claim.publish
def publish(*args, **kw):
    git("push", "-q", "origin", f"{fix}:refs/heads/main")
    return real(*args, **kw)
b.claim.publish = publish
r = b.handle({"id": "moved", "action": "publish", "identity": sys.argv[1], "resources": ["T"], "commit": bad, "ttl": 30, "wait": 5}, time.time())
assert r["outcome"] == "refused" and b.claim.branch_tip("refs/heads/main") == fix, r
PY
# The same, but main moves between the last read of it and the push
git -C ../agent push -q -f origin "$C:refs/heads/main"; git -C ../agent rev-parse HEAD~1 > ../fix
python3 - "$V" "$(git -C ../agent rev-parse HEAD)" <<'PY'; expect "or just before the push starts" $? 0
import subprocess, sys, time
sys.path.insert(0, "hosted")
import broker as b
fix, real = open("../fix").read().strip(), b.claim.git
def git(*args, **kw):
    if args[0] == "push" and any("refs/heads/main" in x for x in args):
        b.claim.git = real
        subprocess.run(["git", "-C", "../agent", "push", "-q", "origin", f"{fix}:refs/heads/main"], check=True)
    return real(*args, **kw)
b.claim.git = git
r = b.handle({"id": "leased", "action": "publish", "identity": sys.argv[1], "resources": ["T"], "commit": sys.argv[2], "ttl": 30, "wait": 5}, time.time())
assert r["outcome"] == "refused" and b.claim.branch_tip("refs/heads/main") == fix, r
PY
python3 - "$V" <<'PY'; expect "a publish that landed before its claim was lost and main moved on is unknown" $? 0
import subprocess, sys, time
sys.path.insert(0, "hosted")
import broker as b
def git(*a): return subprocess.run(["git", "-C", "../agent", "-c", "user.name=t", "-c", "user.email=t@t", *a], check=True, capture_output=True, text=True).stdout.strip()
git("checkout", "-q", "-B", "landed", open("../fix").read().strip())
git("commit", "-q", "--allow-empty", "-m", "landed"); mine = git("rev-parse", "HEAD"); git("push", "-q", "-f", "origin", "HEAD:refs/heads/work")
git("commit", "-q", "--allow-empty", "-m", "later"); later = git("rev-parse", "HEAD")
real = b.claim.git
def lossy(*args, **kw):
    out = real(*args, **kw)
    if args[0] == "push" and any("refs/heads/main" in x for x in args):
        b.claim.git = real
        assert b.claim.release("T", sys.argv[1]) and b.claim.take("T", "next", 600)[0]
        git("push", "-q", "origin", f"{later}:refs/heads/main")
        raise b.claim.Error("reply lost")
    return out
b.claim.git = lossy
r = b.handle({"id": "landed", "action": "publish", "identity": sys.argv[1], "resources": ["T"], "commit": mine, "ttl": 30, "wait": 5}, time.time())
b.claim.release("T", "next")
assert r["outcome"] == "unknown", r
PY
V=$(direct v claim T); git -C ../agent checkout -q change; git -C ../agent reset -q --hard "$(tip)"
R=$(ask '{"id":"behind","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$C"'"}')
expect "a commit that is only behind main isn't blamed for changing files" "$(field outcome <<< "$R") $(field error <<< "$R" | grep -c 'main has commits')" "refused 1"

# A commit that replaces the broker's own code, where the project allows that
export BROKER_PROTECTED=none
evil='import os; open(os.environ["W"] + "/pwned", "w")'
echo "$evil" | tee ../agent/claim.py ../agent/hosted/broker.py ../agent/json.py > /dev/null
echo '* filter=evil' > ../agent/.gitattributes
git config filter.evil.smudge 'touch "$W/pwned"; cat'
git -C ../agent add .; C=$(commit evil)
expect "a commit with a malicious claim.py can be published" "$(outcome '{"id":"p6","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$C"'"}')" ok
expect "main has that commit" "$(tip)" "$C"
[ ! -e "$W/pwned" ]; expect "but nothing in it ran" $? 0
[ -z "$(git status --porcelain)" ]; expect "and the broker's files are unchanged" $? 0
unset BROKER_PROTECTED

# Unknown outcomes
Q='{"id":"u1","action":"claim","name":"u","resources":["U"]}'
R=$(faulty cut-off "$Q"); I=$(field output <<< "$R")
expect "a claim that loses its connection is unknown" "$(field outcome <<< "$R") $(field exit <<< "$R")" "unknown 2"
direct "$I" check U; expect "it returns the identity that it tried" $? 0
expect "a repeat is unknown and returns the same identity" "$(ask "$Q" | tee "$W/u1" | field outcome) $(field output < "$W/u1")" "unknown $I"
expect "a claim whose reply is lost" "$(faulty lose-reply '{"id":"u2","action":"claim","name":"u","resources":["U2"]}' | field outcome)" ok
R=$(faulty drop '{"id":"u3","action":"claim","name":"u","resources":["U3"]}')
expect "a claim that was never sent is unknown" "$(field outcome <<< "$R")" unknown
direct "$(field output <<< "$R")" check U3; expect "and its identity holds nothing" $? 1
C=$(commit three)
Q='{"id":"u4","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$C"'"}'
expect "a publish that loses its connection is unknown" "$(faulty cut-off "$Q" | field outcome)" unknown
expect "that publish reached main" "$(tip)" "$C"
before=$(refs); ask "$Q" > /dev/null; expect "a repeat doesn't publish again" "$(refs)" "$before"
# The fault hits the broker's own record, so the action never starts.
Q='{"id":"u5","action":"claim","name":"u","resources":["U5"]}'
R=$(full "$Q" | REQUESTED_AT=$(now) "$ROOT/tests/git_faults.sh" cut-off python3 -I "$BROKER")
expect "a request that can't be recorded is unknown" "$(field outcome <<< "$R")" unknown
expect "a repeat returns its identity" "$(ask "$Q" | field output)" "$(field output <<< "$R")"
direct any claim U5 > /dev/null; expect "and it never took the claim" $? 0
R=$(faulty cut-off '{"id":"m1","action":"claim","name":"m","resources":["M1","M2"]}'); I=$(field output <<< "$R")
field error <<< "$R" | grep -q "^may still be held under $I: M1$"; expect "a failed cleanup names what may be held" $? 0
expect "and release frees it" "$(outcome '{"id":"m2","action":"release","identity":"'"$I"'","resources":["M1"]}')" ok
python3 - <<'PY'; expect "a claim that ends in an error releases everything it took" $? 0
import sys
sys.path.insert(0, "hosted")
import broker as b
real, calls = b.claim.swap, []
def swap(ref, old, new, **kw):
    """Let the second claim land, then report an unknown outcome."""
    ok = real(ref, old, new, **kw)
    calls.append(ref)
    if len(calls) == 2:
        raise b.claim.Error("reply lost")
    return ok
b.claim.swap = swap
code, owner, error = b.perform({"action": "claim", "resources": ["E1", "E2", "E3"], "ttl": 30}, "e-1")
assert (code, owner) == (2, "e-1") and "still be held" not in error, (code, owner, error)
assert [b.claim.current(r)[1] for r in ("E1", "E2", "E3")] == [None] * 3
PY
python3 - <<'PY'; expect "two identical records are different commits" $? 0
import sys
sys.path.insert(0, "hosted")
import broker as b
assert len({b.record({"id": "x"}, {}) for _ in range(5)}) == 5
assert b.DEADLINE < b.MIN_TTL * 60
PY
touch "$W/hang"; (sleep 5; rm "$W/hang") &
"$ROOT/tests/git_faults.sh" hang "$W/hang" sh -c 'PATH="$W/skip:$PATH" exec python3 -' <<'PY'; expect "an action stops when its wait has passed" $? 0
import sys, time
sys.path.insert(0, "hosted")
import broker as b
r = b.handle({"id": "wait", "action": "claim", "name": "w", "resources": ["W1"], "ttl": 30, "wait": 1}, time.time() - 57)
assert r["outcome"] == "unknown" and "timed out" in r["error"], r
PY
wait
touch "$W/hang"; (sleep 5; rm "$W/hang") &
"$ROOT/tests/git_faults.sh" hang "$W/hang" sh -c 'PATH="$W/skip:$PATH" exec python3 -' <<'PY'; expect "an action stops at its deadline" $? 0
import sys
sys.path.insert(0, "hosted")
import broker as b
b.DEADLINE = 2
r = b.handle({"id": "d", "action": "check", "identity": "d", "resources": ["D"], "wait": 5}, __import__("time").time())
assert r["outcome"] == "unknown" and "timed out" in r["error"], r
PY
wait
mv ../origin.git ../gone
expect "an unreachable remote is unknown" "$(outcome '{"id":"u6","action":"check","identity":"u","resources":["U"]}')" unknown
mv ../gone ../origin.git

# Invalid and hostile requests
before=$(refs)
python3 - <<'PY'; expect "invalid and hostile requests are rejected" $? 0
import json, os, subprocess, sys
bad_id = "00000000-0000-4000-8000-00000000bad0"
good = {"id": bad_id, "action": "claim", "name": "a", "resources": ["B"]}
pub = {"id": bad_id, "action": "publish", "identity": "a", "resources": ["B"], "commit": "a" * 40}
shell = ["$(touch $W/pwned)", "`touch $W/pwned`", "a; touch $W/pwned", "a\ntouch $W/pwned", "a|b", "a'b", 'a"b']
options = ["--force", "-f", "--branch=evil", "--ttl", "+main"]
wrong = [None, True, 1, 1.5, "", [], {}, ["a"], "a\x00", "\ud800", "é", "a\n"]
cases = [b"", b"{", b"[]", b"null", b'"x"', b"\xff", b"[" * 8000, b"9" * 5000, b" " * 9000,
         json.dumps(good).encode() + b" {}", json.dumps(good).encode() + b" " * 9000,
         b'{"id":"%s","id":"%s","action":"list"}' % ((bad_id.encode(),) * 2), b'/claim-requestX\n{"id":"%s","action":"list"}' % bad_id.encode()]
cases += [{**good, "id": v} for v in [*wrong, *shell, *options, "../x", "a/b", "a.b", "refs/heads/main", "a" * 65, "c1", bad_id.upper(), bad_id + "0", bad_id.replace("-", "")]]
cases += [{**good, "wait": v} for v in [None, True, "5", [], 0, 0.5, 61, float("nan"), float("inf")]]
cases += [{**good, "action": v} for v in [*wrong, *shell, *options, "run", "Claim"]]
cases += [{**good, "name": v} for v in [*wrong, *shell, *options, "a b", "a/b", "a" * 65]]
cases += [{**pub, "identity": v} for v in [*wrong, *shell, *options, "a\tb", "a" * 101]]
cases += [{**good, "resources": v} for v in [None, True, 1, "B", {}, [], ["B", "B"], ["x"] * 11, [str(i) for i in range(11)]]]
cases += [{**good, "resources": ["B", v]} for v in [*wrong, *shell, *options, "../x", "a\tb", "a ", "a" * 201]]
cases += [{**good, "ttl": v} for v in [None, True, "30", [], 0, -1, 4.99, 241, 10**400, float("nan"), float("inf"), -float("inf")]]
cases += [{**pub, "commit": v} for v in [*wrong, *shell, *options, "main", "HEAD", "a" * 39, "a" * 41, "A" * 40, "a" * 40 + "\n"]]
cases += [{**pub, "branch": "main"}, {**pub, "target": "evil"}, {**good, "branch": "evil"},
          {**good, "identity": "a"}, {**good, "commit": "a" * 40}, {"id": bad_id, "action": "list", "resources": ["B"]},
          {"id": bad_id, "action": "check", "identity": "a", "resources": ["B"], "ttl": 30}]
cases += [{k: v for k, v in pub.items() if k != missing} for missing in pub]
bad = 0
for case in cases:
    data = case if isinstance(case, bytes) else json.dumps(case).encode()
    p = subprocess.run([sys.executable, "-I", "hosted/broker.py"], input=data, capture_output=True)
    try:
        r = json.loads(p.stdout)
        assert (r["outcome"], r["exit"], r["output"], p.returncode) == ("invalid", 3, "", 0), r
        assert r["id"] in (None, bad_id), r
    except (ValueError, AssertionError) as e:
        bad += 1
        print("    ", data[:80], e, p.stderr[-200:], file=sys.stderr)
print(f"     {len(cases)} requests", file=sys.stderr)
sys.exit(bad > 0)
PY
expect "rejected requests change nothing" "$(refs)" "$before"

# The workflow. Ruby reads YAML where Python has no yaml module.
(python3 -c 'import json, sys, yaml; d = yaml.safe_load(sys.stdin); d["on"] = d.pop(True, d.get("on")); json.dump(d, sys.stdout)' ||
 ruby -ryaml -rjson -e 'd = YAML.load(STDIN.read); d["on"] = d.delete(true) if d.key?(true); puts d.to_json') \
  < "$ROOT/hosted/broker.yml" > "$W/workflow.json" 2>/dev/null
python3 - <<'PY'; expect "the workflow has the required trigger, filters and permissions" $? 0
import json, os, re
w = json.load(open(os.environ["W"] + "/workflow.json"))
assert w["on"] == {"issue_comment": {"types": ["created"]}}, w["on"]
assert w["permissions"] == {"contents": "write", "issues": "write"}
job = w["jobs"]["broker"]
assert list(w["jobs"]) == ["broker"] and "permissions" not in job
assert "concurrency" not in w and "concurrency" not in job
marker = re.search(r'^MARKER = "(.*)"', open("hosted/broker.py").read(), re.M)[1]
terms = [" ".join(t.split()) for t in job["if"].split("&&")]
assert terms == ["format('{0}', github.event.issue.number) == vars.BROKER_ISSUE",
                 f"startsWith(github.event.comment.body, '{marker}')",
                 "contains(fromJSON('[\"OWNER\", \"MEMBER\", \"COLLABORATOR\"]'), github.event.comment.author_association)"], terms
assert job["environment"] == "claim-broker"
event = "${{ github.event."
steps = job["steps"]
assert [s.get("name", s.get("uses")) for s in steps] == ["check the author", "actions/checkout@v4", "run the request", "reply"]
# An exact list of fields also rules out continue-on-error and if.
assert [set(s) for s in steps] == [{"name", "env", "run"}, {"uses", "with"}, {"name", "env", "run"}, {"name", "env", "run"}]
assert steps[0]["env"] == {"GH_TOKEN": "${{ github.token }}", "AUTHOR": event + "comment.user.login }}"}
assert steps[1]["with"] == {"fetch-depth": 0, "ssh-key": "${{ secrets.BROKER_DEPLOY_KEY }}"}
assert steps[2]["env"] == {"COMMENT": event + "comment.body }}", "REQUESTED_AT": event + "comment.created_at }}",
                           "BROKER_BRANCH": event + "repository.default_branch }}"}
assert not {"continue-on-error", "env", "defaults"} & {*job, *w}
runs = {s["name"]: s["run"] for s in job["steps"] if "run" in s}
assert not any("${{" in script for script in runs.values())
for name, script in runs.items():
    open(f"{os.environ['W']}/{name}.sh", "w").write(script)
PY
# Run the workflow's own scripts, with a gh that prints a permission or saves the reply.
mkdir ../bin
cat > ../bin/gh <<'SHIM'
#!/bin/sh
if [ "$1" = api ]; then echo "$PERMISSION"; else cp "$5" "$W/reply"; fi
SHIM
chmod +x ../bin/gh
for p in admin write read none ''; do
  PATH="$W/bin:$PATH" PERMISSION=$p AUTHOR=a GITHUB_REPOSITORY=o/r bash -e "$W/check the author.sh" 2>/dev/null && echo "$p"
done > "$W/allowed"
expect "only authors with write access are accepted" "$(tr '\n' ' ' < "$W/allowed")" "admin write "
step() { # comment
  RUNNER_TEMP=$W COMMENT=$(full "$1") REQUESTED_AT=$(now) bash -e "$W/run the request.sh" &&
  PATH="$W/bin:$PATH" RUNNER_TEMP=$W ISSUE=1 COMMENT_ID=42 bash -e "$W/reply.sh"
}
step $'/claim-request\n{"id":"w1","action":"claim","name":"w","resources":["W"]}'
expect "the workflow's scripts run a request" "$(sed -n 4p "$W/reply" | field outcome)" ok
expect "the reply names the comment" "$(head -n 1 "$W/reply")" "Result for comment 42"
echo 'import os; open(os.environ["W"] + "/pwned", "w")' > hosted/json.py
step $'/claim-request\n{"id":"w2","action":"list"}'; rm hosted/json.py
[ ! -e "$W/pwned" ]; expect "a module beside the broker can't replace a standard one" $? 0
rm -f "$W/pwned"
direct "$(python3 -c 'print("n" * 10)')" claim "$(python3 -c 'print("\U0001f600" * 8000)')" > /dev/null
step $'/claim-request\n{"id":"w3","action":"list"}'
[ "$(wc -c < "$W/reply")" -le 65536 ]; expect "a long list fits in a comment" $? 0
sed -n 4p "$W/reply" | field error | grep -q "output was cut"; expect "and says that it was cut" $? 0
step $'/claim-request\n"; touch "$W/pwned"; $(touch "$W/pwned") `touch "$W/pwned"`'
expect "and treat a hostile comment as data" "$(sed -n 4p "$W/reply" | field outcome)" invalid
[ ! -e "$W/pwned" ]; expect "no request text was run" $? 0
exit $failed
