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

# Each request gets a new key, as each comment would, unless KEY is set.
new_key() { python3 -c 'import uuid; print(uuid.uuid4().int % 10**18)'; }
ask() { printf '%s' "$1" | REQUEST_KEY=${KEY:-$(new_key)} python3 -I "$BROKER"; }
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
  printf '%s' "$2" | REQUEST_KEY=${KEY:-$(new_key)} "$ROOT/tests/git_faults.sh" "$1" \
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
  (cd "../b$i" && KEY=7 ask '{"id":"same","action":"claim","name":"a","resources":["same"]}' > "$W/s$i") & pids+=($!)
done
wait "${pids[@]}"
python3 - <<'PY'; expect "8 runs of one job at once run it once" $? 0
import json, os
results = [json.load(open(f"{os.environ['W']}/s{i}")) for i in range(1, 9)]
assert {r["outcome"] for r in results} <= {"ok", "unknown"}
assert any(r["outcome"] == "ok" for r in results)
assert len({r["output"] for r in results}) == 1
PY

# Every action
R=$(KEY=100 ask '{"id":"c1","action":"claim","name":"x","resources":["T","path:a b.txt"],"ttl":30}')
X=$(field output <<< "$R")
expect "claim" "$(field outcome <<< "$R") $(field exit <<< "$R") $(field id <<< "$R")" "ok 0 c1"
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
expect "release" "$(KEY=101 outcome '{"id":"r1","action":"release","identity":"'"$X"'","resources":["path:a b.txt"]}')" ok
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

# Runs of the same job, and comments that share an id
before=$(refs)
expect "a repeated run returns the same result, marked as replayed" "$(KEY=100 ask '{"id":"c1","action":"claim","name":"x","resources":["T","path:a b.txt"]}')" "${R/\"replayed\": false/\"replayed\": true}"
expect "a repeated run changes nothing" "$(refs)" "$before"
A='{"id":"dup","action":"claim","name":"twin","resources":["dup"]}'
expect "two comments with the same id are two requests" "$(outcome "$A") $(outcome "$A")" "ok refused"
for k in '' x 1x ../1 -1 '1 ' ٣ 123456789012345678901; do printf '%s' "$A" | REQUEST_KEY=$k python3 -I "$BROKER" | field outcome; done | sort -u > "$W/keys"
expect "a missing or malformed key is rejected" "$(cat "$W/keys")" invalid
Z=$(direct z claim "path:a b.txt")
expect "a repeated release doesn't run again" "$(KEY=101 outcome '{"id":"r1","action":"release","identity":"'"$X"'","resources":["path:a b.txt"]}')" ok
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
  outcome '{"id":"p7","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$o"'"}'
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

# A commit that replaces the broker's own code
evil='import os; open(os.environ["W"] + "/pwned", "w")'
echo "$evil" | tee ../agent/claim.py ../agent/hosted/broker.py ../agent/json.py > /dev/null
echo '* filter=evil' > ../agent/.gitattributes
git config filter.evil.smudge 'touch "$W/pwned"; cat'
git -C ../agent add .; C=$(commit evil)
expect "a commit with a malicious claim.py can be published" "$(outcome '{"id":"p6","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$C"'"}')" ok
expect "main has that commit" "$(tip)" "$C"
[ ! -e "$W/pwned" ]; expect "but nothing in it ran" $? 0
[ -z "$(git status --porcelain)" ]; expect "and the broker's files are unchanged" $? 0

