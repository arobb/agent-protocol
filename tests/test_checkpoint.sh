#!/usr/bin/env bash
# Tests checkpoint.py against temporary local repositories.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export CLAIM="$ROOT/claim.py" CP="$ROOT/checkpoint.py" PYTHONDONTWRITEBYTECODE=1
unset CHECKPOINT_TO CHECKPOINT_PREFIX CLAIM_REMOTE CLAIM_PREFIX AGENT_ID GIT_LFS_SKIP_SMUDGE
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null    # an installed Git LFS would change the results
W=$(mktemp -d) || exit 2; export W
trap 'rm -rf "${W:?}"' EXIT
export TMPDIR="$W/tmp"; mkdir "$TMPDIR"
cd "$W" || exit 2
failed=0
as() { local id=$1; shift; AGENT_ID=$id python3 "$CLAIM" "$@" 2>/dev/null; }
cp_as() { local id=$1; shift; AGENT_ID=$id python3 "$CP" "$@" 2>"$W/err"; }
expect() { # name, actual, wanted
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got $2, wanted $3"; sed 's/^/     /' "$W/err"; failed=1; fi
}
commit() { git -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$1"; }
key() { python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:20])' "$1"; }
tip() { git -C "$W/$1" for-each-ref --format='%(objectname)' "$2"; }
files() { # name, mode and content of every file outside .git
  python3 - <<'PY'
import os
for d, dirs, names in os.walk("."):
    dirs[:] = sorted(x for x in dirs if x != ".git")
    for p in sorted(os.path.join(d, n) for n in names):
        link = os.path.islink(p)
        print(ascii(p), oct(os.lstat(p).st_mode), os.readlink(p) if link else open(p, "rb").read().hex())
PY
}
meta() { printf '{"status": "%s", "checks": [{"command": "make test", "exit_code": 2}, {"command": "make lint", "exit_code": null}], "known_failures": ["test_b"], "next_action": "fix test_b"}' "$1" > "$W/meta.json"; }

# new_remote <name> makes a bare remote with a main branch, and a clone called <name>-1
new_remote() {
  git init -q --bare -b main "$1.git"; git clone -q "$1.git" "$1-1" 2>/dev/null; cd "$1-1" || exit 2
  printf 'one\n' > kept; printf 'two\n' > deleted; printf 'three\nthree\nthree\n' > renamed
  printf '#!/bin/sh\n' > script; printf 'ignored\nforced\n' > .gitignore
  git add -A; commit base; git push -q origin HEAD:main; cd ..
}
# edit makes a local commit and every kind of unfinished change
edit() {
  echo local > committed; git add committed; commit "local work"
  echo changed >> kept; rm deleted; git mv renamed moved; chmod +x script
  printf '\0\377\r\n\001' > binary; ln -s kept link; mkdir -p "a dir"; echo new > "a dir/ünï"; echo x > "$(printf 'odd\nname')"
  echo staged > staged; git add staged; echo unstaged >> staged
  echo forced > forced; git add -f forced; echo secret > ignored
}

# Destination
meta "half done"; new_remote a; cd a-1 || exit 2; edit
X=$(as x claim T)
before=$(git ls-remote origin)
cp_as "$X" save T --meta "$W/meta.json" >/dev/null; expect "save fails when no destination is set" $? 2
CHECKPOINT_TO=folder cp_as "$X" save T --meta "$W/meta.json" >/dev/null; expect "a relative folder is refused" $? 2
mkdir inside; CHECKPOINT_TO=$PWD/inside cp_as "$X" save T --meta "$W/meta.json" >/dev/null
expect "a folder in the workspace is refused" $? 2; rmdir inside
CHECKPOINT_TO=remote CHECKPOINT_PREFIX=refs/claims/ cp_as "$X" save T --meta "$W/meta.json" >/dev/null
expect "the claims' namespace is refused" $? 2
[ "$(git ls-remote origin)" = "$before" ]; expect "and nothing is sent" $? 0
as "$X" release T

