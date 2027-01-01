#!/usr/bin/env bash
# Tests loop.py with claim.py, a fake do-task and fake ready checks, against a temporary local repository.
# What should be stopped sleeps for 100 seconds, and tests wait for files instead of guessing times.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export CLAIM="$ROOT/claim.py" LOOP="$ROOT/loop.py" PYTHONDONTWRITEBYTECODE=1
unset CLAIM_REMOTE CLAIM_PREFIX AGENT_ID
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
W=$(mktemp -d "${TMPDIR:-/tmp}/loop.XXXXXX") || exit 2; export W
trap 'cat "$W"/pid-* 2>/dev/null | xargs kill -9 2>/dev/null; rm -rf "${W:?}"' EXIT
cd "$W" || exit 2
git init -q --bare -b main origin.git; git clone -q origin.git project 2>/dev/null; cd project || exit 2
failed=0
expect() { # name, actual, wanted
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got $2, wanted $3"; sed 's/^/     /' "$W/out" "$W/err"; failed=1; fi
}
clean() { rm -f "$W"/pid-* "$W/late" "$W/working" "$W/held" "$W/finished"; : > "$W/runs"; }
# loop <options> runs loop.py on an empty list of runs, and leaves its exit code in rc
loop() { clean; python3 "$LOOP" "$@" > "$W/out" 2> "$W/err"; rc=$?; }
ended() { # name, exit code, tasks that ran, last line
  expect "$1" "$rc [$(paste -s -d ' ' "$W/runs")] $(tail -n 1 "$W/out")" "$2 [$3] stopped: $4"
}
claims() { git -C "$W/origin.git" for-each-ref refs/claims/; }
as() { local id=$1; shift; AGENT_ID=$id python3 "$CLAIM" "$@" 2>/dev/null; }
wait_for() { local i; for ((i = 0; i < 600; i++)); do [ -s "$1" ] && return; sleep 0.1; done; echo "FAIL no $1"; failed=1; }
gone() { # pid file. An exited process can stay visible for a moment until its parent collects it.
  local i pid; pid=$(cat "$1"); [ -n "$pid" ] || return
  for ((i = 0; i < 100; i++)); do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.1; done; return 1
}
cat > do-task <<'EOF'
#!/bin/sh
echo "$*" >> "$W/runs"
case $1 in
  fail*) exit "${1#fail-}" ;;
  hang) echo $$ > "$W/pid-task"; python3 "$CLAIM" list | cut -f1 | sort | paste -s -d ' ' - > "$W/held"
    touch "$W/late"; echo x > "$W/working"; sleep 100; touch "$W/finished" ;;
  clean) rm -rf "${W:?}"/private/tmp*; exit 1 ;;
  names) python3 "$CLAIM" list | LC_ALL=C cut -f1 | LC_ALL=C sort > "$W/held" ;;
  signals) while :; do echo y; done 2>/dev/null | head -n 1
    [ -z "$(sh -c 'kill -XFSZ $$; echo ignored')" ] ;;
esac
EOF
chmod +x do-task
# jump runs loop.py with a clock that jumps an hour once $W/late exists. The time limit then
# passes at a known point, however slow the machine is. GRACE replaces the grace period.
cat > "$W/jump" <<'EOF'
import os, sys, time
real = time.monotonic
time.monotonic = lambda: real() + 3600 * os.path.exists(os.environ["W"] + "/late")
sys.path.insert(0, os.path.dirname(os.environ["LOOP"]))
import loop
loop.GRACE = float(os.environ.get("GRACE", loop.GRACE))
sys.exit(loop.main())
EOF
late() { clean; python3 "$W/jump" --runs 1 "$@" > "$W/out" 2> "$W/err"; rc=$?; }
left='n=$(($(wc -l < "$W/runs"))); '     # n is the number of runs so far