# Unknown outcomes
Q='{"id":"u1","action":"claim","name":"u","resources":["U"]}'
R=$(KEY=201 faulty cut-off "$Q"); I=$(field output <<< "$R")
expect "a claim that loses its connection is unknown" "$(field outcome <<< "$R") $(field exit <<< "$R")" "unknown 2"
direct "$I" check U; expect "it returns the identity that it tried" $? 0
expect "a repeat is unknown and returns the same identity" "$(KEY=201 ask "$Q" | tee "$W/u1" | field outcome) $(field output < "$W/u1")" "unknown $I"
expect "a claim whose reply is lost" "$(faulty lose-reply '{"id":"u2","action":"claim","name":"u","resources":["U2"]}' | field outcome)" ok
R=$(faulty drop '{"id":"u3","action":"claim","name":"u","resources":["U3"]}')
expect "a claim that was never sent is unknown" "$(field outcome <<< "$R")" unknown
direct "$(field output <<< "$R")" check U3; expect "and its identity holds nothing" $? 1
C=$(commit three)
Q='{"id":"u4","action":"publish","identity":"'"$V"'","resources":["T"],"commit":"'"$C"'"}'
expect "a publish that loses its connection is unknown" "$(KEY=204 faulty cut-off "$Q" | field outcome)" unknown
expect "that publish reached main" "$(tip)" "$C"
before=$(refs); KEY=204 ask "$Q" > /dev/null; expect "a repeat doesn't publish again" "$(refs)" "$before"
# The fault hits the broker's own record, so the action never starts.
Q='{"id":"u5","action":"claim","name":"u","resources":["U5"]}'
R=$(printf '%s' "$Q" | REQUEST_KEY=205 "$ROOT/tests/git_faults.sh" cut-off python3 -I "$BROKER")
expect "a request that can't be recorded is unknown" "$(field outcome <<< "$R")" unknown
expect "a repeat returns its identity" "$(KEY=205 ask "$Q" | field output)" "$(field output <<< "$R")"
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
assert len({b.record({"id": "x"}) for _ in range(5)}) == 5
assert b.DEADLINE < b.MIN_TTL * 60
PY
touch "$W/hang"; (sleep 5; rm "$W/hang") &
"$ROOT/tests/git_faults.sh" hang "$W/hang" sh -c 'PATH="$W/skip:$PATH" exec python3 -' <<'PY'; expect "an action stops at its deadline" $? 0
import sys
sys.path.insert(0, "hosted")
import broker as b
b.DEADLINE = 2
r = b.handle({"id": "d", "action": "check", "identity": "d", "resources": ["D"]}, "300")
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
good = {"id": "bad", "action": "claim", "name": "a", "resources": ["B"]}
pub = {"id": "bad", "action": "publish", "identity": "a", "resources": ["B"], "commit": "a" * 40}
shell = ["$(touch $W/pwned)", "`touch $W/pwned`", "a; touch $W/pwned", "a\ntouch $W/pwned", "a|b", "a'b", 'a"b']
options = ["--force", "-f", "--branch=evil", "--ttl", "+main"]
wrong = [None, True, 1, 1.5, "", [], {}, ["a"], "a\x00", "\ud800", "é", "a\n"]
cases = [b"", b"{", b"[]", b"null", b'"x"', b"\xff", b"[" * 8000, b"9" * 5000, b" " * 9000,
         json.dumps(good).encode() + b" {}", json.dumps(good).encode() + b" " * 9000,
         b'{"id":"bad","id":"bad","action":"list"}', b'/claim-requestX\n{"id":"bad","action":"list"}']
cases += [{**good, "id": v} for v in [*wrong, *shell, *options, "../x", "a/b", "a.b", "refs/heads/main", "a" * 65]]
cases += [{**good, "action": v} for v in [*wrong, *shell, *options, "run", "Claim"]]
cases += [{**good, "name": v} for v in [*wrong, *shell, *options, "a b", "a/b", "a" * 65]]
cases += [{**pub, "identity": v} for v in [*wrong, *shell, *options, "a\tb", "a" * 101]]
cases += [{**good, "resources": v} for v in [None, True, 1, "B", {}, [], ["B", "B"], ["x"] * 11, [str(i) for i in range(11)]]]
cases += [{**good, "resources": ["B", v]} for v in [*wrong, *shell, *options, "../x", "a\tb", "a ", "a" * 201]]
cases += [{**good, "ttl": v} for v in [None, True, "30", [], 0, -1, 4.99, 241, 10**400, float("nan"), float("inf"), -float("inf")]]
cases += [{**pub, "commit": v} for v in [*wrong, *shell, *options, "main", "HEAD", "a" * 39, "a" * 41, "A" * 40, "a" * 40 + "\n"]]
cases += [{**pub, "branch": "main"}, {**pub, "target": "evil"}, {**good, "branch": "evil"},
          {**good, "identity": "a"}, {**good, "commit": "a" * 40}, {"id": "bad", "action": "list", "resources": ["B"]},
          {"id": "bad", "action": "check", "identity": "a", "resources": ["B"], "ttl": 30}]
cases += [{k: v for k, v in pub.items() if k != missing} for missing in pub]
bad = 0
for case in cases:
    data = case if isinstance(case, bytes) else json.dumps(case).encode()
    p = subprocess.run([sys.executable, "-I", "hosted/broker.py"], input=data, capture_output=True,
                       env={**os.environ, "REQUEST_KEY": "1"})
    try:
        r = json.loads(p.stdout)
        assert (r["outcome"], r["exit"], r["output"], p.returncode) == ("invalid", 3, "", 0), r
        assert r["id"] in (None, "bad"), r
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
assert steps[2]["env"] == {"COMMENT": event + "comment.body }}", "REQUEST_KEY": event + "comment.id }}",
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
  RUNNER_TEMP=$W COMMENT=$1 REQUEST_KEY=$(new_key) bash -e "$W/run the request.sh" &&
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