# The same tests run against each kind of destination.
state() { git rev-parse HEAD; git symbolic-ref HEAD; git for-each-ref; git hash-object --no-filters .git/index; files; }
common() { # name of remote
  local r=$1 main X Y Z id id2 was want before
  meta "half done"
  cd "$W/$r-1" || exit 2
  X=$(as x claim T); main=$(tip "$r.git" refs/heads/main)
  cp_as nobody save T --meta "$W/meta.json" >/dev/null; expect "$r: save needs a live claim" $? 1
  cp_as "$X" save T path:b --meta "$W/meta.json" >/dev/null; expect "$r: save needs every claim it names" $? 1
  echo '{"status": "x", "checks": [], "known_failures": []}' | cp_as "$X" save T --meta - >/dev/null
  expect "$r: save needs all of the metadata" $? 2
  was=$(state); want=$(files | grep -v "^'./ignored' ")
  id=$(cp_as "$X" save T --meta "$W/meta.json"); expect "$r: save" $? 0
  grep -q '"binary"' "$W/err" && ! grep -q ignored "$W/err"; expect "$r: save lists the untracked files" $? 0
  [ "$(state)" = "$was" ]; expect "$r: save leaves HEAD, refs, the index and files alone" $? 0
  cp_as - verify T "$id"; expect "$r: verify" $? 0
  as "$X" check T; expect "$r: save keeps the claim" $? 0

  # Lose the workspace. Only the remote, the destination and the task's name remain.
  as "$X" release T; cd "$W" || exit 2; rm -rf "./$r-1"; git clone -q "$r.git" "$r-2"; cd "$r-2" || exit 2
  id2=$(cp_as - list T | tail -n 1 | cut -f1); [ "$id2" = "$id" ]; expect "$r: a fresh clone finds the checkpoint" $? 0
  cp_as - show T "$id" | python3 -c '
import json, sys
m = json.load(sys.stdin)
assert m["status"] == "half done" and m["next_action"] == "fix test_b" and m["known_failures"] == ["test_b"]
assert m["checks"][0]["exit_code"] == 2 and m["checks"][1]["exit_code"] is None and m["format"] == 1
assert m["task"] == "T" and m["identity"] == sys.argv[1] and m["base"] == sys.argv[2] != m["head"]
' "$X" "$main"; expect "$r: show returns all of the metadata" $? 0
  cp_as nobody resume T "$id" >/dev/null; [ $? = 1 ] && grep -q "no live claim" "$W/err" && [ "$(git symbolic-ref --short HEAD)" = main ]
  expect "$r: resume needs a live claim" $? 0
  Y=$(as y claim T); touch dirt; cp_as "$Y" resume T "$id" >/dev/null; expect "$r: resume needs a clean tree" $? 2; rm dirt
  cp_as "$Y" resume T "$id" > "$W/out"; expect "$r: resume" $? 0
  grep -q "fix test_b" "$W/out" && grep -q "still at the checkpoint's base" "$W/err"
  expect "$r: resume prints the next action, and reports that main has not moved" $? 0
  [ "$(files)" = "$want" ]; expect "$r: every file is restored exactly, without the ignored one" $? 0
  [ "$(git log -1 --format=%s)" = "local work" ] && [ "$(git rev-parse main)" = "$main" ]
  expect "$r: the branch starts at the recorded head, and local main is unchanged" $? 0

  # A second checkpoint, after main has moved
  (git clone -q "$W/$r.git" "$W/$r-main" && cd "$W/$r-main" && commit moved && git push -q origin main) 2>/dev/null
  main=$(tip "$r.git" refs/heads/main); meta "nearly done"; echo more >> kept
  id2=$(cp_as "$Y" save T --meta "$W/meta.json"); expect "$r: save again" $? 0
  [ "$(cp_as - list T | cut -f1 | tr '\n' ' ')" = "$id $id2 " ]; expect "$r: list shows both, oldest first" $? 0
  [ "$(git log -1 --format=%P "$id2")" = "$(git rev-parse HEAD)" ]; expect "$r: a checkpoint's only parent is HEAD" $? 0
  git checkout -q -f main; git clean -qfd; cp_as "$Y" resume T "$id2" >/dev/null
  expect "$r: resume needs a new claim" $? 1
  none=0123456789012345678901234567890123456789
  cp_as "$Y" verify T $none; expect "$r: verify fails for a missing checkpoint" $? 1
  as "$Y" release T; Z=$(as z claim T)
  cp_as "$Z" resume T $none >/dev/null; [ $? = 1 ] && grep -q "last complete checkpoint is $id2" "$W/err"
  expect "$r: resume fails for a missing checkpoint, and names the last complete one" $? 0
  [ "$(git symbolic-ref --short HEAD)" = main ] && [ -z "$(git status --porcelain)" ]; expect "$r: and restores nothing" $? 0
  cp_as "$Z" resume T "$id" >/dev/null; [ $? = 0 ] && grep -q "$id2 is newer" "$W/err" && grep -q "main has moved" "$W/err"
  expect "$r: an older one can be chosen, and resume reports newer work and a moved main" $? 0
  [ "$(git symbolic-ref --short HEAD)" = "checkpoint-${id:0:12}-2" ]; expect "$r: resume picks a free branch name" $? 0

  # Stale workers
  before=$(cp_as - list T)
  cp_as "$Y" save T --meta "$W/meta.json" >/dev/null; expect "$r: a replaced worker can't save" $? 1
  cp_as "$Y" drop T; expect "$r: or drop" $? 1
  as "$Z" release T; Z=$(as z claim T --ttl 0.03); sleep 2.5
  cp_as "$Z" save T --meta "$W/meta.json" >/dev/null; expect "$r: an expired claim can't save" $? 1
  [ "$(cp_as - list T)" = "$before" ] && [ "$(tip "$r.git" refs/heads/main)" = "$main" ]
  expect "$r: main and the checkpoints are unchanged" $? 0
}

