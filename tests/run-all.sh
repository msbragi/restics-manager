#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
bash -n "$script_dir/stacks-run-all.sh"

# --help works without config or root
help_out="$(bash "$script_dir/stacks-run-all.sh" --help)"
[[ "$help_out" == *'--dry-run'* && "$help_out" == *'--no-notify'* ]]

# Reject invalid CLI options
if bash "$script_dir/stacks-run-all.sh" --bogus >/dev/null 2>&1; then exit 1; fi
if bash "$script_dir/stacks-run-all.sh" --stack ../bad >/dev/null 2>&1; then exit 1; fi
if bash "$script_dir/stacks-run-all.sh" --remote -bad >/dev/null 2>&1; then exit 1; fi

test_root="$(mktemp -d)"
trap 'rm -rf "$test_root"' EXIT

mkdir -p "$test_root/bin" "$test_root/stacks" "$test_root/repos" "$test_root/logs"
chmod 700 "$test_root/logs"

# Mock curl to capture push notifications
CURL_LOG="$test_root/curl.log"
export CURL_LOG
cat > "$test_root/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_LOG"
exit 0
EOF
chmod +x "$test_root/bin/curl"
export PATH="$test_root/bin:$PATH"

cat > "$test_root/backup.env" <<EOF
STACKS_DIR=$test_root/stacks
BACKUP_ROOT=$test_root/backup
REPOSITORIES_DIR=$test_root/repos
BACKUP_LOG_DIR=$test_root/logs
CLOUD_REMOTE=gdrive
NOTIFY_PUSH_URL=http://localhost:3001/api/push/TEST_TOKEN_123?status=up&msg=OK&ping=
NOTIFY_TIMEOUT=10
LOG_RETENTION_DAYS=30
EOF

BACKUP_CONFIG="$test_root/backup.env"
source "$script_dir/stacks-run-all.sh"
initialize_config
log_info() { :; }
log_warn() { :; }
log_error() { :; }

# 1. resolve_push_url strips query string and rejects invalid schemes
saved_url="$NOTIFY_PUSH_URL"
NOTIFY_PUSH_URL='ftp://invalid.example/push'
if resolve_push_url; then exit 1; fi
NOTIFY_PUSH_URL="$saved_url"
resolve_push_url
[[ "$PUSH_URL" == 'http://localhost:3001/api/push/TEST_TOKEN_123' ]]

# 2. Normal pipeline: backup -> prune -> sync -> curl status=up
PHASE_CALLS=()
FAIL_PHASE=""
run_phase_cmd() {
  PHASE_CALLS+=("$*")
  if [[ -n "$FAIL_PHASE" && "$*" == *"$FAIL_PHASE"* ]]; then
    return 1
  fi
  return 0
}

: > "$CURL_LOG"
PIPELINE_DRY_RUN=0
PIPELINE_NO_NOTIFY=0
SELECTED_STACK=""
CLI_REMOTE=""
EVENTS=()
run_pipeline
[[ "${#PHASE_CALLS[@]}" == 3 ]]
[[ "${PHASE_CALLS[0]}" == *"stacks-backup.sh -c $BACKUP_CONFIG --backup" ]]
[[ "${PHASE_CALLS[1]}" == *"stacks-prune.sh -c $BACKUP_CONFIG" ]]
[[ "${PHASE_CALLS[2]}" == *"stacks-sync.sh -c $BACKUP_CONFIG" ]]
grep -q 'status=up' "$CURL_LOG"
grep -q 'http://localhost:3001/api/push/TEST_TOKEN_123' "$CURL_LOG"

# 3. Backup failure skips prune, still runs sync, sends status=down and exits 1
PHASE_CALLS=()
: > "$CURL_LOG"
FAIL_PHASE='stacks-backup.sh'
if run_pipeline; then exit 1; fi
[[ "${#PHASE_CALLS[@]}" == 2 ]]
[[ "${PHASE_CALLS[0]}" == *"stacks-backup.sh"* ]]
[[ "${PHASE_CALLS[1]}" == *"stacks-sync.sh"* ]]
grep -q 'status=down' "$CURL_LOG"
grep -q 'backup=error prune=skipped sync=ok' "$CURL_LOG"

# 4. --dry-run runs --check, prune --dry-run, sync --dry-run and skips push notification
PHASE_CALLS=()
: > "$CURL_LOG"
FAIL_PHASE=""
PIPELINE_DRY_RUN=1
SELECTED_STACK='nospace.net'
run_pipeline
[[ "${#PHASE_CALLS[@]}" == 3 ]]
[[ "${PHASE_CALLS[0]}" == *"--stack nospace.net --check" ]]
[[ "${PHASE_CALLS[1]}" == *"--stack nospace.net --dry-run" ]]
[[ "${PHASE_CALLS[2]}" == *"--stack nospace.net --dry-run" ]]
[[ ! -s "$CURL_LOG" ]]

printf 'PASS: run-all CLI, push URL validation/stripping, normal flow, backup-fail prune-skip + down alert and dry-run\n'