# Reasons to stop
loop --ready 'exit 3'; ended "nothing is ready" 0 "" "nothing is ready"
loop --ready 'exit 4'; ended "only a person's items are left" 4 "" "only items waiting for a person are left"
loop --ready "$left"'[ $n -lt 2 ] || exit 3; echo T-$n; echo U'
ended "the first task runs each time until nothing is ready" 0 "T-0 T-1" "nothing is ready"
expect "and each run has one line" "$(grep -c '^T-[01]: exit code 0 after' "$W/out")" 2
loop --ready "$left"'echo T-$n' --runs 2; ended "the limit on runs" 3 "T-0 T-1" "the limit on runs was reached"
loop --ready "$left"'[ $n -lt 2 ] || exit 3; echo T-$n' --runs 2
ended "finishing the work at the limit counts as finished" 0 "T-0 T-1" "nothing is ready"
loop --ready 'echo T'; ended "no progress" 7 "T T T" "3 runs in a row left the ready check's output unchanged"
loop --ready "$left"'echo T-$((n / 3))' --runs 4
ended "progress on every third run is enough" 3 "T-0 T-0 T-0 T-1" "the limit on runs was reached"
for code in 1 2 9; do
  loop --ready "echo fail-$code"; ended "do-task isn't retried after exit code $code" 5 "fail-$code" "fail-$code failed"
done
expect "no claims are left" "$(claims)" ""
loop --ready 'echo signals' --runs 1 --minutes 1    # with SIGPIPE ignored, do-task never ends
ended "do-task gets the default SIGPIPE and SIGXFSZ" 3 "signals" "the limit on runs was reached"
for code in 1 2 127; do
  loop --ready "echo T; exit $code"; ended "ready exit code $code is an error" 2 "" "error: the ready check failed with exit code $code"
done
loop --ready 'exec sleep 100' --minutes 0.01; ended "so is a ready check that hangs" 2 "" "error: the ready check timed out"
for bad in "--runs 0" "--minutes 0" "--minutes inf" "--minutes nan"; do
  # shellcheck disable=SC2086
  loop --ready 'echo T' $bad; expect "$bad is refused" "$rc $(cat "$W/runs")" "2 "
done
loop; expect "a ready command is required" $rc 2

# What the ready check prints
for bad in '' '\n' 'T\n\n' '-T\n' '--ttl\n' '--\n' 'T path:a\n' 'T\ta\n' 'T\t--\n' 'T\t--ttl=1\n' 'T\tpath:\n' 'T\tpath:-a\n' \
  'T\t\n' 'T/../U\n' 'T;id\n' 'T\r\n' 'T\tpath:a\r\n' 'T\tpath:\033a\n' 'T\tpath:a\177\n' 'T\tpath:a\302\205b\n' '\377\n' 'T\tpath:\377\n' 'T\n-U\n'; do
  export bad; loop --ready 'printf -- "$bad"'
  expect "malformed output is an error: $bad" "$rc $(cat "$W/runs") $(grep -cE '^stopped: error: .*(malformed line|UTF-8)' "$W/out")" "2  1"
done

# A narrow space, a zero-width joiner and a line separator
names='path:Shot\342\200\257PM.png path:\360\237\221\251\342\200\215\360\237\222\273 path:a\342\200\250b'
export names; loop --ready 'printf "names"; for n in $names; do printf "\t$n"; done; echo' --runs 1
ended "a file name can contain any character except control characters" 3 "names" "the limit on runs was reached"
# shellcheck disable=SC2059,SC2086
expect "and is claimed unchanged" "$(cat "$W/held")" "$( (echo names; for n in $names; do printf "$n\n"; done) | LC_ALL=C sort)"

