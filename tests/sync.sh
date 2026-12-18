#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
bash -n "$script_dir/stacks-sync.sh"

# --help works without config or rclone
help_out="$(bash "$script_dir/stacks-sync.sh" --help)"
[[ "$help_out" == *'--remote'* && "$help_out" == *'--dry-run'* && "$help_out" == *'/locks/**'* ]]

# Reject invalid CLI options and unsafe names
if bash "$script_dir/stacks-sync.sh" --bogus >/dev/null 2>&1; then exit 1; fi
if bash "$script_dir/stacks-sync.sh" --stack ../escape >/dev/null 2>&1; then exit 1; fi
if bash "$script_dir/stacks-sync.sh" --remote -bad >/dev/null 2>&1; then exit 1; fi
if bash "$script_dir/stacks-sync.sh" --remote a --remote b >/dev/null 2>&1; then exit 1; fi

test_root="$(mktemp -d)"
trap 'rm -rf "$test_root"' EXIT

# Create mock rclone binary in PATH
mkdir -p "$test_root/bin" "$test_root/stacks" "$test_root/repos/app1" "$test_root/repos/app2" "$test_root/logs"
chmod 700 "$test_root/logs"
printf 'restic-config\n' > "$test_root/repos/app1/config"
printf 'restic-config\n' > "$test_root/repos/app2/config"

cat > "$test_root/rclone.conf" <<'EOF'
[gdrive]
type = drive
scope = drive.file
client_secret = SUPER_SECRET_CLIENT_VALUE
token = {"access_token":"TOK_ACCESS_999","refresh_token":"TOK_REFRESH_888"}

[hetzner-s3]
type = s3
secret_access_key = S3_SECRET_777
EOF
chmod 600 "$test_root/rclone.conf"

cat > "$test_root/backup.env" <<EOF
STACKS_DIR=$test_root/stacks
BACKUP_ROOT=$test_root/backup
REPOSITORIES_DIR=$test_root/repos
BACKUP_LOG_DIR=$test_root/logs
RCLONE_CONFIG_FILE=$test_root/rclone.conf
CLOUD_REMOTE=gdrive
CLOUD_PATH=restic-backups
CLOUD_MODE=mirror
CLOUD_BWLIMIT=10M
CLOUD_TRANSFERS=2
CLOUD_TPSLIMIT=4
SYNC_TIMEOUT=60
EOF

CALL_LOG="$test_root/rclone-calls.log"
MOCK_FAIL=0
export CALL_LOG MOCK_FAIL

cat > "$test_root/bin/rclone" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == '--config' && "${3:-}" == 'listremotes' ]]; then
  printf 'gdrive:\nhetzner-s3:\n'
  exit 0
fi
printf '%s\n' "$*" >> "$CALL_LOG"
if [[ "${MOCK_FAIL:-0}" == 1 ]]; then
  printf 'auth failed with SUPER_SECRET_CLIENT_VALUE and TOK_ACCESS_999 and TOK_REFRESH_888\n' >&2
  exit 1
fi
exit 0
EOF
chmod +x "$test_root/bin/rclone"
export PATH="$test_root/bin:$PATH"

BACKUP_CONFIG="$test_root/backup.env"
source "$script_dir/stacks-sync.sh"
initialize_config
log_info() { :; }
log_warn() { :; }
log_error() { :; }

# 1. Reject overly open permissions on rclone.conf (644)
chmod 644 "$test_root/rclone.conf"
if safe_rclone_config; then exit 1; fi
chmod 600 "$test_root/rclone.conf"
safe_rclone_config

# 2. Verify existing and missing remotes
SYNC_REMOTE=gdrive
verify_rclone_remote
SYNC_REMOTE=nonexistent
if verify_rclone_remote; then exit 1; fi
SYNC_REMOTE=gdrive

# 3. Mirror mode (sync) with --exclude /locks/** and limits
: > "$CALL_LOG"
SELECTED_STACK=app1
SYNC_DRY_RUN=0
EVENTS=()
ERRORS=0
run_sync_targets
line="$(cat "$CALL_LOG")"
[[ "$line" == "sync --config $test_root/rclone.conf --exclude /locks/** --bwlimit 10M --transfers 2 --tpslimit 4 $test_root/repos/app1 gdrive:restic-backups/app1" ]]
printf '%s\n' "${EVENTS[@]}" | grep -q '"event":"sync_complete".*"status":"success"'

# 4. Copy mode + --dry-run + remote override
: > "$CALL_LOG"
CLOUD_MODE=copy
SYNC_REMOTE=hetzner-s3
SYNC_DRY_RUN=1
SELECTED_STACK=app2
run_sync_targets
line="$(cat "$CALL_LOG")"
[[ "$line" == "copy --config $test_root/rclone.conf --exclude /locks/** --bwlimit 10M --transfers 2 --tpslimit 4 --dry-run $test_root/repos/app2 hetzner-s3:restic-backups/app2" ]]

# 5. Secret redaction in diagnostic log on rclone failure
CLOUD_MODE=mirror
SYNC_REMOTE=gdrive
SYNC_DRY_RUN=0
SELECTED_STACK=app1
MOCK_FAIL=1
export MOCK_FAIL
if run_sync_targets; then exit 1; fi
MOCK_FAIL=0
export MOCK_FAIL
diag_file="$(ls -1 "$test_root/logs"/sync-*.log | head -n 1)"
[[ -f "$diag_file" ]]
if grep -qE 'SUPER_SECRET_CLIENT_VALUE|TOK_ACCESS_999|TOK_REFRESH_888' "$diag_file"; then exit 1; fi
grep -q '\[REDACTED\]' "$diag_file"

# 6. Shared flock blocks concurrent sync invocation
exec {hold_fd}>>"$REPOSITORIES_DIR/.stacks-backup.lock"
flock -n "$hold_fd"
if ( acquire_run_lock ); then exit 1; fi
exec {hold_fd}>&-

printf 'PASS: sync CLI, rclone.conf permissions, remote validation, mirror/copy/dry-run flags, /locks/** exclusion, secret redaction and flock\n'
