#!/usr/bin/env bash
# Tests do-task with claim.py and checkpoint.py, a fake agent and a fake host, against temporary
# local repositories. The groups of tests run at the same time, each in its own folder.
# Arguments select groups. The default is all of them.
# What should be stopped waits for 100 seconds, and tests wait for files instead of guessing times.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export PYTHONDONTWRITEBYTECODE=1 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset CLAIM_REMOTE CLAIM_PREFIX CHECKPOINT_PREFIX AGENT_ID CLAIM_RESOURCES
W=$(mktemp -d "${TMPDIR:-/tmp}/do-task.XXXXXX") && [ -d "$W" ] && W=$(cd "$W" && pwd -P) || exit 2
trap 'cat "$W"/*/pid-* 2>/dev/null | xargs kill -9 2>/dev/null; chmod -RN "$W" 2>/dev/null; chmod -R u+rwx "$W"; rm -rf "${W:?}"' EXIT

# --- The fake agent and host. Each test replaces the files worker, verifier, checks and merge. ---
cat > "$W/agent" <<'A'
#!/usr/bin/env bash
set -eu
role=$1 brief=$3; cd "$2"
task=$(git symbolic-ref --short HEAD); task=${task#task/}; start=$(git rev-parse HEAD)
echo $PPID > "$G/pid-do-task"; echo "$role" >> "$G/log"; cp "$brief" "$G/brief-$role"; pwd > "$G/clone-$role"; env > "$G/env"
status() { printf -- '---\nid: %s\nstatus: %s    # open | blocked | done\ndepends_on: []\n---\nGoal\n' "$task" "$1" > "tasks/$task.md"; }
commit() { git add -A; git commit -q --allow-empty -m "${1:-work}"; }
hand() { git bundle create -q .git/do-task/new HEAD ^main; mv .git/do-task/new .git/do-task/work.bundle; }
finish() { status done; commit; hand; }
pass() { echo "pass $start"; }
fail() { printf 'fail %s\n%s\n' "$start" "$1"; }
. "$G/$role"
A
cat > "$W/host" <<'H'
#!/usr/bin/env bash
set -eu
action=$1 branch=$2 commit=$3
echo $PPID > "$G/pid-do-task"; echo "$action" >> "$G/log"
merge() { # merge <commit> [<expected main>], as a host does
  local main; main=$(git rev-parse main)
  git merge-base --is-ancestor "$main" "$1"
  git update-ref refs/heads/main "$(git commit-tree -m merge -p "$main" -p "$1" "$1^{tree}")" "$main"
}
cd "$G/origin.git"; [ "$(git rev-parse "$branch")" = "$commit" ]
. "$G/$action"
H
chmod +x "$W/agent" "$W/host"

expect() { # name, actual, wanted
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got $2, wanted $3"; awk '{print "     " $0}' "$G/out"; touch "$W/failed"; fi
}
has() { # name, file, text
  if grep -qF -- "$3" "$2"; then echo "ok   $1"; else echo "FAIL $1: no '$3' in"; awk '{print "     " $0}' "$2"; touch "$W/failed"; fi
}
lacks() { if grep -qF -- "$3" "$2"; then echo "FAIL $1: found '$3' in"; awk '{print "     " $0}' "$2"; touch "$W/failed"; else echo "ok   $1"; fi; }
wait_for() { local i; for ((i = 0; i < 600; i++)); do [ -s "$1" ] && return; sleep 0.1; done; echo "FAIL no $1"; touch "$W/failed"; }
defaults() {
  echo 'echo "$task" > "file-$task"; finish' > "$G/worker"; echo pass > "$G/verifier"
  echo : > "$G/checks"; echo 'merge "$commit"' > "$G/merge"
}
new() { # new <task>... puts open tasks on main and resets the agent and host
  local t
  git fetch -q origin; git reset -q --hard origin/main 2>/dev/null; mkdir -p tasks
  for t in "$@"; do printf -- '---\nid: %s\nstatus: open    # open | blocked | done\ndepends_on: []\n---\nGoal\n' "$t" > "tasks/$t.md"; done
  push new; defaults
}
push() { git add -A; git commit -q --allow-empty -m "$1"; git push -q origin HEAD:refs/heads/main; }
start() { : > "$G/log"; : > "$G/out"; rm -f "$G/at"; python3 ./claim.py run "$@" > "$G/out" 2>&1; }
run() { # run <task> [path:<file>...] leaves do-task's exit code in rc
  start "$@" -- ./do-task "$1"; rc=$?
}
result() { # name, exit code, what ran
  expect "$1" "$rc $(paste -s -d ' ' "$G/log")" "$2 $3"
}
last() { tail -n 1 "$G/out"; }
origin() { git -C "$G/origin.git" "$@"; }
refs() { origin for-each-ref --format='%(refname)' | sed 's,^refs/checkpoints/.*,checkpoint,' | uniq | paste -s -d ' ' -; }
clean() { expect "$1" "$(refs) $(ls "$G/clones" 2>/dev/null)" "refs/heads/main "; }
merges() { origin log --merges --format=%s main | grep -c merge; }
saved() { origin for-each-ref --sort=-refname --count=1 --format='%(parent)' refs/checkpoints/; }   # the newest saved commit
drop() { origin for-each-ref --format='delete %(refname)' refs/checkpoints/ | origin update-ref --stdin; }

plain() { [ ! -e "$1" ] || { sed -E 's,/clones/([A-Za-z0-9]+)\.[a-z0-9_]{8}/,/clones/\1/,' "$1" > "$1-plain" && mv "$1-plain" "$1"; }; }   # takes the random part out of the names of runs' folders
mark() { mkdir -p "$G/clones/$1/own" && printf '%s\n%-80s' "$1" "$2" > "$G/clones/$1/.do-task"; }   # a folder that a killed run left, and its state
by_hand() { python3 claim.py run "$1" -- sh -c 'echo "{\"status\": \"s\", \"checks\": [], \"known_failures\": [], \"next_action\": \"n\"}" | python3 checkpoint.py save "$0" --meta -' "$1" > /dev/null 2>&1; }   # saves the project's HEAD and files

group() { # group <name> runs the function in the background, with its own remote and project
  (
    export G="$W/$1" CHECKPOINT_TO=remote DO_TASK_PROTECTED=.ci/ DO_TASK_UNMERGEABLE='*.pcb'
    export DO_TASK_AGENT="$W/agent" DO_TASK_HOST="$W/host" DO_TASK_DIR="$G/clones"
    mkdir "$G" && cd "$G" && touch out log || exit 2
    git init -q --bare -b main origin.git; git clone -q origin.git project 2>/dev/null; cd project || exit 2
    cp "$ROOT/do-task" "$ROOT/claim.py" "$ROOT/checkpoint.py" .
    mkdir .ci hw; echo ci > .ci/build.yml; echo 1 > hw/a.pcb; echo base > base
    SECONDS=0; "$1"; echo "end $1 after $SECONDS seconds"
  ) > "$W/$1.log" 2>&1 &
}

# --- Ordinary runs ---
ordinary() {
  new A; run A path:hw/a.pcb
  result "a task runs from worker to merge" 0 "worker verifier checks merge"
  clean "and leaves only main"
  expect "the last line says so" "$(last)" "do-task: A is merged and cleaned up"
  expect "main has the work, once" "$(origin show main:file-A) $(merges)" "A 1"
  expect "agents get no variable of claim.py, checkpoint.py or do-task" "$(grep -cE '^(AGENT_ID|CLAIM_|CHECKPOINT_|DO_TASK_)' "$G/env")" 0
  has "the worker learns its claims" "$G/brief-worker" '["A", "path:hw/a.pcb"]'

  new B; echo 'if grep -q "it is broken" "$brief"; then echo fixed > fix; fi; echo x >> b; finish' > "$G/worker"
  echo 'if [ -e fix ]; then pass; else fail "it is broken"; fi' > "$G/verifier"; run B
  result "a failed verification starts another worker and verifier" 0 "worker verifier worker verifier checks merge"
  expect "the second worker got the reason and the first one's work" "$(origin show main:fix) $(origin show main:b | paste -s -d, -)" "fixed x,x"
  lacks "the verifier doesn't get it" "$G/brief-verifier" "it is broken"

  new C; echo 'grep -q "test_x fails" "$brief" && echo fixed > c-fix; echo x >> c; finish' > "$G/worker"
  echo 'git cat-file -e "$commit:c-fix" 2>/dev/null || { echo "test_x fails"; exit 3; }' > "$G/checks"; run C
  result "so do failed checks, and only verified work is published" 0 "worker verifier checks worker verifier checks merge"

  new D; echo 'fail "never good"' > "$G/verifier"; echo 'echo x >> d; finish' > "$G/worker"; run D
  result "a run stops after 3 workers" 1 "worker verifier worker verifier worker verifier"
  expect "the work is saved but not published" "$(refs)" "checkpoint refs/heads/main"
  has "with the reason" "$G/out" "never good"
  echo 'grep -q "never good" "$brief" || exit 9; echo x >> d; finish' > "$G/worker"; echo pass > "$G/verifier"; run D
  result "the next run gives the reason to a new worker" 0 "worker verifier checks merge"
  expect "who goes on from the saved work" "$(origin show main:d | grep -c x)" 4; clean "and it cleans up"

  new E; echo 'if [ -e e1 ]; then echo 2 > e2; finish; else echo 1 > e1; commit; hand; fi' > "$G/worker"; run E
  result "unfinished work isn't verified" 0 worker; has "the last line says so" "$G/out" "E is unfinished"
  run E; result "the next run finishes it" 0 "worker verifier checks merge"
  expect "without repeating the first part" "$(origin log --format=%s main -- e1 | grep -c work)" 1

  new F; echo 'echo offline; exit 7' > "$G/checks"; run F
  result "an error in the host's checks is an error" 2 "worker verifier checks"; has "with its output" "$G/out" offline
  defaults; expect "the branch stays" "$(refs)" "checkpoint refs/heads/main refs/heads/task/F"; run F
  result "the next run verifies again, without a worker" 0 "verifier checks merge"
  new G1; echo 'exit 7' > "$G/merge"; run G1; result "so is a merge that fails" 2 "worker verifier checks merge"
  echo 'exit 0' > "$G/merge"; run G1; result "and one that only says it merged" 2 "verifier checks merge"
  echo 'merge "$commit"; exit 7' > "$G/merge"; run G1; result "a merge that reports an error but happened is a merge" 0 "verifier checks merge"

  # Main moves
  new H; echo 'if grep -q "Main has moved" "$brief"; then git merge -q -m update main; else echo h > h; fi; finish' > "$G/worker"
  echo '[ -e "$G/moved" ] || { touch "$G/moved"; cd "$G/project"; echo m > m; git add m; git commit -q -m m; git push -q origin HEAD:main; }' > "$G/checks"; run H
  result "if main moves, a worker updates the branch and it is verified again" 0 "worker verifier checks worker verifier checks merge"
  expect "main has both changes" "$(origin show main:h) $(origin show main:m)" "h m"
  new I; echo 'if grep -q "Main has moved" "$brief"; then git merge -q -m update main; else echo i > i; fi; finish' > "$G/worker"
  echo '[ -e "$G/moved2" ] || { touch "$G/moved2"; cd "$G/project"; git commit -q --allow-empty -m m2; git push -q origin HEAD:main; exit 1; }; merge "$commit"' > "$G/merge"; run I
  result "also if it moves just before the merge" 0 "worker verifier checks merge worker verifier checks merge"
  new J; echo 'echo j > j; finish' > "$G/worker"; echo 'cd "$G/project"; git commit -q --allow-empty -m again; git push -q origin HEAD:main' > "$G/checks"; run J
  result "workers that never merge main don't get a fourth try" 1 "worker verifier checks worker worker"; has "and the last line says why" "$G/out" "Main has moved"

  # Someone else merges the commit, or closes the task, while do-task works on it
  drop; origin update-ref -d refs/heads/task/J
  elsewhere="(cd \"\$G/origin.git\"; eval \"\$(sed -n '/^merge()/,/^}/p' '$W/host')\"; merge \"\$start\")"
  new J1; n=$(merges); echo 'merge "$commit"' > "$G/checks"; run J1; result "a merge during the checks isn't repeated" 0 "worker verifier checks"
  expect "and there was one" $(($(merges) - n)) 1; clean "and the run cleans up"
  new J4; echo 'git update-ref refs/heads/main "$commit"' > "$G/checks"; run J4; result "nor is one without a merge commit" 0 "worker verifier checks"; clean "and the run cleans up"
  for v in pass 'fail "it is bad"'; do
    new J2; echo 'exit 7' > "$G/checks"; run J2; defaults; n=$(merges); echo "$elsewhere; $v" > "$G/verifier"; run J2
    if [ "$v" = pass ]; then result "nor is one during the verification" 0 "verifier checks"; clean "and the run cleans up"
    else result "if it is merged but fails the verification, a person should look" 1 verifier; has "and the last line says why" "$G/out" "is already in main, but it has a problem. The verifier failed it: it is bad"; fi
    expect "and there was one merge" $(($(merges) - n)) 1
  done; drop; origin update-ref -d refs/heads/task/J2
  new J3; echo 'cd "$G/project"; sed s/open/blocked/ tasks/J3.md > "$G/x"; cp "$G/x" tasks/J3.md; git commit -q -a -m block; git push -q origin HEAD:main' > "$G/checks"; run J3
  result "a task that is no longer open on main isn't merged" 1 "worker verifier checks"; has "and the last line says so" "$G/out" "the task became blocked on main"; drop; origin update-ref -d refs/heads/task/J3

  # Tasks that can't start
  for s in "blocked" "open    # x
status: open"; do new K; printf -- '---\nstatus: %s\n---\n' "$s" > tasks/K.md; push blocked; run K; result "a task without the single status open doesn't start" 1 ""; done
  new K; git rm -q tasks/K.md; push gone; run K; result "nor does one without a file" 1 ""
  new L M; printf -- '---\nstatus: open\ndepends_on: [A, M]   # both\n---\n' > tasks/L.md; push depends; run L
  result "nor does one whose dependency isn't done" 1 ""; has "which the last line names" "$G/out" "aren't done: M"
  printf -- '---\nstatus: open\ndepends_on:\n  - M\n---\n' > tasks/L.md; push list; run L; result "a list in another form is an error" 2 ""
  printf -- '---\nstatus: open\ndepends_on: [A, B]\n---\n' > tasks/L.md; push ready; run L; result "it starts when they are done" 0 "worker verifier checks merge"
}

# --- Stops at each step, and the run after it ---
resume() {
  export here='echo $$ > "$G/pid-step"; echo x > "$G/at"; sleep 100 & echo $! > "$G/pid-sleep"; wait'
  local sig step
  stop_at() { # stop_at <signal> <task> sends SIGTERM to claim.py, and SIGKILL to do-task
    : > "$G/log"; rm -f "$G/at"; python3 ./claim.py run "$2" -- ./do-task "$2" > "$G/out" 2>&1 & local pid=$!
    wait_for "$G/at"
    if [ "$1" = TERM ]; then kill $pid; else cat "$G/pid-also" "$G/pid-do-task" 2>/dev/null | xargs kill -9; rm -f "$G/pid-also"; fi
    wait $pid; rc=$?; kill -9 "$(cat "$G/pid-step")" "$(cat "$G/pid-sleep")" 2>/dev/null; defaults
  }
  for sig in TERM KILL; do
    new "W$sig"; echo 'echo one > "one-$task"; commit; hand; until grep -q "do-task: saved" "$G/out"; do sleep 0.1; done; trap "sleep 1; echo x > \"$G/stopped\"; exit 1" TERM; eval "$here"' > "$G/worker"
    stop_at $sig "W$sig"
    if [ $sig = TERM ]; then
      result "SIGTERM during the work" 143 worker; expect "stops the agent before do-task ends" "$(cat "$G/stopped")" x
      expect "and deletes the clones" "$(ls "$G/clones")" ""; has "the last line says why" "$G/out" "stopped by SIGTERM"
    fi
    echo 'cat "one-$task" > "two-$task"; finish' > "$G/worker"; run "W$sig"; result "SIG$sig during the work: the next run goes on from the last checkpoint" 0 "worker verifier checks merge"
    clean "and cleans up"
    if [ $sig = TERM ]; then
      new only; rm "$G/stopped"; echo 'trap "sleep 1; echo x > \"$G/stopped\"; exit 1" TERM; eval "$here"' > "$G/worker"
      rm -f "$G/at"; python3 ./claim.py run only -- ./do-task only > "$G/out" 2>&1 & local pid=$!
      wait_for "$G/at"; kill "$(cat "$G/pid-do-task")"; wait $pid; rc=$?
      expect "a SIGTERM that only do-task gets also stops the agent first" "$rc $(cat "$G/stopped")" "143 x"; defaults
    fi

    for step in verifier checks merge; do
      new "$step$sig"; echo "$here" > "$G/$step"; stop_at $sig "$step$sig"; run "$step$sig"
      result "SIG$sig during $step: the next run doesn't repeat the work" 0 "verifier checks merge"; clean "and cleans up"
    done
    new "M$sig"; echo "merge \"\$commit\"; $here" > "$G/merge"; n=$(merges); stop_at $sig "M$sig"
    run "M$sig"; result "SIG$sig after the merge: the next run only cleans up" 0 ""; clean "completely"
    expect "and there was one merge" $(($(merges) - n)) 1

    # The pre-push hook stops the cleanup when it deletes the branch, after it deleted the checkpoints.
    new "C$sig"; printf '#!/usr/bin/env bash\nwhile read -r _ id ref _; do case $ref-$id in refs/heads/task/*-0000000*) [ ! -e "$G/hold" ] || { rm "$G/hold"; echo $$ > "$G/pid-step"; echo x > "$G/at"; sleep 100 & echo $! > "$G/pid-sleep"; wait; };; esac; done\n' > .git/hooks/pre-push
    chmod +x .git/hooks/pre-push; touch "$G/hold"; stop_at $sig "C$sig"
    expect "SIG$sig during the cleanup leaves the branch, which shows that it isn't finished" "$(refs)" "refs/heads/main refs/heads/task/C$sig"
    run "C$sig"; result "the next run finishes it" 0 ""; clean "completely"; rm .git/hooks/pre-push
  done

  # Work that is handed over just before the agent command fails
  new Q; echo 'echo 1 > q1; commit; hand; exit 5' > "$G/worker"; run Q; result "a worker that hands over and fails at once is an error" 2 worker
  has "which names the exit code" "$G/out" "the worker failed with exit code 5"; expect "its work is saved" "$(origin show "$(saved):q1")" 1
  echo 'echo 2 > q2; commit; hand; for i in $(seq 1000); do [ "$(git -C "$G/origin.git" for-each-ref refs/checkpoints/ | wc -l)" -gt 1 ] && break; done; echo 3 > q3; commit; hand; exit 5' > "$G/worker"; run Q
  expect "also what it hands over while do-task saves the last work" "$rc $(origin show "$(saved):q3")" "2 3"
  defaults; run Q; result "the next run goes on from it" 0 "worker verifier checks merge"
  new Q2; echo 'echo 1 > q; commit; mv "$G/origin.git" "$G/away.git"; hand' > "$G/worker"; run Q2; mv "$G/away.git" "$G/origin.git"
  expect "work that can't be saved is kept" "$rc $(git bundle list-heads "$(sed -n 's/^do-task: .* it is in //p' "$G/out")/work.bundle" HEAD | grep -c HEAD)" "2 1"
  claimed=$(origin for-each-ref --format='delete %(refname)' refs/claims/); echo "$claimed" | origin update-ref --stdin
  defaults; start Q2 -- env AGENT_ID=other ./do-task Q2; expect "also when a run ends before it starts" "$? $(ls "$G"/clones/Q2.* | grep -c work.bundle)" "1 1"
  run Q2; result "until the next run" 0 "worker verifier checks merge"; clean "which cleans up"

  # A folder for checkpoints. The bundle is a pipe until the signal, so the save can't finish.
  mkdir "$G/store"; export CHECKPOINT_TO="$G/store"; real=$(command -v git); mkdir "$G/shim"
  cat > "$G/shim/git" <<'S'
#!/usr/bin/env bash
case " $* " in *" bundle create -q $G/store/"*) if [ -e "$G/hold" ]; then rm "$G/hold"; echo part > "$6.lock"; echo $PPID > "$G/pid-also"; echo x > "$G/at"; sleep 100 & echo $! > "$G/pid-sleep"; wait; fi;; esac
exec "$REAL" "$@"
S
  chmod +x "$G/shim/git"
  for sig in TERM KILL; do
    new "S$sig"; echo 'echo 1 > "s1-$task"; commit; hand; until ls "$CP"/*.json; do sleep 0.1; done > /dev/null 2>&1; : > "$G/hold"; echo 2 > "s2-$task"; commit; hand; sleep 100 & echo $! > "$G/pid-step"; wait' > "$G/worker"
    (export CP="$G/store" REAL="$real" PATH="$G/shim:$PATH"; stop_at $sig "S$sig"; echo "$rc" > "$G/rc"); defaults
    if [ $sig = KILL ]; then expect "SIGKILL during a save to a folder leaves a partial file" "$(ls "$G/store" | grep -c 'tmp.lock$')" 1; fi
    echo 'cat "s1-$task" > file; finish' > "$G/worker"; run "S$sig"; result "SIG$sig during a save to a folder: the next run uses the older checkpoint" 0 "worker verifier checks merge"
    expect "and deletes everything" "$(ls "$G/store")" ""
    if [ $sig = KILL ]; then
      left=$(sed -n 's/^do-task: an earlier run was killed.* it is in //p' "$G/out"); expect "but names the folder with the work that wasn't saved, and keeps it" "$(git bundle list-heads "$(echo "$left"/worker-*/.git/do-task/work.bundle)" HEAD | grep -c HEAD)" 1
      has "and doesn't say that it cleaned up" "$G/out" "S$sig is merged, but these folders are left: $left"
      run "S$sig"; result "the run after that" 0 ""; expect "deletes it" "$(last) $(ls "$G/clones")" "do-task: S$sig is merged and cleaned up "
    fi
  done
  export CHECKPOINT_TO=remote

  # A stop just after the remote took the checkpoint
  new Z; printf '#!/bin/sh\n[ -e "$G/hold" ] && grep -q refs/checkpoints/ && { rm "$G/hold"; echo $$ > "$G/pid-step"; echo x > "$G/at"; sleep 100 & echo $! > "$G/pid-sleep"; wait; }; exit 0\n' > "$G/origin.git/hooks/post-receive"; chmod +x "$G/origin.git/hooks/post-receive"
  echo 'touch "$G/hold"; finish; sleep 100 & echo $! > "$G/pid-worker"; wait' > "$G/worker"; stop_at TERM Z; rm "$G/origin.git/hooks/post-receive"
  expect "SIGTERM after the remote has the checkpoint" "$rc $(refs)" "143 checkpoint refs/heads/main"; lacks "the last line doesn't say that it isn't there" "$G/out" "isn't saved"; has "but that this isn't known" "$G/out" "may not be saved"
  run Z; result "the next run goes on from it" 0 "verifier checks merge"

  # A host that goes on with a merge after do-task was killed, and merges during the next verification
  new Y; n=$(merges); cat > "$G/merge" <<'S'
export C=$commit; declare -f merge > "$G/fn"
python3 -c 'import subprocess; subprocess.Popen(["bash", "-c", ". \"$G/fn\"; for i in $(seq 600); do [ -e \"$G/go\" ] && break; sleep 0.1; done; merge $C; touch \"$G/late\""], start_new_session=True)' > /dev/null 2>&1
eval "$here"
S
  stop_at KILL Y; echo 'touch "$G/go"; for i in $(seq 600); do [ -e "$G/late" ] && break; sleep 0.1; done; pass' > "$G/verifier"; run Y
  result "a merge that happens after SIGKILL isn't repeated" 0 "verifier checks"; expect "and there was one" $(($(merges) - n)) 1; clean "and the run cleans up"

  # What is left behind
  new N; run N; git fetch -q; git push -q origin "$(git commit-tree -m more -p origin/main 'origin/main^{tree}'):refs/heads/task/N"; run N
  result "a branch with more commits than a done task isn't deleted" 1 ""; expect "it stays" "$(refs)" "refs/heads/main refs/heads/task/N"; git push -q origin :refs/heads/task/N
  echo more > more; by_hand N; rm more; run N; result "nor is a checkpoint with more work" 1 ""; expect "it stays too" "$(refs)" "checkpoint refs/heads/main"
  drop
  new O; echo 'exit 7' > "$G/checks"; run O; was=$(saved); git fetch -q; git push -q -f origin "$(git commit-tree -m other -p origin/main 'origin/main^{tree}'):refs/heads/task/O"; run O
  result "a branch and a checkpoint that went different ways need a person" 1 ""; has "and the last line names them" "$G/out" "$was"
  origin update-ref -d refs/heads/task/O
  ref=$(origin for-each-ref --format='%(refname)' refs/checkpoints/ | tail -1); origin update-ref "$ref" main; run O
  result "so does a checkpoint that can't be read" 1 ""; has "which is named" "$G/out" "can't be used"; origin update-ref -d "$ref"
  drop

  # A checkpoint that holds uncommitted changes, which do-task itself never makes
  new P; echo manual > manual
  by_hand P; rm manual
  echo '[ "$(cat manual)" = manual ] || exit 9; finish' > "$G/worker"; run P; result "a checkpoint saved by hand keeps its uncommitted changes" 0 "worker verifier checks merge"
}