export CHECKPOINT_TO=remote
common a
Y=$(as y claim T); K=refs/checkpoints/$(key T)
refs() { git -C "$W/a.git" for-each-ref --format='%(refname) %(objectname)' "$K"; }
newest() { refs | tail -n 1 | cut -d' ' -f2; }
last=$(newest)

# Interruptions and races in remote mode
faulty() { local id=$1; shift; AGENT_ID=$id "$ROOT/tests/git_faults.sh" "$@" 2>"$W/err"; }
echo lost >> kept
faulty "$Y" drop python3 "$CP" save T --meta "$W/meta.json" >/dev/null; expect "a dropped upload is an error" $? 2
[ "$(newest)" = "$last" ] && cp_as - verify T "$last"; expect "and the last checkpoint is still complete" $? 0
printf '#!/bin/sh\necho $$ > "$W/hook"; touch "$W/pushing"; exec sleep 30\n' > "$W/stall"; chmod +x "$W/stall"
AGENT_ID=$Y "$ROOT/tests/git_faults.sh" before "$W/stall" python3 "$CP" save T --meta "$W/meta.json" >"$W/out" 2>/dev/null & pid=$!
for _ in $(seq 200); do [ -e "$W/pushing" ] && break; sleep 0.1; done
pkill -9 -P $pid; kill -9 "$(cat "$W/hook")"; wait $pid 2>/dev/null
[ ! -s "$W/out" ] && [ "$(newest)" = "$last" ] && cp_as - verify T "$last"
expect "a save killed during the upload leaves the last checkpoint complete" $? 0
id=$(faulty "$Y" lose-reply python3 "$CP" save T --meta "$W/meta.json"); expect "save succeeds when only the reply is lost" $? 0
[ "$(newest)" = "$id" ]; expect "and the remote has it" $? 0
out=$(faulty "$Y" cut-off python3 "$CP" save T --meta "$W/meta.json"); expect "save reports an error when it can't read the result" $? 2
[ -z "$out" ]; expect "and prints no id" $? 0
cat > "$W/takeover" <<'S'
#!/bin/sh
AGENT_ID=$OLD python3 "$CLAIM" release T
AGENT_ID=$(python3 "$CLAIM" claim T); export AGENT_ID
echo "$AGENT_ID" > "$W/new"; python3 "$CP" save T --meta "$W/meta.json" > "$W/newer"
S
chmod +x "$W/takeover"; export OLD=$Y; main=$(tip a.git refs/heads/main)
faulty "$Y" before "$W/takeover" python3 "$CP" save T --meta "$W/meta.json" >/dev/null; [ $? != 0 ]
expect "the remote refuses a save whose claim is lost during the push" $? 0
[ -s "$W/newer" ] && [ "$(newest)" = "$(cat "$W/newer")" ] && [ "$(tip a.git refs/heads/main)" = "$main" ]
expect "and the replacement's checkpoint and main are unchanged" $? 0
Y=$(cat "$W/new")
B=$(as b claim path:b); export B
printf '#!/bin/sh\nAGENT_ID=$B python3 "$CLAIM" release path:b\n' > "$W/lose-b"; chmod +x "$W/lose-b"
# One identity holds both claims, and loses the second one during the push.
as "$Y" release T; as "$B" release path:b
B=$(AGENT_ID=b python3 - <<'PY'
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CLAIM"]))
import claim as c
owner = c.identity("b")
assert c.take("T", owner, 1800)[0] and c.take("path:b", owner, 1800)[0]
print(owner)
PY
); was=$(refs)
faulty "$B" before "$W/lose-b" python3 "$CP" save T path:b --meta "$W/meta.json" >/dev/null; expect "a save is refused if any of its claims is lost during the push" $? 1
[ "$(refs)" = "$was" ]; expect "and adds no checkpoint" $? 0
Y=$B
printf '#!/bin/sh\ngrep -q refs/checkpoints/ && for r in $(git for-each-ref --format="%%(refname)" refs/checkpoints/ | tail -n 1); do git update-ref -d "$r"; done\n' > ../a.git/hooks/post-receive
chmod +x ../a.git/hooks/post-receive
out=$(cp_as "$Y" save T --meta "$W/meta.json"); [ $? = 2 ] && [ -z "$out" ] && grep -q "reading it back failed" "$W/err"
expect "save fails and prints no id if the checkpoint can't be read back" $? 0
rm ../a.git/hooks/post-receive