# Claims. $(touch pwned) shows that no shell reads a path.
X=$(as x claim T); Y=$(as y claim path:b)
loop --ready 'printf "T\nU\tpath:a\tpath:b\nV\tpath:c\n"' --runs 1
ended "a refused task or path moves on to the next task" 3 "V" "the limit on runs was reached"
expect "and says so" "$(grep -c '^[TU]: claims refused' "$W/out")" 2
loop --ready 'printf "T\nU\tpath:b\n"'; ended "every task is refused" 8 "" "the claims for every ready task were refused"
as "$X" release T; as "$Y" release path:b
mv "$W/origin.git" "$W/away"; loop --ready 'printf "T\nU\n"'; mv "$W/away" "$W/origin.git"
ended "an error while claiming isn't a refusal" 2 "" "error: T stopped before do-task started"
mkdir "$W/private"
TMPDIR="$W/private" loop --ready 'printf "clean\nU\n"'
ended "a do-task that deletes the loop's temporary folder and fails isn't refused" 5 "clean" "clean failed"
printf '#!/bin/sh\nrm -rf "${W:?}"/private/tmp*\n' > .git/hooks/pre-push; chmod +x .git/hooks/pre-push
TMPDIR="$W/private" loop --ready 'printf "T\nU\n"'; rm .git/hooks/pre-push
ended "if the folder goes before do-task starts, that is an error" 2 "" "error: T stopped before do-task started"
mkdir "$W/nogit"; ln -s "$(command -v sh)" "$W/nogit/sh"; python=$(python3 -c 'import sys; print(sys.executable)')
clean; PATH="$W/nogit" "$python" "$LOOP" --ready 'printf "T\nU\n"' > "$W/out" 2> "$W/err"; rc=$?
ended "neither is a missing git" 2 "" "error: T stopped before do-task started"
ref=refs/claims/$(python3 -c 'import hashlib; print(hashlib.sha256(b"T").hexdigest()[:20])')
git push -q origin "$(git -c user.name=t -c user.email=t@t commit-tree -m 'not JSON' "$(git mktree </dev/null)"):$ref"
loop --ready 'printf "T\nU\n"'; ended "neither is a claim that can't be read" 2 "" "error: T stopped before do-task started"
git push -q origin ":$ref"
mv do-task "$W/do-task"; loop --ready 'printf "T\nU\n"'; mv "$W/do-task" do-task
ended "neither is a missing do-task" 5 "" "T failed"

# Stopping. The claims last 30 minutes, so only a release can free them.
stopped() { # name
  expect "$1: do-task held every claim" "$(cat "$W/held")" 'hang path:a $(touch pwned) b path:c'
  expect "$1: the claims are released" "$(claims)" ""
  gone "$W/pid-task" && [ ! -e "$W/finished" ]; expect "$1: do-task was stopped before it finished" $? 0
  claims | awk '{print "delete " $3}' | git -C "$W/origin.git" update-ref --stdin
}
hang='printf "hang\tpath:a \$(touch pwned) b\tpath:c\n"'
late --ready "$hang"; ended "a run that hangs" 6 "hang" "hang reached the time limit"; stopped "time limit"
[ ! -e pwned ]; expect "no shell reads a path" $? 0
for sig in TERM INT HUP; do
  clean; python3 "$LOOP" --ready "$hang" --runs 1 > "$W/out" 2> "$W/err" & pid=$!
  wait_for "$W/working"; kill -$sig $pid; kill -$sig $pid 2>/dev/null; wait $pid; rc=$?
  ended "SIG$sig, sent twice" $((128 + $(kill -l $sig))) "hang" "signal $(kill -l $sig)"; stopped "SIG$sig"
done
clean; python3 "$LOOP" --ready 'echo $$ > "$W/pid-ready"; sleep 100; touch "$W/finished"' > "$W/out" 2> "$W/err" & pid=$!
wait_for "$W/pid-ready"; kill $pid; wait $pid; rc=$?; ended "a signal during the ready check" 143 "" "signal 15"
gone "$W/pid-ready" && [ ! -e "$W/finished" ]; expect "stops the ready check before it finishes" $? 0
loop --ready 'sleep 100 & echo $! > "$W/pid-ready"; exit 3'; gone "$W/pid-ready"; expect "a process that the ready check leaves is stopped" $? 0
GRACE=1 late --ready 'trap "" TERM; echo $$ > "$W/pid-ready"; touch "$W/late"; for i in $(seq 100); do sleep 1; done'
ended "a command that ignores SIGTERM" 2 "" "error: the ready check timed out"
gone "$W/pid-ready"; expect "is killed after the grace period" $? 0
exit $failed