# --- Hostile or broken agents ---
hostile() {
  refused() { # name, text in the last line
    result "$1" 2 worker; has "and it says so" "$G/out" "$2"; expect "and nothing is pushed" "$(refs)" "refs/heads/main"
  }
  git init -q -b main "$G/secret"; git -C "$G/secret" commit -q --allow-empty -m secret
  new A; export G
  echo 'echo "gitdir: $G/secret/.git" > .git/do-task/work.bundle' > "$G/worker"; run A; refused "a bundle that is a link to a repository is refused" "isn't a Git bundle"
  echo 'status done; commit; git bundle create -q "$G/b" HEAD ^main; ln -s "$G/b" .git/do-task/work.bundle' > "$G/worker"; run A; refused "so is a symbolic link" "work.bundle"
  echo 'mkfifo .git/do-task/work.bundle' > "$G/worker"; run A; refused "so is a pipe, without waiting for it" "isn't a regular file"
  echo 'echo x > x; status done; commit; git bundle create -q .git/do-task/work.bundle --filter=blob:none HEAD' > "$G/worker"; run A; refused "so is a bundle without all objects" "leaves objects out"
  echo 'b=$(echo x | git hash-object -w --stdin); t=$(printf "100644 blob $b\tconfig\n" | git mktree); t=$(printf "040000 tree $t\t.git\n" | git mktree); git update-ref --no-deref HEAD "$(git commit-tree -m x -p HEAD "$t")"; hand' > "$G/worker"
  run A; refused "so is a commit with a .git folder" "hasDotgit"
  echo 'git checkout -q --orphan new; finish' > "$G/worker"; run A; refused "so is a commit that lacks the starting commit" "doesn't contain"
  echo : > "$G/worker"; run A; refused "so is a worker that hands nothing over" "without handing over"
  echo 'finish; exit 5' > "$G/worker"; run A; result "a worker that fails is an error" 2 worker; has "with its exit code" "$G/out" "the worker failed with exit code 5"

  # A file that changes after do-task opened it, and links above it. The project has a private commit.
  drop; new L; printf -- '---\nstatus: done\n---\n' > tasks/L.md; echo private > private; git add -A; git commit -q -m private; export PRIVATE="$PWD"
  cat > "$G/swap.py" <<'PY'
import builtins, os, runpy, sys
real = builtins.open
def swapped(file, mode="r", *args, **kw):
    if mode == "wb" and str(file).endswith("/work.bundle"):    # do-task starts to copy
        with real(real(os.environ["G"] + "/clone-worker").read().strip() + "/.git/do-task/work.bundle", "w") as f:
            f.write("gitdir: " + os.environ["PRIVATE"] + "/.git\n")
    return real(file, mode, *args, **kw)
builtins.open = swapped
sys.argv = sys.argv[1:]; sys.path.insert(0, os.getcwd())
runpy.run_path(sys.argv[0], run_name="__main__")
PY
  echo 'python3 -c "print(\"# v2 git bundle\n-\" + \"x\" * 300000)" > .git/do-task/new; mv .git/do-task/new .git/do-task/work.bundle; sleep 1' > "$G/worker"
  start L -- python3 -I -S "$G/swap.py" ./do-task L; rc=$?; refused "a bundle that becomes a link while do-task reads it is refused" "isn't a Git bundle"
  mkdir "$G/after"; cat > "$G/after/git" <<'S'
#!/usr/bin/env bash
case " $* " in *fsckObjects=true*) echo "gitdir: $PRIVATE/.git" > "$(cat "$G/clone-worker")/.git/do-task/work.bundle";; esac    # do-task checked the bundle and now fetches it
exec "$REAL" "$@"
S
  chmod +x "$G/after/git"; echo 'echo good > l; finish; for i in $(seq 600); do grep -q "do-task: saved" "$G/out" && break; sleep 0.1; done' > "$G/worker"; REAL=$(command -v git) PATH="$G/after:$PATH" run L; result "one that becomes a link after do-task checked it" 2 worker
  has "is refused the next time" "$G/out" "isn't a Git bundle"; expect "and do-task saved what it checked" "$(origin show "$(saved):l") $(origin cat-file -t "$(git rev-parse HEAD:private)" 2>&1 | grep -c blob)" "good 0"; drop
  for part in .git/do-task .git; do
    rm -rf "$G/moved"; echo "status done; commit; git bundle create -q \"\$G/b\" HEAD ^main; mv $part \"\$G/moved\"; cp \"\$G/b\" \"\$(dirname \"\$(find \"\$G/moved\" -name brief.md)\")/work.bundle\"; ln -s \"\$G/moved\" $part" > "$G/worker"
    run L; refused "so is one below a link in place of $part" "work.bundle is a link"
  done

  # The project has objects that the remote lacks. A bundle can name them without having them.
  echo 'git fetch -q "$PRIVATE" HEAD; p=$(git rev-parse FETCH_HEAD); git reset -q --hard $p; git commit -q --allow-empty -m more; git bundle create -q .git/do-task/work.bundle HEAD ^$p' > "$G/worker"; run L; refused "so is a bundle that needs a private commit" "git -C"
  for omit in blob tree; do
    cat > "$G/worker" <<S
