#!/usr/bin/env bash
# Runs a claim command that uses git, with a fault in its first push.
#
#   git_faults.sh lose-reply <command>        the push succeeds, but git reports failure
#   git_faults.sh cut-off <command>           the push succeeds, then every git call fails
#   git_faults.sh drop <command>              the push never reaches the remote
#   git_faults.sh before <script> <command>   the script runs just before the push is sent
#   git_faults.sh hang <file> <command>       while the file exists, every git call hangs
mode=$1; shift
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
export FAULT_GIT; FAULT_GIT=$(command -v git)
export FAULT_MODE=$mode FAULT_DIR=$dir FAULT_PATH=$PATH FAULT_ARG=
case $mode in before|hang) FAULT_ARG=$1; shift;; esac
cat > "$dir/git" <<'SHIM'
#!/usr/bin/env bash
if [ "$FAULT_MODE" = hang ]; then
  while [ -e "$FAULT_ARG" ]; do sleep 0.2; done
elif [ -e "$FAULT_DIR/cut" ]; then
  echo "fault: offline" >&2; exit 1
elif [ "$1" = push ] && mkdir "$FAULT_DIR/used" 2>/dev/null; then
  case $FAULT_MODE in
    lose-reply) "$FAULT_GIT" "$@"; echo "fault: reply lost" >&2; exit 1;;
    cut-off) "$FAULT_GIT" "$@"; touch "$FAULT_DIR/cut"; echo "fault: reply lost" >&2; exit 1;;
    drop) echo "fault: push dropped" >&2; exit 1;;
    before)
      # The pre-push hook runs after git's own check of the claim, so the remote has to
      # reject a stale push.
      mkdir "$FAULT_DIR/hooks"
      printf '#!/bin/sh\nrm "$0"\nunset GIT_CONFIG_PARAMETERS\nPATH=$FAULT_PATH "$FAULT_ARG"\n' > "$FAULT_DIR/hooks/pre-push"
      chmod +x "$FAULT_DIR/hooks/pre-push"
      exec "$FAULT_GIT" -c core.hooksPath="$FAULT_DIR/hooks" "$@";;
  esac
fi
exec "$FAULT_GIT" "$@"
SHIM
chmod +x "$dir/git"
PATH="$dir:$PATH" "$@"