# A push that takes longer than git's usual limit, which is shortened here
printf '#!/bin/sh\ngrep -q refs/checkpoints/ && sleep 4\nexit 0\n' > ../a.git/hooks/pre-receive; chmod +x ../a.git/hooks/pre-receive
AGENT_ID=$Y python3 - >/dev/null 2>"$W/err" <<'PY'; expect "a slow upload can finish while the claim is live" $? 0
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CP"]))
import checkpoint as c
real = c.claim.git
c.claim.git = lambda *args, limit=2, **kw: real(*args, limit=limit, **kw)
sys.argv = ["checkpoint.py", "save", "T", "--meta", os.environ["W"] + "/meta.json"]
c.main()
PY
rm ../a.git/hooks/pre-receive

git tag -a -m t local-tag HEAD 2>/dev/null || git -c user.name=t -c user.email=t@t tag -a -m t local-tag HEAD
git config push.followTags true; cp_as "$Y" save T --meta "$W/meta.json" >/dev/null
[ $? = 0 ] && [ -z "$(git ls-remote --tags origin)" ]; expect "save sends no local tags" $? 0; git config --unset push.followTags

# A save doesn't change when the claim expires, so it can't shorten the harness's renewals.
expiry() { as - list | awk -F '\t' '$1 == "T" {printf "%d", $3}'; }
was=$(expiry); cp_as "$Y" save T --meta "$W/meta.json" >/dev/null; now=$(expiry)
[ $((now - was)) -le 1 ] && [ $((was - now)) -le 1 ]; expect "save keeps the claim's expiry" $? 0