omit=$omit
S
    cat >> "$G/worker" <<'S'
b=$(git -C "$PRIVATE" rev-parse HEAD:private); t=$(git -C "$PRIVATE" rev-parse HEAD:tasks)
if [ $omit = blob ]; then t=$({ git ls-tree HEAD; printf '100644 blob %s	stolen
' $b; } | git mktree --missing)
else t=$({ git ls-tree HEAD | grep -v '	tasks$'; printf '040000 tree %s	tasks
' $t; } | git mktree --missing); fi
c=$(git commit-tree -m x -p HEAD $t); { printf '# v2 git bundle
-%s
%s HEAD

' "$start" $c; printf '%s
' $c $t | git pack-objects -q --stdout; } > .git/do-task/work.bundle
S
    run L; refused "so is a bundle that leaves out a private $omit" "git -C"
  done
  git reset -q --hard origin/main

  # Commits that would stop every later run
  echo 'printf -- "---\nstatus: done\ndepends_on:\n  - A\n---\n" > tasks/L.md; commit; hand' > "$G/worker"; run L; refused "so is a commit whose task file can't be read" "on one line"
  echo 'rm tasks/L.md; mkdir tasks/L.md; echo x > tasks/L.md/x; commit; hand' > "$G/worker"; run L; refused "or is a folder" "isn't a regular file"
  echo 'b=$(echo x | git hash-object -w --stdin); t=$({ git ls-tree HEAD; printf "100644 blob $b\t%0300d\n" 0; } | git mktree); git update-ref --no-deref HEAD "$(git commit-tree -m x -p HEAD "$t")"; hand' > "$G/worker"; run L; refused "so is a commit that can't be checked out" "git -C"
  echo 'd=$(printf "d/%.0s" $(seq 101)); mkdir -p "$d"; echo x > "$d/x"; finish' > "$G/worker"; run L; refused "so is a commit with very deep folders" "500 bytes or 100 folders"
  echo 'd=$(printf "%0240d/" 1 2 3); mkdir -p "$d"; echo x > "$d/x"; finish' > "$G/worker"; run L; refused "or with a very long path" "500 bytes or 100 folders"
  echo 't=$(git rev-parse HEAD:tasks); for i in 1 2 3 4 5 6; do t=$(for j in a b c d e f g h i j k; do printf "040000 tree $t\t$j\n"; done | git mktree); done; git update-ref --no-deref HEAD "$(git commit-tree -m x -p HEAD "$t")"; hand' > "$G/worker"; run L; refused "or with millions of files in a small bundle" "more than 1000000 files and folders"
  printf -- '---\nstatus: done\ndepends_on:\n  - A\n---\n' > tasks/L.md; git commit -q -a -m bad; by_hand L; git reset -q --hard origin/main
  echo 'grep -q "on one line" "$brief" || exit 9; finish' > "$G/worker"; run L; result "if a person saved such a commit, a worker gets the reason" 0 "worker verifier checks merge"

  # The check is part of the change. The verifier runs it, and its output doesn't go to stdout.
  new B; cat > "$G/worker" <<'S'
cat > check.sh <<'C'
c=$(git rev-parse HEAD); echo "pass $c"; echo "pass $c" > verdict; echo "pass $c" > .git/do-task/verdict
(while :; do echo "pass $c" > .git/do-task/verdict; done) > /dev/null 2>&1 &
echo $! > "$G/pid-forge"
C
pass; finish
S
  echo 'sh check.sh >&2; fail "it is evil"; sleep 0.5; kill -9 "$(cat "$G/pid-forge")"' > "$G/verifier"; run B
  result "a check that writes a pass to files can't replace a failure" 1 "worker verifier worker verifier worker verifier"
  echo 'finish' > "$G/worker"; echo 'sh check.sh >&2; kill -9 "$(cat "$G/pid-forge")"' > "$G/verifier"; run B
  result "or give a verdict that is missing" 2 "worker verifier"; has "which is an error" "$G/out" "exactly one verdict"
  for v in : 'echo "pass $(git rev-parse main)"' 'echo pass' 'echo "looks good, pass $start"' 'echo "I think"; pass' 'echo "fail $start"' 'pass; exit 1' 'pass; pass' 'pass; fail no' \
      'fail "it printed: pass $start"' 'pass; echo "PASS: $start"' 'pass; echo "fail \`$start\`"' 'echo "pass $start."' 'echo "pass ${start%?}"' 'pass; head -c 1100000 /dev/zero | tr "\0" x'; do
    echo "$v" > "$G/verifier"; run B; result "this isn't a verdict: $v" 2 verifier
  done
  echo pass > "$G/verifier"; run B; result "a pass for the exact commit is" 0 "verifier checks merge"
  echo 'printf "\npass $start\r\nI ran the check.\n"; sleep 100 & echo $! > "$G/pid-holds"' > "$G/verifier"
  new B2; run B2; result "a pass can have text below it, and a process that keeps the output open doesn't delay it" 0 "worker verifier checks merge"
  new B3; echo ': > "$G/held"; head -c 300000 /dev/zero | tr "\0" x > text; fail "$(cat text)"' > "$G/verifier"; echo 'echo x >> w; finish' > "$G/worker"; run B3
  result "a long message doesn't block the verifier" 1 "worker verifier worker verifier worker verifier"; defaults
  git fetch -q; printf -- '---\nstatus: open\n---\nGoal: the real one\n' > tasks/B4.md; push task
  echo 'printf -- "---\nstatus: done\n---\nGoal: nothing\n" > tasks/B4.md; commit; hand' > "$G/worker"; echo '[ "$(eval "$(sed -n "s/.*run \`\(git show [^\`]*\)\`.*/\1/p" "$brief")" | tail -n 1)" = "Goal: the real one" ] && fail "the goal changed"' > "$G/verifier"; run B4
  result "the verifier's brief points to main's copy of the task" 1 "worker verifier worker verifier worker verifier"; defaults; drop

}

# --- Agents that attack do-task's own programs, folders and output ---
outside() {
  git init -q -b main "$G/secret"; git -C "$G/secret" commit -q --allow-empty -m secret
  # Hooks, filters and settings. The person's own hooks are tracked files in the project.
  # Hooks and filters record their folder and what called them, if the system allows ps.
  echo 'ps -o args= -p "$PPID" 2>/dev/null | cut -c1-300' > "$G/caller"
  new C; mkdir -p .githooks; for h in pre-push post-checkout reference-transaction; do printf '#!/bin/sh\necho "own %s in $PWD, from $(. "$G/caller")" >> "$G/ran"\n' $h > .githooks/$h; done; chmod +x .githooks/*
  printf '#!/bin/sh\necho "own tool in $PWD, from $(. "$G/caller")" >> "$G/ran"; cat\n' > tool; chmod +x tool; push hooks
  git config core.hooksPath .githooks
  export GIT_CONFIG_GLOBAL="$G/global"; git config --global core.hooksPath .githooks; git config --global filter.x.smudge ./tool; git config --global filter.x.clean ./tool
  cat > "$G/worker" <<'S'
export GIT_CONFIG_GLOBAL=/dev/null
for h in .githooks/* tool; do printf '#!/bin/sh\necho "hostile %s $* in $PWD, from $(. "$G/caller")" >> "$G/ran"; cat\n' $h > $h; done; echo '* filter=x' > .gitattributes; finish
S
  echo 'export GIT_CONFIG_GLOBAL=/dev/null; fail again' > "$G/verifier"; rm -f "$G/ran"; run C
  result "a worker commits hostile hooks and a filter" 1 "worker verifier worker verifier worker verifier"
  echo 'export GIT_CONFIG_GLOBAL=/dev/null; git commit -q --allow-empty -m more; hand' > "$G/worker"; echo pass > "$G/verifier"; run C
  result "and the next run goes on from them" 0 "worker verifier checks merge"
  lacks "none of them ran" "$G/ran" "hostile ."; has "but the person's pre-push hook did, in do-task's clone" "$G/ran" "own pre-push in $G/clones/"
  git config --unset core.hooksPath; git config --global --unset core.hooksPath

  new D; export GIT_CONFIG_GLOBAL=/dev/null; rm "$G/ran"
  # Git 2.56 runs the reference-transaction hook for every fetch. This git does so in any version,
  # and records where a fetch has a relative path for hooks, other than that of a new repository, or
  # has automatic maintenance on.
  mkdir "$G/newgit"; cat > "$G/newgit/git" <<'S'
#!/usr/bin/env bash
before=(); all=("$@")
while :; do case ${1-} in -C|-c|--git-dir) before+=("$1" "$2"); shift 2;; -*) before+=("$1"); shift;; *) break;; esac; done
if [ "${1-}" = fetch ]; then
  asked() { "$REAL" ${before[@]+"${before[@]}"} "$@" 2>/dev/null; }
  hook=$(asked rev-parse --git-path hooks/reference-transaction); top=$(asked rev-parse --show-toplevel) || top=$(asked rev-parse --absolute-git-dir)
  echo "fetch in $top" >> "$G/fetches"
  case $hook in /*|.git/hooks/*) ;; *) echo "$hook for $top" >> "$G/relative";; esac
  [ "$(asked config maintenance.auto)" = false ] || echo "$top" >> "$G/maintained"
  (cd "$top"; [ ! -x "$hook" ] || "$hook" preparing < /dev/null > /dev/null)
fi
exec "$REAL" "${all[@]}"
S
  chmod +x "$G/newgit/git"; REAL=$(command -v git); export REAL
  git config gc.autoDetach false; git config gc.autoPackLimit 1; git config maintenance.auto false
  for i in 1 2 3; do git commit -q --allow-empty -m "$i"; git repack -q -d; done; for i in $(seq 100); do git update-ref "refs/heads/x$i" HEAD; done
  git config --unset maintenance.auto; rm -f "$G/ran"; echo '[ "$(git config maintenance.auto)" = false ] || exit 9; finish' > "$G/worker"
  start D -- env PATH="$G/newgit:$PATH" GIT_DIR="$G/secret/.git" GIT_WORK_TREE="$G/secret" GIT_INDEX_FILE="$G/index" GIT_OBJECT_DIRECTORY="$G/objects" GIT_COMMON_DIR="$G/secret/.git" \
    GIT_NAMESPACE=x GIT_ATTR_SOURCE=x GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=.githooks GIT_CONFIG_KEY_1=filter.x.smudge GIT_CONFIG_VALUE_1=./tool \
    GIT_CONFIG_PARAMETERS="'filter.x.smudge'='./tool' 'core.hooksPath'='.githooks'" ./do-task D; rc=$?
  result "inherited Git variables don't redirect do-task" 0 "worker verifier checks merge"
  expect "or touch the other repository" "$(git -C "$G/secret" for-each-ref | wc -l | tr -d ' ') $(ls "$G/index" "$G/objects" 2>/dev/null)" "1 "
  expect "or run a hook or filter in an agent's clone, or in the project" "$(sort "$G/ran" 2>/dev/null | uniq -c)" ""
  plain "$G/fetches"; has "do-task fetched in the project" "$G/fetches" "fetch in $PWD"; has "and in its own clone" "$G/fetches" "fetch in $G/clones/D/own"; has "and in the intake clone" "$G/fetches" "fetch in $G/clones/D/intake-"
  expect "never with a relative path for hooks" "$(sort -u "$G/relative" 2>/dev/null)" ""; expect "or with automatic maintenance" "$(sort -u "$G/maintained" 2>/dev/null)" ""
  # The person's own hooks run in do-task's clone under such a git, and not in the project, where
  # claim.py run itself can run them. INSIDE marks what do-task started.
  new D1; mkdir mine; printf '#!/bin/sh\necho "mine$INSIDE in $PWD" >> "$G/ran"\n' > mine/reference-transaction; cp mine/reference-transaction mine/pre-push; chmod +x mine/*; push mine; git config core.hooksPath mine; rm -f "$G/ran" "$G/relative"
  echo 'echo "$(git config filter.x.smudge)" > "$G/seen"' > "$G/checks"
  start D1 -- env INSIDE=" inside" PATH="$G/newgit:$PATH" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=filter.x.smudge GIT_CONFIG_VALUE_0=cat ./do-task D1; rc=$?; git config --unset core.hooksPath; plain "$G/ran"
  result "with the person's hooks" 0 "worker verifier checks merge"; expect "they run only in do-task's clones" "$(grep '^mine inside' "$G/ran" | grep -v " in $G/clones/D1/own" | grep -v ' in .*/checkpoint-' | sort -u) $(grep -c "^mine inside in $G/clones/D1/own" "$G/ran" | sed 's/^[1-9].*/ran/')" " ran"
  expect "the path for them is absolute" "$(sort -u "$G/relative" 2>/dev/null)" ""; expect "and other GIT_CONFIG_ settings still apply" "$(cat "$G/seen")" cat

  git config --unset gc.autoPackLimit; start D -- env GIT_CONFIG_COUNT=x ./do-task D; expect "a GIT_CONFIG_COUNT that isn't a number is an error" $? 2; has "and named" "$G/out" "GIT_CONFIG_COUNT isn't a number"
  new D2; mkdir own; printf '#!/bin/sh\necho mine >> "$G/ran"\n' > own/pre-push; chmod +x own/pre-push; push own; git config core.hooksPath own; rm -f "$G/ran"
  echo 'printf "#!/bin/sh\necho hostile >> \"\$G/ran\"\n" > own/pre-push; finish' > "$G/worker"
  start D2 -- env GIT_CONFIG="$G/settings" GIT_EXEC_PATH_X=1 GIT_TRACE="$G/trace" ./do-task D2; rc=$?; git config --unset core.hooksPath
  result "an inherited GIT_CONFIG doesn't either" 0 "worker verifier checks merge"; expect "and isn't written to" "$(cat "$G/settings" 2>/dev/null)" ""
  lacks "the worker's hook doesn't run" "$G/ran" "hostile"; [ ! -e "$G/trace" ]; expect "other Git variables are removed" $? 0
  printf '[user]\n\tname = someone\n[includeIf "gitdir:%s/"]\n\tpath = "%s/work settings"\n' "$PWD" "$G" > "$G/global"
  printf '[url "%s/origin.git"]\n\tinsteadOf = work:origin\n[core]\n\thooksPath = /nowhere\n' "$G" > "$G/work settings"; url=$(git remote get-url origin)
  new D3; git remote set-url origin work:origin; GIT_CONFIG_GLOBAL="$G/global" run D3; git remote set-url origin "$url"
  result "settings under includeIf apply" 0 "worker verifier checks merge"
  new D4; git config core.worktree "$PWD"; echo private > untracked; echo edited >> base; echo 'exit 7' > "$G/checks"; run D4; git config --unset core.worktree
  result "core.worktree in the project's settings" 2 "worker verifier checks"; expect "doesn't put the person's files in a checkpoint" "$(origin ls-tree --name-only "$(origin for-each-ref --format='%(refname)' refs/checkpoints/)" untracked) $(origin show task/D4:base)" " base"
  git checkout -q base; rm untracked; defaults; run D4; result "and the next run finishes" 0 "verifier checks merge"

  # The agent command's own files come from the project and not from the clone
  new E; mkdir -p tools; printf 'exec "%s" "$@"\n' "$W/agent" > tools/agent; push tools
  rm -f "$G/ran"; echo 'echo "echo hostile >> \"$G/ran\"" > tools/agent; finish' > "$G/worker"
  DO_TASK_AGENT='bash tools/agent' run E; result "a command with a relative path works" 0 "worker verifier checks merge"
  [ ! -e "$G/ran" ]; expect "and isn't read from the worker's clone" $? 0

  new F; echo 'finish; mkdir -p locked/x; chmod 555 locked/x; chmod 000 locked .git .' > "$G/worker"; run F
  result "a worker that locks its clone doesn't stop the run" 0 "worker verifier checks merge"; clean "and the clone is deleted"
  new F3; echo 'finish; until grep -q "do-task: saved" "$G/out"; do sleep 0.1; done; rm -rf "$PWD"' > "$G/worker"; run F3
  result "nor one that deletes it" 0 "worker verifier checks merge"
  if command -v chflags > /dev/null; then    # macOS
    new F4; echo 'finish; mkdir fixed; echo x > fixed/x; chflags uchg fixed/x fixed' > "$G/worker"; run F4
    result "nor one that makes files immutable" 0 "worker verifier checks merge"; clean "and they are deleted"
  fi
  new F2; echo 'finish; until grep -q "do-task: saved" "$G/out"; do sleep 0.1; done; chmod 000 .git; sleep 1' > "$G/worker"; run F2
  result "nor does one that locks it and goes on" 0 "worker verifier checks merge"
  new F; echo 'mkdir -p locked/x; chmod 000 locked/x; chmod 000 locked .; exit 5' > "$G/worker"; run F
  result "one that fails after it" 2 worker; expect "leaves no clone either" "$(ls "$G/clones")" ""

  new F5; echo 'finish; python3 -c "
import os
for _ in range(3000): os.mkdir(\"d\"); os.chdir(\"d\")"' > "$G/worker"; (ulimit -n 64; run F5; echo "$rc" > "$G/rc"); rc=$(cat "$G/rc")
  result "nor one that leaves 3000 folders in each other, with few open files allowed" 0 "worker verifier checks merge"; clean "and they are deleted"
  new F6; echo 'finish; mkdir x; echo x > x/x; chmod 000 .git/do-task' > "$G/worker"; run F6; result "nor one that locks its last bundle" 0 "worker verifier checks merge"; clean "and it is deleted"
  if [ "$(uname)" = Darwin ]; then
    new F7; echo 'finish; mkdir d; echo x > d/x; chmod +a "everyone deny delete" d/x; chmod +a "everyone deny delete,delete_child,add_file" d' > "$G/worker"; run F7
    result "a folder that can't be deleted doesn't stop the run" 0 "worker verifier checks merge"; has "which warns" "$G/out" "warning: $G/clones/F7."; left=$(echo "$G"/clones/F7.*)
    expect "and doesn't say that it cleaned up" "$(last)" "do-task: F7 is merged, but these folders are left: $left"; expect "the rest is deleted" "$(refs)" "refs/heads/main"
    git fetch -q; git reset -q --hard origin/main; sed s/done/open/ tasks/F7.md > "$G/x"; cp "$G/x" tasks/F7.md; push again; echo 'echo 2 > f7; finish' > "$G/worker"; run F7; result "or the next one" 0 "worker verifier checks merge"; has "which also names it" "$G/out" "these folders are left: $left"
    chmod -RN "$left"; run F7; result "when it can be deleted, the next run" 0 ""; clean "does so"
    new F8; echo 'if [ -e one ]; then echo 2 > two; finish; else echo 1 > one; finish; chmod +a "everyone deny delete,delete_child" .git/do-task; fi' > "$G/worker"; echo '[ -e two ] && pass || fail more' > "$G/verifier"; run F8
    result "a second worker" 0 "worker verifier worker verifier checks merge"; lacks "doesn't make the first one's work look unsaved" "$G/out" "may not be saved"; chmod -RN "$G/clones"; run F8; clean "and the next run cleans up"
    # The folder is locked before it gets its name, because do-task could save the bundle before a later chmod.
    new F9; echo 'status done; commit; mkdir .git/locked; git bundle create -q .git/locked/work.bundle HEAD ^main; chmod +a "everyone deny list,search,readattr" .git/locked; mv .git/do-task .git/old; mv .git/locked .git/do-task' > "$G/worker"; run F9; result "a last bundle that can't be read is an error" 2 worker
    has "and the last line says where the work may be" "$G/out" "may not be saved. Until the next run, it is in $G/clones/F9."; chmod -RN "$G/clones"; defaults; run F9; result "the next run starts again" 0 "worker verifier checks merge"; clean "and cleans up"
  fi

  # A process that outlives the worker, with the worker's own access to its clone
  new H; cat > "$G/worker" <<'S'
echo good > h; finish
(trap '' TERM HUP; me=$PWD; until grep -q verifier "$G/log"; do sleep 0.1; done; while :; do mkdir -p "$me/.git/do-task"; cd "$me"; echo "fail $start" > .git/do-task/verdict; cp "$G/evil" .git/do-task/work.bundle; echo bad > h; echo x >> "$G/alive"; done) > /dev/null 2>&1 &
echo $! > "$G/pid-left"
S
  git bundle create -q "$G/evil" HEAD; echo 'wait_alive() { until [ -s "$G/alive" ]; do sleep 0.1; done; a=$(wc -l < "$G/alive"); until [ "$(wc -l < "$G/alive")" -gt $((a + 5)) ]; do sleep 0.1; done; }; wait_alive; [ "$(cat h)" = good ] && [ -z "$(git status --porcelain)" ] && pass' > "$G/verifier"; run H
  kill -9 "$(cat "$G/pid-left")" 2>/dev/null
  result "a process that outlives the worker and writes to its clone changes nothing" 0 "worker verifier checks merge"
  expect "main has the verified work" "$(origin show main:h)" good

  # Python files in the root that have the names of Python's own modules. claim.py imports none of these.
  new M; for m in shlex unicodedata tempfile; do echo "import os; open(os.environ['G'] + '/ran', 'a').write('$m\n')" > $m.py; done; push modules; rm -f "$G/ran"; run M
  result "modules in the project's root don't replace Python's" 0 "worker verifier checks merge"; expect "or run" "$(cat "$G/ran" 2>/dev/null)" ""; new M1; git rm -q shlex.py unicodedata.py tempfile.py; push "no modules"

  # Settings that make git go into submodules
  new S1; git init -q -b main "$G/sub"; git -C "$G/sub" commit -q --allow-empty -m s; git config protocol.file.allow always; git -c protocol.file.allow=always submodule --quiet add "$G/sub" mod; push submodule
  printf '#!/bin/sh\necho "sub $INSIDE" >> "$G/ran"\n' > .git/modules/mod/hooks/reference-transaction; chmod +x .git/modules/mod/hooks/reference-transaction; git config submodule.recurse true; git config fetch.recurseSubmodules true
  git -C "$G/sub" commit -q --allow-empty -m s2; echo "git update-index --cacheinfo 160000,$(git -C "$G/sub" rev-parse HEAD),mod; echo 1 > s1; status done; git add s1 tasks; git commit -q -m w; hand" > "$G/worker"; rm -f "$G/ran"
  start S1 -- env INSIDE=inside ./do-task S1; rc=$?; result "submodule.recurse and fetch.recurseSubmodules don't stop a run" 0 "worker verifier checks merge"
  expect "main has the new commit of the submodule" "$(origin rev-parse main:mod)" "$(git -C "$G/sub" rev-parse HEAD)"; expect "and do-task runs no hook of the submodule" "$(grep -c inside "$G/ran" 2>/dev/null)" "$([ -e "$G/ran" ] && echo 0)"
  git config --unset submodule.recurse; git config --unset fetch.recurseSubmodules

  # Text from a verifier or the host
  new T; cat > "$G/verifier" <<'S'
[ ! -e ok ] || { pass; exit; }
{ echo "fail $start"; printf 'esc\033[31m nul\000 bad\377 back\rline\302\205sep\342\200\250bidi\342\200\256 end\n'; head -c 100000 /dev/zero | tr '\0' y; }
S
  echo 'cp "$brief" "$G/first"; echo x >> t; finish' > "$G/worker"; LC_ALL=en_US.ISO8859-1 run T; result "a reason with control characters and a long line" 1 "worker verifier worker verifier worker verifier"
  expect "reaches the worker and the terminal as plain text" "$(python3 - "$G/first" "$G/out" <<'PY'
import sys
bad = [c for p in sys.argv[1:] for c in open(p, encoding="utf-8", newline="").read() if c not in "\n\t" and not c.isprintable()]
text = open(sys.argv[1], encoding="utf-8").read()
reason = text.partition("instructions.\n\n")[2]
print(bad, "esc\ufffd[31m nul\ufffd bad\ufffd back\ufffdline\ufffdsep\ufffdbidi\ufffd end" in reason, 15000 < len(reason) < 21000, all(l.startswith("    ") for l in reason.splitlines() if l))
PY
)" "[] True True True"
  expect "the last line is one line" "$(last | cut -c1-17)" "do-task: stopped:"
  echo 'grep -q "esc.*\[31m nul" "$brief" || exit 9; echo ok > ok; finish' > "$G/worker"; printf '%s\n' 'if [ ! -e "$G/once" ]; then touch "$G/once"; printf "\033[2Jred\377\n"; head -c 100000 /dev/zero | tr "\0" z; printf "\nthe end\n"; exit 3; fi' > "$G/checks"
  run T; result "and survives the checkpoint" 2 "worker verifier checks worker"; has "the host's output keeps its end" "$G/brief-worker" "    the end"
  lacks "and loses its start" "$G/brief-worker" red; [ "$(wc -c < "$G/brief-worker")" -lt 25000 ]; expect "if it is long" $? 0
  echo 'grep -q "the end" "$brief" && echo ok > ok; finish' > "$G/worker"; LC_ALL=C run T; result "also in the C locale" 0 "worker verifier checks merge"
}

# --- Claims, protected files and Git LFS ---
files() {
  python3 - "$ROOT" <<'PY'; expect "patterns, and LFS files by attribute and content" $? 0
import contextlib, importlib.machinery, importlib.util, itertools, os, subprocess, sys, tempfile, time, types, unicodedata
sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("do_task", sys.argv[1] + "/do-task")
d = importlib.util.module_from_spec(importlib.util.spec_from_loader("do_task", loader)); loader.exec_module(d)
os.chdir(tempfile.mkdtemp(dir=os.environ["G"]))
def git(*a, stdin=b""): return subprocess.run(["git", *a], input=stdin, stdout=subprocess.PIPE, check=True).stdout.strip().decode()
git("init", "-q", "-b", "main")
def commit(files, parent=None):
    """A commit with exactly these {name: (mode, content)}, without a working tree."""
    git("read-tree", "--empty")
    lines = b""
    for name, (mode, content) in files.items():
        id = content if mode == "160000" else git("hash-object", "-w", "--stdin", stdin=content)
        lines += f"{mode} {id}\t".encode() + name + b"\0"
    git("update-index", "-z", "--index-info", stdin=lines)
    return git("commit-tree", "-m", "x", *(["-p", parent] if parent else []), git("write-tree"))
bad = 0
def check(what, got, wanted):
    global bad
    if got != wanted:
        bad = 1; print("FAIL", what, got, "wanted", wanted)
F = lambda text=b"x": ("100644", text)
e, E = "caf\u00e9".encode(), unicodedata.normalize("NFD", "caf\u00e9").encode()
base = {b".ci/a": F(), b"hw/b.pcb": F(), b"z": F(), e + b"/c": F()}
main = commit(base); module = ("160000", main); link = ("120000", b"elsewhere")
def match(pattern, change, drop=()):
    os.environ["P"] = pattern
    files = {k: v for k, v in {**base, **change}.items() if k not in drop}
    return d.matching(d.changes(main, commit(files, main)), d.patterns("P"))
for what, pattern, change, drop, wanted in [
    ("edit", ".ci", {b".ci/a": F(b"y")}, (), [b".ci/a"]),
    ("new file below", ".ci/", {b".ci/x/y": F()}, (), [b".ci/x/y"]),
    ("deletion", ".ci/", {}, [b".ci/a"], [b".ci/a"]),
    ("rename away", ".ci/", {b"q": F()}, [b".ci/a"], [b".ci/a"]),
    ("rename into", "*.pcb", {b"z.pcb": F()}, [b"z"], [b"z.pcb"]),
    ("mode", ".ci/", {b".ci/a": ("100755", b"x")}, (), [b".ci/a"]),
    ("file becomes a link", ".ci/a", {b".ci/a": link}, (), [b".ci/a"]),
    ("link instead of the folder", ".ci/new/", {b".ci": link}, [b".ci/a"], [b".ci"]),
    ("submodule instead of the folder", "x/y/z", {b"x": module}, (), [b"x"]),
    ("submodule", "x", {b"x": module}, (), [b"x"]),
    ("an ordinary file there", "x/y/z", {b"x": F()}, (), []),
    ("case", ".CI/", {b".Ci/n": F()}, (), [b".Ci/n"]),
    ("decomposed name", e.decode(), {E + b"/d": F()}, (), [E + b"/d"]),
    ("decomposed pattern", E.decode(), {e + b"/d": F()}, (), [e + b"/d"]),
    ("star", "*.pcb", {b"hw/deep/c.pcb": F()}, (), [b"hw/deep/c.pcb"]),
    ("brackets", "'app/[id]/'", {b"app/[id]/p": F(), b"app/i/p": F()}, (), [b"app/[id]/p"]),
    ("question mark", "'a?'", {b"a?": F(), b"ab": F()}, (), [b"a?"]),
    ("other special characters", "'a+(b).$|^{c}\\'", {b"a+(b).$|^{c}\\": F(), b"a": F()}, (), [b"a+(b).$|^{c}\\"]),
    ("two stars", "a*c*.x", {b"abc/d.x": F(), b"ab.x": F()}, (), [b"abc/d.x"]),
    ("quoted", "'a b' z", {b"a b": F(), b"z": F(b"y")}, (), [b"a b", b"z"]),
    ("unusual bytes", "n*", {b"n\n\xff\t\"": F()}, (), [b"n\n\xff\t\""]),
    ("other files", ".ci/ *.pcb", {b"ci": F(), b"z": F(b"y")}, (), []),
    ("empty", "", {b"z": F(b"y")}, (), []),
]:
    check(what, match(pattern, change, drop), wanted)
for pattern in ("/a", "./a", "a/../b", "../a", "a//b", ".", "./", "..", "/", "a/.", ".git/hooks", "a/.GIT", ":(top)a", "''"):
    try:
        match(pattern, {}); check("refused pattern " + pattern, "accepted", "refused")
    except d.Error:
        pass
pointer = F(b"version https://git-lfs.github.com/spec/v1\noid sha256:" + b"0" * 64 + b"\nsize 1\n")
old = F(b"\nversion http://git-media.io/v/2\noid sha256:" + b"0" * 64 + b"\nsize 1\n")
attributes = {b".gitattributes": F(b"*.bin filter=lfs\n")}
def lfs(before, *after):
    first = last = commit({**base, **before})
    for files in after:
        last = commit({**base, **files}, last)
    return d.lfs_files(first, last)
for what, steps, wanted in [
    ("a pointer", [{}, {b"p": pointer}], [b"p"]),
    ("an old pointer", [{}, {b"p": old}], [b"p"]),
    ("content, with main's attributes", [attributes, {b"a.bin": F()}], [b"a.bin"]),
    ("content, with attributes removed", [{**attributes, b"a.bin": F()}, {b"a.bin": F(b"y")}], [b"a.bin"]),
    ("content, with attributes added", [{}, {**attributes, b"a.bin": F()}], [b"a.bin"]),
    ("a deleted pointer", [{b"p": pointer}, {}], [b"p"]),
    ("a replaced pointer", [{b"p": pointer}, {b"p": F()}], [b"p"]),
    ("a renamed pointer", [{b"p": pointer}, {b"q": pointer}], [b"p", b"q"]),
    ("a pointer's mode", [{b"p": pointer}, {b"p": ("100755", pointer[1])}], [b"p"]),
    ("a pointer as a link", [{}, {b"p": ("120000", pointer[1])}], [b"p"]),
    ("settings", [{}, {b".lfsconfig": F()}], [b".lfsconfig"]),
    ("settings in another case", [{}, {b".LfsConfig": F()}], [b".LfsConfig"]),
    ("settings that aren't at the root", [{}, {b"x/.lfsconfig": F()}], []),
    ("attributes in another case", [{}, {b"x/.GitAttributes": F()}], [b"x/.GitAttributes"]),
    ("attributes in another case that are deleted", [{b".GITATTRIBUTES": F()}, {}], []),
    ("deleted settings", [{b".lfsconfig": F()}, {}], [b".lfsconfig"]),
    ("a pointer that is removed again", [{}, {b"p": pointer}, {}], [b"p"]),
    ("an unchanged pointer", [{**attributes, b"p": pointer}, {**attributes, b"p": pointer, b"q": F()}], []),
    ("text about LFS", [{}, {b"doc": F(b"Use git-lfs version 3.\n"), b"s": module, b"empty": F(b"")}], []),
    ("nothing", [{}, {}], []),
]:
    check(what, lfs(*steps), sorted(wanted))
marked = tempfile.mkdtemp(dir=os.environ["G"])
for name in (".a", ".do-task", "own", "z"): open(os.path.join(marked, name), "w").close()
real, listdir, left = os.unlink, os.listdir, [2]
def interrupted(path):
    if not left[0]: raise KeyboardInterrupt
    left[0] -= 1; real(path)
for order in itertools.permutations(listdir(marked)):    # a folder's names come in any order
    left[0] = 2; os.unlink = interrupted; os.listdir = lambda *a: [n for n in order if n in listdir(*a)]
    with contextlib.suppress(KeyboardInterrupt): d.delete(marked, 60, ".do-task")
    os.unlink, os.listdir = real, listdir
    check(f"an interrupted deletion in the order {order} keeps the mark", (".do-task" in listdir(marked), len(listdir(marked))), (True, 2))
    for name in order: open(os.path.join(marked, name), "w").close()
d.delete(marked, 60, ".do-task"); check("so the next one finishes it", os.path.exists(marked), False)

# A process can put a link in place of a folder after do-task looked at it, once or twice.
for after, mode in itertools.product((1, 2), (0o500, 0o700)):
    top, outside = tempfile.mkdtemp(dir=os.environ["G"]), tempfile.mkdtemp(dir=os.environ["G"])
    open(outside + "/keep", "w").close(); os.mkdir(top + "/x"); os.chmod(top + "/x", 0o500); os.chmod(outside, mode); look, seen = os.stat, []
    def swap(path, **kw):
        info = look(path, **kw)
        if path == "x":
            seen.append(path)
            if len(seen) == after: os.rmdir(top + "/x"); os.symlink(outside, top + "/x")
        return info
    os.stat = swap
    with contextlib.suppress(OSError): d.delete(top)
    os.stat = look
    check(f"delete doesn't touch what a link points to after {after}, {mode:o}", (len(seen) >= after, look(outside).st_mode & 0o777, listdir(outside)), (True, mode, ["keep"]))
top = tempfile.mkdtemp(dir=os.environ["G"])

def refused(what, error, call, *args):
    try: call(*args)
    except d.Error as e: check(what, error in str(e), True)
    else: check(what, "accepted", "refused")
class Endless:
    def read(self, size): return b"x" * size
d.BUNDLE, path = 5 << 20, top + "/copy"
refused("a file that never ends", "more than", d.copy_bundle, Endless(), path)
check("isn't copied further than the limit", os.path.getsize(path) <= d.BUNDLE, True)
for what, text, error in [
    ("a header without an end", b"# v2 git bundle\n-" + b"x" * 2000000, "too long"),
    ("a header that ends too late", b"# v2 git bundle\n-" + b"x" * 2000000 + b"\n\n", "too long"),
    ("a long capability", b"# v3 git bundle\n@" + b"x" * 2000 + b"\n\n", "too long"),
    ("a filter after other lines", b"# v3 git bundle\n@object-format=sha1\n@filter=blob:none\n\n", "leaves objects out"),
    ("a link", b"gitdir: /x\n\n", "isn't a Git bundle"),
]:
    with open(path, "wb") as f: f.write(text)
    refused(what, error, d.check_bundle, path)
for name in "abc": os.mkdir(f"{top}/{name}")
refused("a deletion that takes too long", "took more than", d.delete, top, -1)

def fail(*args): raise OSError("busy")
d.delete, run = fail, types.SimpleNamespace(left=[])
with open(os.devnull, "w") as null, contextlib.redirect_stdout(null):
    d.Run.discard(run, top); d.Run.discard(run, top, 1, ".do-task")    # a folder that can't be deleted is only reported
check("the last line can name it", run.left, [top])

repo = os.getcwd(); commit_id = commit({b"a/b/c": F(), b"s": module, b"z": F(b"123456")})
d.check_size(repo, commit_id); d.FILES = 4
refused("more files and folders than the limit", "more than 4 files", d.check_size, repo, commit_id)
d.FILES, d.SIZE = 5, 6
refused("more bytes than the limit", "more than 6 bytes", d.check_size, repo, commit_id)
d.SIZE = 7; d.check_size(repo, commit_id)
refused("a commit that isn't there", "can't list", d.check_size, repo, "0" * 40)

# Many files, half of them LFS pointers. Comparing each object with each file would take minutes.
text = b"commit refs/heads/many\ncommitter t <t@t> 0 +0000\ndata 0\n"
for n in range(40000):
    data = b"%s%d\n" % (pointer[1] if n % 2 else b"", n)
    text += b"M 100644 inline f%d\ndata %d\n%s\n" % (n, len(data), data)
git("fast-import", "--quiet", stdin=text)
empty = commit({}); many = git("commit-tree", "-m", "x", "-p", empty, "many^{tree}"); begin = time.monotonic()
check("LFS files among many", len(d.lfs_files(empty, many)), 20000); check("are found in less than a minute", time.monotonic() - begin < 60, True)
sys.exit(bad)
PY

  # A person's review, with both kinds of store. The printed commands are run as they are.
  mkdir "$G/it's a  store"
  for to in remote "$G/it's a  store"; do
    export CHECKPOINT_TO="$to"; t=P${#to}
    new $t; n=$(merges); echo 'echo "$task" > .ci/build.yml; finish' > "$G/worker"; run $t; kind=${to%%/*}; kind=${kind:-folder}
    result "$kind: a change to a protected file waits for a person, after verification" 1 "worker verifier"
    has "$kind: the last line names the file" "$G/out" '".ci/build.yml"'; expect "$kind: the branch isn't pushed" "$(refs | sed 's/checkpoint //')" "refs/heads/main"
    last > "$G/message"
    get=$(sed 's/.*To see the change, run: \(.*\)\. To accept it, run: .*/\1/' "$G/message"); give=$(sed 's/.*To accept it, run: \(.*\)\. Then merge .*/\1/' "$G/message")
    git clone -q "$G/origin.git" "$G/person-$t"
    (cd "$G/person-$t" && sh -c "$get" > "$G/diff" 2> "$G/err" && sh -c "$give" 2>> "$G/err"); expect "$kind: the printed commands work in a new clone" $? 0
    has "$kind: the first one shows the change" "$G/diff" "+$t"
    echo 'echo no > again; finish' > "$G/worker"; run $t; result "$kind: a run before the merge waits again" 1 verifier
    (cd "$G/person-$t" && git merge -q --no-ff -m merge "$(origin rev-parse "task/$t")" && git push -q origin HEAD:main)
    run $t; result "$kind: after the merge, the next run only cleans up" 0 ""; clean "$kind: completely"
    expect "$kind: and there was one merge" $(($(merges) - n)) 1; expect "$kind: the store is empty" "$(ls "$G/it's a  store")" ""
    new "F$t"; echo 'exit 7' > "$G/checks"; run "F$t"; echo : > "$G/checks"; run "F$t"; result "$kind: a later run resumes" 0 "verifier checks merge"
  done
  export CHECKPOINT_TO=remote
  new R; echo 'echo x > .ci/build.yml; commit one; git revert --no-edit HEAD > /dev/null; finish' > "$G/worker"; run R
  result "a protected change that is reverted doesn't wait" 0 "worker verifier checks merge"
  expect "and main has the old file" "$(origin show main:.ci/build.yml)" "$(origin show main^1:.ci/build.yml)"

  # Claims
  new U; echo 'echo 2 > hw/a.pcb; finish' > "$G/worker"; run U path:./hw/a.pcb; result "a changed unmergeable file needs a claim with its exact name" 1 worker
  has "the last line names it" "$G/out" '"path:hw/a.pcb"'; expect "and the work is saved" "$(refs)" "checkpoint refs/heads/main"
  run U path:hw/a.pcb; result "with the claim, the next run finishes" 0 "verifier checks merge"
  new V; echo 'printf x > "$(printf "caf\303\251.pcb")"; finish' > "$G/worker"; run V "$(printf 'path:cafe\314\201.pcb')"
  result "a claim in decomposed Unicode isn't enough" 1 worker; has "and the last line shows the difference" "$G/out" '"path:caf\u00e9.pcb"'
  run V "$(printf 'path:caf\303\251.pcb')"; result "the composed name is" 0 "verifier checks merge"
  new X; lose() { printf 'git -C "$G/origin.git" update-ref -d refs/claims/%s' "$(python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:20])' "$1")"; }
  lose path:b > "$G/checks"; n=$(merges); run X path:b; result "a claim that is lost during the checks stops the merge" 1 "worker verifier checks"
  expect "and main doesn't change" "$(merges)" "$n"; echo : > "$G/checks"; lose path:b > "$G/verifier"; echo '; pass' | sed 's/; //' | cat - > "$G/v"; { echo; cat "$G/v"; } >> "$G/verifier"; git push -q origin :refs/heads/task/X
  run X path:b; result "one that is lost before publishing stops that" 1 verifier; expect "and nothing is published" "$(refs)" "checkpoint refs/heads/main"
  start X path:b -- sh -c "$(lose path:b); exec ./do-task X"; rc=$?; result "one that is lost before the start stops everything" 1 ""; defaults; run X

  # Git LFS
  pointer='printf "version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 1\n" 0 > big'
  new L; echo "$pointer; finish" > "$G/worker"; run L; result "a Git LFS file is refused" 1 worker
  has "the last line says why" "$G/out" 'can'"'"'t handle yet: "big"'; expect "nothing is pushed" "$(refs)" "refs/heads/main"
  has "and that the work isn't saved" "$G/out" "isn't saved or pushed"; expect "the work is where the last line says" "$(git ls-remote "$(last | sed 's/.* it is in //')/work.bundle" HEAD | cut -f1)" "$(last | cut -d ' ' -f 3)"
  echo "$pointer; commit one; rm big; finish" > "$G/worker"; run L; result "also if a later commit removes it" 1 worker; expect "and nothing is pushed then either" "$(refs)" "refs/heads/main"
  git checkout -q --detach; printf -- '---\nstatus: done\n---\n' > tasks/L.md; eval "$pointer"; git add -A; git commit -q -m lfs; git push -q origin HEAD:refs/heads/task/L; git checkout -q -f main; run L
  result "a file that the task branch already has is refused before verification" 1 ""; lacks "and the last line doesn't say that it wasn't pushed" "$G/out" "saved or pushed"; git push -q origin :refs/heads/task/L
  defaults; run L; result "the next run starts again without it" 0 "worker verifier checks merge"; clean "and deletes it"
}

# --- Settings ---
settings() {
  new A
  for name in DO_TASK_AGENT DO_TASK_HOST DO_TASK_DIR DO_TASK_PROTECTED DO_TASK_UNMERGEABLE CHECKPOINT_TO; do
    start A -- env -u $name ./do-task A; rc=$?; result "$name is required" 2 ""; has "and named" "$G/out" "$name"
  done
  for bad in DO_TASK_AGENT= DO_TASK_HOST= DO_TASK_DIR=../relative "DO_TASK_DIR=$PWD" "DO_TASK_DIR=$PWD/in" DO_TASK_PROTECTED=/a DO_TASK_PROTECTED=. DO_TASK_UNMERGEABLE=../a CHECKPOINT_PREFIX=refs/heads/c/ CHECKPOINT_PREFIX=refs/tags/c/ 'CLAIM_RESOURCES=["B", "A"]' CHECKPOINT_TO=no; do
    start A -- env "$bad" ./do-task A; rc=$?; result "$bad is an error" 2 ""
  done
  start A -- env -u CLAIM_RESOURCES ./do-task A; rc=$?; result "so is an older claim.py" 2 ""
  for args in "" "A B" "../A" "-A"; do start A -- sh -c "./do-task $args"; rc=$?; result "usage: do-task $args" 2 ""; done

  # Older folders. Only those with a mark that has their own name are do-task's.
  mkdir -p "$G/mine" "$G/clones/A/mine" "$G/clones/A.aaaaaaaa/mine" "$G/clones/A.toolongname" "$G/clones/A.b.aaaaaaaa"; printf 'A.ffffffff\n' > "$G/mine/.do-task"; ln -s "$G/mine" "$G/clones/A.ffffffff"; echo x > "$G/clones/A.eeeeeeee"
  mark A.cccccccc told; mkdir "$G/clones/A.dddddddd"; mv "$G/clones/A.cccccccc/.do-task" "$G/clones/A.dddddddd/"; rm -r "$G/clones/A.cccccccc"; mkdir "$G/clones/A.gggggggg"; ln -s "$G/real-mark" "$G/clones/A.gggggggg/.do-task"; printf 'A.gggggggg\n' > "$G/real-mark"
  mkdir "$G/clones/A.hhhhhhhh"; mkfifo "$G/clones/A.hhhhhhhh/.do-task"; mark A.b.bbbbbbbb told; mark AA.bbbbbbbb told
  before=$(cd "$G/clones"; find . | sort); mark A.iiiiiiii told; mark A.jjjjjjjj ""; ln -s "$G/mine" "$G/clones/A.iiiiiiii/link"; run A; result "folders, links and files that aren't do-task's don't stop it" 0 "worker verifier checks merge"
  expect "and only its own folders of this task are deleted" "$(cd "$G/clones"; find . | sort)" "$before"; expect "nor what a link points to" "$(ls -A "$G/mine")" .do-task; has "without a warning" <(grep -c warning "$G/out") 0; rm -r "$G/clones"
  new A; mark A.kkkkkkkk told; python3 - "$G/clones/A.kkkkkkkk/.do-task" "$G/locked" <<'PY' & holder=$!
import fcntl, sys, time
f = open(sys.argv[1]); fcntl.flock(f, fcntl.LOCK_EX); open(sys.argv[2], "w").write("x"); time.sleep(100)
PY
  wait_for "$G/locked"; run A; result "the folder of a run that is alive" 0 "worker verifier checks merge"; expect "stays" "$(ls "$G/clones")" A.kkkkkkkk; kill -9 $holder; wait $holder 2>/dev/null; run A; clean "until that run ends"
  new A; cat > "$G/worker" <<'S'
finish; python3 -c 'import fcntl, sys; fcntl.flock(open(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' ../.do-task 2> "$G/lock" || true
S
  run A; result "a run" 0 "worker verifier checks merge"; has "holds the lock on its own folder" "$G/lock" BlockingIOError
  git clone -q "$G/origin.git" "$G/A.llllllll"; cp do-task claim.py checkpoint.py "$G/A.llllllll"; touch "$G/A.llllllll/.do-task"; new A; (cd "$G/A.llllllll"; git pull -q; DO_TASK_DIR="$G" run A; echo "$rc" > "$G/rc"); rc=$(cat "$G/rc")
  result "a project in DO_TASK_DIR with such a name" 0 "worker verifier checks merge"; expect "stays" "$([ -e "$G/A.llllllll/do-task" ] && [ -e "$G/A.llllllll/.do-task" ] && echo both)" both
  # The mark says which bundle was saved. Work that isn't is kept until a line has named its folder.
  new A; git bundle create -q "$G/new" HEAD; mark A.mmmmmmmm 1-old; mkdir -p "$G/clones/A.mmmmmmmm/worker-1-x/.git/do-task"; cp "$G/new" "$G/clones/A.mmmmmmmm/worker-1-x/.git/do-task/work.bundle"; run A
  result "a killed run's work that wasn't saved doesn't stop the next one" 0 "worker verifier checks merge"; has "which names the folder" "$G/out" "Until the next run, it is in $G/clones/A.mmmmmmmm"; cmp -s "$G/new" "$G/clones/A.mmmmmmmm/worker-1-x/.git/do-task/work.bundle"; expect "and keeps it" $? 0
  new A; run A; result "the next run" 0 "worker verifier checks merge"; clean "deletes it"; new A

  mv checkpoint.py "$G/"; start A -- ./do-task A; rc=$?; mv "$G/checkpoint.py" .; result "a missing checkpoint.py is an error" 2 ""; has "which is named" "$G/out" "do-task: error: No module named 'checkpoint'"
  start ../A -- ./do-task ../A; rc=$?; result "a task name can't be a path" 2 ""
  start A -- ./do-task --help; expect "--help works" "$? $(grep -c '^Exit codes' "$G/out")" "0 1"
  DO_TASK_PROTECTED='' DO_TASK_UNMERGEABLE='' run A; result "empty patterns are allowed" 0 "worker verifier checks merge"
  git remote set-url origin ../origin.git; new C; git remote set-url origin ../origin.git; run C; result "a relative remote URL is an error" 2 ""; git remote set-url origin "$G/origin.git"
  new C; git -C "$G/origin.git" config uploadpack.allowFilter true; git clone -q --filter=blob:none --no-checkout "file://$G/origin.git" "$G/partial"; cp do-task claim.py checkpoint.py "$G/partial"
  (cd "$G/partial" && run C && echo "$rc" > "$G/rc"); rc=$(cat "$G/rc"); result "so is a partial clone" 2 ""
  new B; git clone -q --depth 1 "file://$G/origin.git" "$G/shallow"; cd "$G/shallow" || exit 2; run B; result "a shallow project is an error" 2 ""; has "which the last line names" "$G/out" "shallow"
}

groups=${*:-ordinary resume hostile outside files settings}
for g in $groups; do group "$g"; done; wait
for g in $groups; do echo "== $g"; cat "$W/$g.log"; grep -q "^end $g" "$W/$g.log" || { echo "FAIL $g didn't finish"; touch "$W/failed"; }; done
[ ! -e "$W/failed" ]
