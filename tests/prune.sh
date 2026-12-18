#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
bash -n "$script_dir/stacks-backup.sh" "$script_dir/stacks-prune.sh"

# --help works without config or Docker
help_out="$(bash "$script_dir/stacks-prune.sh" --help)"
[[ "$help_out" == *'--dry-run'* && "$help_out" == *'--no-prune'* ]]

# Reject invalid CLI options and unsafe stack names
if bash "$script_dir/stacks-prune.sh" --bogus >/dev/null 2>&1; then exit 1; fi
if bash "$script_dir/stacks-prune.sh" --stack ../escape >/dev/null 2>&1; then exit 1; fi
if bash "$script_dir/stacks-prune.sh" --stack a --stack b >/dev/null 2>&1; then exit 1; fi

test_root="$(mktemp -d)"
trap 'rm -rf "$test_root"' EXIT

BACKUP_CONFIG="$test_root/backup.env"
cat > "$BACKUP_CONFIG" <<EOF
STACKS_DIR=$test_root/stacks
BACKUP_ROOT=$test_root/backup
REPOSITORIES_DIR=$test_root/repos
RESTIC_PASSWORD_FILE=$test_root/restic.password
BACKUP_LOG_DIR=$test_root/logs
RETENTION_KEEP_LAST=1
RETENTION_KEEP_DAILY=7
RETENTION_KEEP_WEEKLY=4
RETENTION_KEEP_MONTHLY=3
EOF
printf 'secret-pass\n' > "$test_root/restic.password"
mkdir -p "$test_root/stacks/app1" "$test_root/stacks/app2" "$test_root/stacks/app3" "$test_root/stacks/bad" "$test_root/repos" "$test_root/logs"
chmod 700 "$test_root/logs"

# app1: uses global retention
printf 'docker-stop=skip\ndata\n' > "$test_root/stacks/app1/.backup"
mkdir -p "$test_root/stacks/app1/data"

# app2: overrides retention locally
printf 'docker-stop=skip\nkeep-daily=14\nkeep-weekly=8\ndata\n' > "$test_root/stacks/app2/.backup"
mkdir -p "$test_root/stacks/app2/data"

# app3: retention=off
printf 'docker-stop=skip\nretention=off\ndata\n' > "$test_root/stacks/app3/.backup"
mkdir -p "$test_root/stacks/app3/data"

# bad: invalid combination retention=off + keep-daily
printf 'docker-stop=skip\nretention=off\nkeep-daily=5\ndata\n' > "$test_root/stacks/bad/.backup"
mkdir -p "$test_root/stacks/bad/data"

source "$script_dir/stacks-prune.sh"
initialize_config
log_info() { :; }
log_warn() { :; }
log_error() { :; }

# Mock check_repository and run_engine to capture exact arguments
CALLS=()
check_repository() { REPO_STATUS=ready; }
run_engine() {
  local name="$1" op="$2" dur="$3"
  shift 3
  CALLS+=("$name|$op|$dur|$*")
  prepare_runtime
  ENGINE_OUTPUT="$(mktemp "$RUN_TEMP/stdout-XXXXXX")"
  printf '[{"keep":[{"id":"a"},{"id":"b"}],"remove":[{"id":"c"}]}]\nprune text line\n' > "$ENGINE_OUTPUT"
  return 0
}

# 1. Global policy with --prune (default)
PRUNE_DRY_RUN=0
PRUNE_NO_PRUNE=0
SELECTED_STACK=app1
EVENTS=()
ERRORS=0
run_prune_targets
[[ "${#CALLS[@]}" == 1 ]]
[[ "${CALLS[0]}" == 'app1|prune|3600|forget --json --group-by host --keep-last 1 --keep-daily 7 --keep-weekly 4 --keep-monthly 3 --prune' ]]
printf '%s\n' "${EVENTS[@]}" | grep -q '"event":"prune_complete".*"kept=2; removed=1; dry_run=0; prune=1;'

# 2. Per-stack override replaces global policy; --dry-run omits --prune
CALLS=()
PRUNE_DRY_RUN=1
PRUNE_NO_PRUNE=0
SELECTED_STACK=app2
EVENTS=()
ERRORS=0
run_prune_targets
[[ "${#CALLS[@]}" == 1 ]]
[[ "${CALLS[0]}" == 'app2|prune|3600|forget --json --group-by host --keep-daily 14 --keep-weekly 8 --dry-run' ]]

# 3. --no-prune omits --prune without adding --dry-run
CALLS=()
PRUNE_DRY_RUN=0
PRUNE_NO_PRUNE=1
SELECTED_STACK=app2
run_prune_targets
[[ "${#CALLS[@]}" == 1 ]]
[[ "${CALLS[0]}" == 'app2|prune|3600|forget --json --group-by host --keep-daily 14 --keep-weekly 8' ]]

# 4. retention=off skips without invoking engine
CALLS=()
PRUNE_DRY_RUN=0
PRUNE_NO_PRUNE=0
SELECTED_STACK=app3
EVENTS=()
run_prune_targets
[[ "${#CALLS[@]}" == 0 ]]
printf '%s\n' "${EVENTS[@]}" | grep -q '"event":"prune_skipped".*"retention=off"'

# 5. Invalid combination retention=off + keep-daily is rejected
SELECTED_STACK=bad
if run_prune_targets; then exit 1; fi

# 6. Empty global policy without stack overrides is rejected
RETENTION_KEEP_LAST=''
RETENTION_KEEP_DAILY=''
RETENTION_KEEP_WEEKLY=''
RETENTION_KEEP_MONTHLY=''
RETENTION_KEEP_YEARLY=''
SELECTED_STACK=app1
if run_prune_targets; then exit 1; fi

# 7. Shared flock blocks concurrent prune invocation
exec {hold_fd}>>"$REPOSITORIES_DIR/.stacks-backup.lock"
flock -n "$hold_fd"
if ( acquire_run_lock ); then exit 1; fi
exec {hold_fd}>&-

# 8. inspect_stack and collect_backup_paths in stacks-backup.sh accept valid retention directives
RETENTION_KEEP_DAILY=7
SELECTED_STACK=app2
ERRORS=0
ENABLED=0
DESCRIPTOR_HASHES=()
MODE='--check'
run_check
[[ "$ENABLED" == 1 && "$ERRORS" == 0 ]]
collect_backup_paths app2
SELECTED_STACK=bad
ERRORS=0
ENABLED=0
if run_check; then exit 1; fi
((ERRORS > 0))

printf 'PASS: prune CLI, global/per-stack retention, dry-run/no-prune, retention=off, invalid combos, flock and descriptor compatibility\n'