# Corruption in remote mode. One bad checkpoint must not affect the others.
others_work() {
  cp_as - verify T "$good"; expect "an older checkpoint still passes verify" $? 0
  git stash -q -u; git checkout -q -f main; as "$Y" release T; Y=$(as y claim T)
  cp_as "$Y" resume T "$good" >/dev/null; expect "it can be resumed" $? 0
  id=$(cp_as "$Y" save T --meta "$W/meta.json") && cp_as - verify T "$id"; expect "and a new save works" $? 0
}
good=$(newest); echo unique > unique
junk=$(git -C ../a.git -c user.name=t -c user.email=t@t commit-tree -m junk "$good^{tree}")
git -C ../a.git update-ref "$K/9000000000000-$junk" "$junk"
cp_as - list T >/dev/null; expect "list fails when a checkpoint has no metadata" $? 1
cp_as - verify T "$junk"; [ $? = 1 ] && grep -q "last complete checkpoint is $good" "$W/err"; expect "verify fails and names the last complete one" $? 0
others_work
git -C ../a.git update-ref -d "$K/9000000000000-$junk"
good=$(newest); echo only-here > only-here; bad=$(cp_as "$Y" save T --meta "$W/meta.json")
blob=$(git rev-parse "$bad:only-here"); object=objects/${blob:0:2}/${blob:2}
mkdir "$W/packs"; mv ../a.git/objects/pack/* "$W/packs" 2>/dev/null
for p in "$W"/packs/*.pack; do [ -e "$p" ] && git -C ../a.git unpack-objects -q < "$p"; done
mv "../a.git/$object" "$W/blob"; expect "the test removes a file's content from the remote" $? 0
cp_as - verify T "$bad"; [ $? = 1 ] && grep -q "last complete checkpoint is $good" "$W/err"
expect "verify fails for it, although this clone has the content" $? 0
rm only-here; others_work; as "$Y" release T; Y=$(as y claim T)
git stash -q -u; cp_as "$Y" resume T "$bad" >/dev/null; expect "the damaged one can't be resumed" $? 1
mv "$W/blob" "../a.git/$object"; cp_as - verify T "$bad"; expect "verify passes once the content is back" $? 0

# An edit in the same second as the index write, with the same size
git checkout -q -f main; echo x=5 > kept; git add kept; commit five; echo x=6 > kept; sleep 1
id=$(cp_as "$Y" save T --meta "$W/meta.json"); [ "$(git show "$id:kept")" = x=6 ]; expect "save notices an edit made just after the index was written" $? 0

# Content that a commit can't hold
missing() { cp_as - show T "$1" | python3 -c 'import json, sys; print(*json.load(sys.stdin)["not_included"])'; }
printf '*.big filter=lfs\n' > .gitattributes; echo x > committed.big; git init -q sub; (cd sub && commit n); git init -q empty
printf '[submodule "sub"]\n\tpath = sub\n\turl = ./sub\n\tignore = all\n' > .gitmodules
git add -f .gitattributes .gitmodules committed.big sub 2>/dev/null; commit "LFS file and submodule"
echo x > new.big; git init -q " nested"; (cd " nested" && commit n)
git update-index --skip-worktree deleted; echo hidden > deleted; git update-index --assume-unchanged renamed; echo hidden >> renamed
echo rest > rest; echo ignored > ignored; git add -f ignored
id=$(cp_as "$Y" save T --meta "$W/meta.json"); expect "save keeps the rest when a commit can't hold everything" $? 0
grep -q '"committed.big"' "$W/err"; expect "and warns" $? 0
[ "$(missing "$id")" = " nested committed.big deleted empty new.big renamed sub" ]; expect "and lists what is missing" $? 0
[ "$(git show "$id:rest")" = rest ] && [ "$(git show "$id:deleted")" = two ]; expect "and has the other work" $? 0
as "$Y" release T; Y=$(as y claim T); git clone -q ../a.git ../a-3; cd ../a-3 || exit 2
# This filter fails for missing content unless it is told to skip it, as Git LFS does.
git config filter.lfs.required true; git config filter.lfs.smudge '[ -n "$GIT_LFS_SKIP_SMUDGE" ] && cat'; git config filter.lfs.clean cat
echo precious > ignored
cp_as "$Y" resume T "$id" >/dev/null; [ $? = 2 ] && grep -q '"ignored"' "$W/err" && [ "$(cat ignored)" = precious ] && [ "$(git symbolic-ref --short HEAD)" = main ]
expect "resume won't overwrite an ignored file, and names it" $? 0; rm ignored
cp_as "$Y" resume T "$id" >/dev/null; [ $? = 0 ] && grep -q '"committed.big"' "$W/err" && [ "$(cat rest)" = rest ]
expect "resume repeats the warning" $? 0
git checkout -q -f main; git sparse-checkout set --no-cone /kept; mkdir outside; echo o > outside/new; echo changed > script
id=$(cp_as "$Y" save T --meta "$W/meta.json"); [ $? = 0 ] && [ "$(git show "$id:outside/new" "$id:script")" = "$(printf 'o\nchanged')" ] && [ "$(git show "$id:renamed" | wc -l)" -eq 3 ]
expect "save includes changes outside a sparse checkout, and keeps files that aren't checked out" $? 0

# A git that fails, but leaves a helper writing to the scratch repository
mkdir "$W/lag"; cat > "$W/lag/git" <<S
#!/bin/sh
case " \$* " in *" fetch "*)
  (i=0; while [ \$i -lt 300 ]; do i=\$((i + 1)); mkdir -p "\$2/objects/pack"; : > "\$2/objects/pack/tmp_\$i"; done) >/dev/null 2>&1 &
  echo "fetch failed" >&2; exit 1;;
esac
exec "$(command -v git)" "\$@"
S
chmod +x "$W/lag/git"
bad=0; for i in 1 2 3 4 5; do PATH="$W/lag:$PATH" cp_as - verify T "$id" >/dev/null; grep -q "Directory not empty" "$W/err" && bad=$((bad + 1)); done
expect "a git helper that outlives git doesn't hide the result" $bad 0

mkdir "$W/tools"; cp "$CLAIM" "$CP" "$W/tools"
env -u PYTHONDONTWRITEBYTECODE python3 "$W/tools/checkpoint.py" list T >/dev/null 2>&1
[ "$(ls "$W/tools" | wc -l)" -eq 2 ]; expect "the tool leaves no cache folder beside itself" $? 0

O=$(as o claim U); other=$(cp_as "$O" save U --meta "$W/meta.json"); expect "another task can save" $? 0
cp_as "$Y" drop T; expect "drop" $? 0
cp_as - list T >/dev/null; expect "list fails when there are no checkpoints" $? 1
as "$Y" check T && cp_as - verify U "$other"; expect "drop keeps the claim and other tasks' checkpoints" $? 0
export CHECKPOINT_PREFIX=refs/heads/checkpoints/
id=$(cp_as "$Y" save T --meta "$W/meta.json") && cp_as - verify T "$id"; expect "checkpoints can live under refs/heads" $? 0
unset CHECKPOINT_PREFIX

# Folder mode, with a remote that records what every push sends
cd "$W" || exit 2; mkdir store; new_remote b
cat > b.git/hooks/pre-receive <<'S'
#!/bin/sh
while read -r old new ref; do
  echo "$ref" >> "$W/pushed"
  case $new in *[!0]*) git log -p --format='%an %B' "$new" >> "$W/content"; git ls-tree -r "$new" >> "$W/content";; esac
done
S
chmod +x b.git/hooks/pre-receive
mkdir shim; cat > shim/git <<S
#!/bin/sh
case " \$* " in *" push "*) echo "\$*" >> "$W/push-commands";; esac
exec "$(command -v git)" "\$@"
S
chmod +x shim/git; PATH_WAS=$PATH; PATH="$W/shim:$PATH"
export CHECKPOINT_TO="$W/store"
cd b-1 || exit 2; edit; echo 'UNAPPROVED content' > UNAPPROVED-name; echo UNAPPROVED >> committed
common b
Y=$(as y claim T)
[ "$(grep -v '^refs/claims/' "$W/pushed")" = refs/heads/main ]
expect "folder mode pushes only claims, apart from the test's own push to main" $? 0
[ -s "$W/content" ] && ! grep -q UNAPPROVED "$W/content" "$W/pushed" "$W/push-commands"
expect "no push holds project content, file names or commits" $? 0
git -C "$W/b.git" cat-file --batch-all-objects --batch > "$W/objects"; [ -s "$W/objects" ] && ! grep -aq UNAPPROVED "$W/objects"
expect "and the remote has none" $? 0
: > "$W/push-commands"; good=$(cp_as "$Y" save T --meta "$W/meta.json"); expect "save to the folder" $? 0
[ ! -s "$W/push-commands" ]; expect "a save to the folder runs no push at all" $? 0
PATH=$PATH_WAS

# Interruptions in folder mode. The process is killed at each step of the write.
cat > "$W/killed.py" <<'PY'
import os, signal, sys
sys.path.insert(0, os.path.dirname(os.environ["CP"]))
import checkpoint as c
step, renames = os.environ["STEP"], []
def die(*_): os.kill(os.getpid(), signal.SIGKILL)
real_git, real_rename = c.git, os.rename
def git(*args, **kw):
    if "bundle" in args and step in ("lock", "bundle"):    # git writes to a .lock file first
        with open(args[args.index("create") + 2] + ".lock" * (step == "lock"), "w") as f:
            f.write("part of a bundle")
        die()
    return real_git(*args, **kw)
def rename(a, b):
    renames.append(a)
    if step == f"rename-{len(renames)}": die()
    real_rename(a, b)
c.git, os.rename = git, rename
if step == "fsync": os.fsync = die
sys.argv = ["checkpoint.py", "save", "T", "--meta", os.environ["W"] + "/meta.json"]
c.main()
PY
newest() { # writes the id of the newest finished checkpoint
  python3 -c 'import os, sys; sys.path.insert(0, os.path.dirname(os.environ["CP"]))
import checkpoint as c; print(max(c.finished(c.destination().find(c.key_for("T"))))[1])' > "$W/newest"
}
for step in lock bundle fsync rename-1 rename-2; do
  n=$(ls "$W/store" | wc -l)
  { AGENT_ID=$Y STEP=$step python3 "$W/killed.py" > "$W/out"; } 2>/dev/null
  rc=$?
  [ $rc = 137 ] && [ ! -s "$W/out" ] && [ "$(ls "$W/store" | wc -l)" -gt "$n" ]; expect "a save is killed at $step" $? 0
  cp_as - list T >/dev/null; [ $? = 1 ] && grep -q "last complete checkpoint is $good" "$W/err"; expect "and list reports it and names the last complete one" $? 0
  cp_as - verify T "$good"; expect "which is still complete" $? 0
  grep -q "is newer" "$W/err"; expect "and the newest" $? 1
  newest; expect "which a program that asks for the newest gets" "$(cat "$W/newest")" "$good"
  partial=$(ls "$W/store" | sort -t- -k2,2n | tail -n 1 | sed 's/^[^-]*-[^-]*-\([^.]*\).*/\1/')
  [ "$partial" != "$good" ] && cp_as - verify T "$partial"; expect "the partial one fails" $? 1
done
next=$(cp_as "$Y" save T --meta "$W/meta.json"); expect "the next save works" $? 0

newest; expect "and is the newest" "$(cat "$W/newest")" "$next"

# The same steps, ended by SIGTERM, which checkpoint.py handles
sed 's/signal.SIGKILL/signal.SIGTERM/' "$W/killed.py" > "$W/stopped.py"; n=$(ls "$W/store")
for step in lock bundle fsync rename-1 rename-2; do
  AGENT_ID=$Y STEP=$step python3 "$W/stopped.py" > "$W/out" 2>/dev/null; rc=$?
  expect "a save stopped by SIGTERM at $step leaves the folder as it was" "$rc $(ls "$W/store")" "143 $n"
done

# A claim that is lost while the bundle is written
n=$(ls "$W/store")
AGENT_ID=$Y python3 - >/dev/null 2>"$W/err" <<'PY'; expect "a claim lost during the write is noticed before the rename" $? 7
import os, sys
sys.path.insert(0, os.path.dirname(os.environ["CP"]))
import checkpoint as c
real = c.read_from
def lose(repo, source, *args):
    if source[0].endswith(".tmp"):
        c.claim.release("T", os.environ["AGENT_ID"])
    return real(repo, source, *args)
c.read_from = lose
sys.argv = ["checkpoint.py", "save", "T", "--meta", os.environ["W"] + "/meta.json"]
try:
    c.main()
except c.Refused:
    sys.exit(7)
PY
[ "$(ls "$W/store")" = "$n" ]; expect "and leaves the folder as it was" $? 0

# Corruption in folder mode
bundle=$(ls "$W"/store/*"$next".bundle); manifest=${bundle%.bundle}.json; Y=$(as y claim T)
git checkout -q -f main; git clean -qfd
fails() { # name
  cp_as "$Y" resume T "$next" >/dev/null; [ $? = 1 ] && grep -q "last complete checkpoint is $good" "$W/err" && [ "$(git symbolic-ref --short HEAD)" = main ]
  expect "resume fails for $1, and names the last complete one" $? 0
  cp_as - verify T "$next"; expect "and verify fails" $? 1
}
cp "$bundle" "$W/copy"; cp "$manifest" "$W/copy.json"
python3 - "$bundle" <<'PY'
import sys
data = bytearray(open(sys.argv[1], "rb").read()); data[len(data) // 2] ^= 255
open(sys.argv[1], "wb").write(data)
PY
fails "a changed bundle"
python3 - "$bundle" "$manifest" <<'PY'
import hashlib, json, sys
m = json.load(open(sys.argv[2])); m["sha256"] = hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest()
with open(sys.argv[2], "w") as f: json.dump(m, f)
PY
fails "a changed bundle whose manifest agrees"
cp "$W/copy.json" "$manifest"; head -c 100 "$W/copy" > "$bundle"; fails "a truncated bundle"
rm "$bundle"; fails "a missing bundle"
cp "$W/copy" "$bundle"; echo '{' > "$manifest"; fails "a corrupt manifest"
rm "$manifest"; fails "a missing manifest"
newest; expect "a finished checkpoint without its manifest still counts as the newest" "$(cat "$W/newest")" "$next"
cp "$W/copy.json" "$manifest"; cp_as "$Y" resume T "$next" >/dev/null; expect "resume works once the files are back" $? 0

O=$(as o claim U); other=$(cp_as "$O" save U --meta "$W/meta.json")
AGENT_ID=$Y python3 - 2>"$W/err" <<'PY'
import os, subprocess, sys
sys.path.insert(0, os.path.dirname(os.environ["CP"]))
import checkpoint as c
real = c.check_claims
def late(*args):
    """Let another agent take the claim and save, just after the check."""
    real(*args)
    c.claim.release("T", os.environ["AGENT_ID"])
    new = c.claim.identity("new")
    c.claim.take("T", new, 1800)
    with open(os.environ["W"] + "/newer", "w") as f:
        subprocess.run([sys.executable, os.environ["CP"], "save", "T", "--meta", os.environ["W"] + "/meta.json"],
                       env={**os.environ, "AGENT_ID": new}, stdout=f)
    with open(os.environ["W"] + "/new", "w") as f:
        f.write(new)
c.check_claims = late
sys.argv = ["checkpoint.py", "drop", "T"]
c.main()
PY
Y=$(cat "$W/new"); export DROP=$Y; cp_as - verify T "$(cat "$W/newer")"; expect "a stale drop keeps the replacement's checkpoint" $? 0
cp_as "$Y" save T --meta "$W/meta.json" > /dev/null
# A drop that is killed after each of its changes
rm -rf "$W/store-copy"; cp -R "$W/store" "$W/store-copy"; python3 - <<'PY'; expect "a killed drop leaves only whole checkpoints, and marked parts" $? 0
import os, shutil, subprocess, sys
code = """
import os, signal, sys
sys.path.insert(0, os.path.dirname(os.environ["CP"]))
import checkpoint as c
left = [int(sys.argv.pop(1))]
def counted(real):
    def change(*a):
        if left[0] == 0: os.kill(os.getpid(), signal.SIGKILL)
        left[0] -= 1
        return real(*a)
    return change
os.remove, os.replace, os.rename = map(counted, (os.remove, os.replace, os.rename))
sys.argv = ["checkpoint.py", "drop", "T"]
c.main()
"""
sys.path.insert(0, os.path.dirname(os.environ["CP"]))
import checkpoint as c
store, copy = os.environ["CHECKPOINT_TO"], os.environ["W"] + "/store-copy"
complete = lambda n: {n + ".json", n + ".bundle"}
old = {n.partition(".")[0] for n in os.listdir(copy) if n.startswith(c.key_for("T"))}
whole = {n for n in old if complete(n) <= set(os.listdir(copy)) and not any(f.startswith(n) and f.endswith(".tmp") for f in os.listdir(copy))}
steps = 0
while True:
    rc = subprocess.run([sys.executable, "-c", code, str(steps)], env={**os.environ, "AGENT_ID": os.environ["DROP"]}).returncode
    if rc == 0: break
    assert rc == -9, rc
    now = set(os.listdir(store))
    for name, entry in c.finished(c.Folder(store).find(c.key_for("T"))).items():
        stem = f"{c.key_for('T')}-{name[0]}-{name[1]}"
        assert stem not in whole or complete(stem) <= now, (steps, stem)
    shutil.rmtree(store); shutil.copytree(copy, store); steps += 1
assert steps == 6, steps
shutil.rmtree(store); shutil.copytree(copy, store)
PY
cp_as "$Y" drop T; expect "drop deletes the task's files" $? 0
ls "$W/store" | grep -q "^$(key T)"; expect "including partial ones" $? 1
cp_as - verify U "$other"; expect "but not another task's" $? 0
mv "$W/b.git" "$W/gone"
cp_as "$O" save U --meta "$W/meta.json" >/dev/null; expect "save fails when it can't check the claim" $? 2
mv "$W/gone" "$W/b.git"
exit $failed
