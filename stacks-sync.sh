#!/usr/bin/env bash
# Encrypted cloud sync: mirrors/copies local Restic repositories via host rclone under the shared flock.
# stdout: JSON Lines; stderr: human-readable diagnostics.
set -Eeuo pipefail

SYNC_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$SYNC_SCRIPT_DIR/stacks-backup.sh"

sync_usage() {
  cat <<'HELP'
Usage:
  sudo bash stacks-sync.sh [-c FILE | --config FILE] [--stack NAME] [--remote NAME] [--dry-run]
  bash stacks-sync.sh --help

Options:
  -c, --config FILE  Configuration file (overrides BACKUP_CONFIG).
                     Default: backup.env alongside the scripts.
  --stack NAME       Sync only REPOSITORIES_DIR/NAME (must be an initialized Restic repo).
                     Without this option, sync all initialized repositories under REPOSITORIES_DIR.
  --remote NAME      Override CLOUD_REMOTE from backup.env (must exist in RCLONE_CONFIG_FILE).
  --dry-run          Simulate rclone sync/copy without changing remote files.
  -h, --help         Show this help without contacting rclone or cloud remotes.

Configuration (backup.env):
  RCLONE_CONFIG_FILE  Path to rclone.conf (default: rclone.conf alongside scripts; mode 600/400).
  CLOUD_REMOTE        Section name in rclone.conf (e.g. gdrive, hetzner-s3, b2).
  CLOUD_PATH          Remote base folder or bucket/prefix (optional).
  CLOUD_MODE          mirror (rclone sync, propagates deletes) or copy (additive). Default: mirror.
  CLOUD_BWLIMIT       Optional bandwidth limit (e.g. 10M).
  CLOUD_TRANSFERS     Optional parallel transfers count.
  CLOUD_TPSLIMIT      Optional API transactions/sec limit.
  SYNC_TIMEOUT        Timeout per repository in seconds (default: 3600).

Local Restic locks (/locks/**) are always excluded from cloud sync.

Examples:
  sudo bash stacks-sync.sh -c backup.env --dry-run
  sudo bash stacks-sync.sh -c backup.env --stack traefik-proxy --dry-run
  sudo bash stacks-sync.sh --remote gdrive --stack traefik-proxy
HELP
}

parse_sync_arguments() {
  SELECTED_STACK=""
  CLI_REMOTE=""
  SYNC_DRY_RUN=0
  while (($#)); do
    case "$1" in
      --stack)
        if (($# < 2)) || [[ -z "$2" || "$2" == -* ]]; then
          printf 'ERROR: --stack requires a repository name\n' >&2
          sync_usage >&2
          return 2
        fi
        if [[ -n "$SELECTED_STACK" ]]; then
          printf 'ERROR: specify --stack only once\n' >&2
          sync_usage >&2
          return 2
        fi
        SELECTED_STACK="$2"
        shift 2 ;;
      --stack=*)
        if [[ -n "$SELECTED_STACK" || -z "${1#*=}" ]]; then
          printf 'ERROR: specify --stack once with a nonempty repository name\n' >&2
          sync_usage >&2
          return 2
        fi
        SELECTED_STACK="${1#*=}"
        shift ;;
      --remote)
        if (($# < 2)) || [[ -z "$2" || "$2" == -* ]]; then
          printf 'ERROR: --remote requires a remote name\n' >&2
          sync_usage >&2
          return 2
        fi
        if [[ -n "$CLI_REMOTE" ]]; then
          printf 'ERROR: specify --remote only once\n' >&2
          sync_usage >&2
          return 2
        fi
        CLI_REMOTE="$2"
        shift 2 ;;
      --remote=*)
        if [[ -n "$CLI_REMOTE" || -z "${1#*=}" ]]; then
          printf 'ERROR: specify --remote once with a nonempty remote name\n' >&2
          sync_usage >&2
          return 2
        fi
        CLI_REMOTE="${1#*=}"
        shift ;;
      --dry-run)
        SYNC_DRY_RUN=1
        shift ;;
      *)
        printf 'ERROR: unknown option: %s\n' "$1" >&2
        sync_usage >&2
        return 2 ;;
    esac
  done
  if [[ -n "$SELECTED_STACK" && ( "$SELECTED_STACK" == */* || "$SELECTED_STACK" == .* || "$SELECTED_STACK" == -* || "$SELECTED_STACK" =~ [[:cntrl:]] ) ]]; then
    printf 'ERROR: --stack must name one immediate repository directory, without a path\n' >&2
    sync_usage >&2
    return 2
  fi
  if [[ -n "$CLI_REMOTE" && ( ! "$CLI_REMOTE" =~ ^[A-Za-z0-9._-]+$ || "$CLI_REMOTE" == -* ) ]]; then
    printf 'ERROR: invalid --remote name\n' >&2
    sync_usage >&2
    return 2
  fi
}

sync_finish() {
  local code=$?
  trap - EXIT
  trap '' INT TERM
  [[ -z "$RUN_TEMP" ]] || rm -rf -- "$RUN_TEMP"
  flush_events
  exit "$code"
}

safe_rclone_config() {
  local mode
  if ! no_symlink_components "$RCLONE_CONFIG_FILE" || [[ ! -f "$RCLONE_CONFIG_FILE" || ! -r "$RCLONE_CONFIG_FILE" || ! -s "$RCLONE_CONFIG_FILE" ]]; then
    record_error '' "rclone config missing, empty, unreadable or linked: $RCLONE_CONFIG_FILE"
    return 1
  fi
  mode="$(stat -c %a -- "$RCLONE_CONFIG_FILE")" || return 1
  if [[ "$mode" != 600 && "$mode" != 400 ]]; then
    record_error '' "rclone config permissions must be 600 or 400 (found $mode): $RCLONE_CONFIG_FILE"
    return 1
  fi
}

verify_rclone_remote() {
  local remotes found=0 line
  if [[ -z "$SYNC_REMOTE" ]]; then
    record_error '' 'no cloud remote configured (set CLOUD_REMOTE in backup.env or pass --remote)'
    return 1
  fi
  if ! remotes="$(timeout --kill-after=2s "${DOCKER_TIMEOUT}s" rclone --config "$RCLONE_CONFIG_FILE" listremotes 2>/dev/null)"; then
    record_error '' "cannot inspect remotes in $RCLONE_CONFIG_FILE"
    return 1
  fi
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "$line" == "${SYNC_REMOTE}:" ]]; then
      found=1
      break
    fi
  done <<< "$remotes"
  if ((! found)); then
    record_error '' "remote '$SYNC_REMOTE' not found in $RCLONE_CONFIG_FILE"
    return 1
  fi
}

# Redact sensitive values from RCLONE_CONFIG_FILE before writing diagnostics to disk.
sanitize_sync_diagnostics() {
  local err_file="$1" out_file="$2" result="$3"
  local data output line key val token jval
  local -a secrets=()

  IFS= read -r -d '' data < "$err_file" && return 1
  if [[ "$result" != 0 ]]; then
    data+=$'\n--- rclone stdout ---\n'
    IFS= read -r -d '' output < "$out_file" && return 1
    data+="$output"
  fi

  if [[ -f "$RCLONE_CONFIG_FILE" && -r "$RCLONE_CONFIG_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ "$line" =~ ^[[:space:]]*#|^[[:space:]]*$|^[[:space:]]*\[ ]] && continue
      [[ "$line" == *=* ]] || continue
      key="${line%%=*}"
      val="${line#*=}"
      key="${key#"${key%%[![:space:]]*}"}"
      key="${key%"${key##*[![:space:]]}"}"
      val="${val#"${val%%[![:space:]]*}"}"
      val="${val%"${val##*[![:space:]]}"}"
      [[ -n "$val" ]] || continue
      case "$key" in
        token|client_secret|secret_access_key|key|pass|password|access_token|refresh_token)
          secrets+=("$val")
          if [[ "$val" == \{* ]]; then
            while IFS= read -r jval; do
              [[ -n "$jval" ]] && secrets+=("$jval")
            done < <(printf '%s' "$val" | jq -r '.access_token // empty, .refresh_token // empty' 2>/dev/null || true)
          fi ;;
      esac
    done < "$RCLONE_CONFIG_FILE"
  fi

  for token in "${secrets[@]}"; do
    [[ -z "$token" ]] || data=${data//"$token"/[REDACTED]}
  done
  printf '%s' "$data"
}

preserve_sync_diagnostics() {
  local name="$1" err_file="$2" out_file="$3" result="$4" log_file
  if [[ ! -e "$BACKUP_LOG_DIR" && ! -L "$BACKUP_LOG_DIR" ]]; then
    no_symlink_components "$BACKUP_LOG_DIR" && mkdir -m 700 -- "$BACKUP_LOG_DIR" || return 1
  fi
  if ! safe_directory "$BACKUP_LOG_DIR" || [[ ! -O "$BACKUP_LOG_DIR" ]] ||
      [[ "$(stat -c %a -- "$BACKUP_LOG_DIR")" != 700 ]]; then
    record_error "$name" 'diagnostic directory must be owned by current user with mode 700'
    return 1
  fi
  log_file="$(mktemp "$BACKUP_LOG_DIR/sync-$RUN_ID-XXXXXX.log")" || return 1
  if ! sanitize_sync_diagnostics "$err_file" "$out_file" "$result" > "$log_file"; then
    rm -f -- "$log_file"
    record_error "$name" 'cannot preserve sanitized sync diagnostics'
    return 1
  fi
  log_warn "$name: sync exit=$result; diagnostics: $log_file"
  emit_event 'sync_diagnostics' "$name" 'info' "exit=$result; log=$log_file"
}

sync_stack() {
  local name="$1" repo="$REPOSITORIES_DIR/$1" start=$SECONDS result=0 subcmd dest out_file err_file
  local -a cmd

  if ! safe_directory "$repo" || [[ -L "$repo/config" || ! -f "$repo/config" ]]; then
    record_error "$name" "repository missing, uninitialized or linked: $repo"
    return 1
  fi

  if [[ "$CLOUD_MODE" == mirror ]]; then
    subcmd=sync
  else
    subcmd=copy
  fi

  if [[ -n "$CLOUD_PATH" ]]; then
    dest="${SYNC_REMOTE}:${CLOUD_PATH%/}/${name}"
  else
    dest="${SYNC_REMOTE}:${name}"
  fi

  cmd=(rclone "$subcmd" --config "$RCLONE_CONFIG_FILE" --exclude '/locks/**')
  [[ -z "$CLOUD_BWLIMIT" ]] || cmd+=(--bwlimit "$CLOUD_BWLIMIT")
  [[ -z "$CLOUD_TRANSFERS" ]] || cmd+=(--transfers "$CLOUD_TRANSFERS")
  [[ -z "$CLOUD_TPSLIMIT" ]] || cmd+=(--tpslimit "$CLOUD_TPSLIMIT")
  ((SYNC_DRY_RUN)) && cmd+=(--dry-run)
  cmd+=("$repo" "$dest")

  prepare_runtime || return 1
  out_file="$(mktemp "$RUN_TEMP/sync-stdout-XXXXXX")" || return 1
  err_file="$(mktemp "$RUN_TEMP/sync-stderr-XXXXXX")" || return 1

  log_info "STACK $name: syncing to $dest (mode=$CLOUD_MODE, dry_run=$SYNC_DRY_RUN)"
  emit_event 'sync_started' "$name" 'started' "remote=$SYNC_REMOTE; dest=$dest; mode=$CLOUD_MODE; dry_run=$SYNC_DRY_RUN"

  timeout --kill-after=5s "${SYNC_TIMEOUT}s" "${cmd[@]}" >"$out_file" 2>"$err_file" || result=$?
  if ((result)) || [[ -s "$err_file" ]]; then
    preserve_sync_diagnostics "$name" "$err_file" "$out_file" "$result" || result=1
  fi

  if ((result)); then
    record_error "$name" "cloud sync failed (exit=$result)"
    emit_event 'sync_complete' "$name" 'error' "remote=$SYNC_REMOTE; exit=$result; dry_run=$SYNC_DRY_RUN; duration_s=$((SECONDS-start))"
    return 1
  fi

  log_info "STACK $name: sync complete ($((SECONDS-start))s)"
  emit_event 'sync_complete' "$name" 'success' "remote=$SYNC_REMOTE; mode=$CLOUD_MODE; dry_run=$SYNC_DRY_RUN; duration_s=$((SECONDS-start))"
}

run_sync_targets() {
  local repo name overall=0 processed=0
  local -a targets=()

  if ! safe_directory "$REPOSITORIES_DIR"; then
    record_error '' 'repository base directory inaccessible or linked'
    return 1
  fi

  if [[ -n "${SELECTED_STACK:-}" ]]; then
    name="$SELECTED_STACK"
    repo="$REPOSITORIES_DIR/$name"
    if ! safe_directory "$repo" || [[ -L "$repo/config" || ! -f "$repo/config" ]]; then
      record_error "$name" "selected repository missing, uninitialized or linked: $repo"
      return 1
    fi
    targets+=("$name")
  else
    shopt -s nullglob
    for repo in "$REPOSITORIES_DIR"/*; do
      [[ -d "$repo" || -L "$repo" ]] || continue
      name="${repo##*/}"
      [[ "$name" == .* ]] && continue
      if ! safe_directory "$repo"; then
        record_error "$name" "repository path is unsafe or linked: $repo"
        overall=1
        continue
      fi
      if [[ -L "$repo/config" || ! -f "$repo/config" ]]; then
        log_warn "STACK $name: skipped (no Restic config in $repo)"
        continue
      fi
      targets+=("$name")
    done
  fi

  if ((${#targets[@]} == 0)); then
    record_error '' 'no initialized repositories found for sync'
    return 1
  fi

  for name in "${targets[@]}"; do
    if sync_stack "$name"; then
      processed=$((processed + 1))
    else
      overall=1
    fi
  done

  if ((overall)); then
    emit_event 'sync_summary' '' 'error' "remote=$SYNC_REMOTE; processed=$processed; errors=$ERRORS"
    return 1
  fi
  emit_event 'sync_summary' '' 'success' "remote=$SYNC_REMOTE; processed=$processed; mode=$CLOUD_MODE; dry_run=$SYNC_DRY_RUN"
  log_info "SYNC SUMMARY: $processed repository(s) synced to $SYNC_REMOTE (mode=$CLOUD_MODE, dry_run=$SYNC_DRY_RUN)"
}

sync_main() {
  parse_config_arguments "$@" || { sync_usage >&2; return 2; }
  if ((CLI_HELP)); then sync_usage; return 0; fi
  parse_sync_arguments "${CLI_ARGS[@]}" || return 2
  initialize_config || return 2
  trap sync_finish EXIT
  trap 'interrupted INT 130' INT
  trap 'interrupted TERM 143' TERM
  check_requirements || return 2
  if (( EUID != 0 )); then
    record_error '' 'stacks-sync.sh requires root privileges'
    return 2
  fi
  if ! command -v rclone >/dev/null 2>&1; then
    record_error '' 'rclone binary not found on host'
    return 2
  fi
  SYNC_REMOTE="${CLI_REMOTE:-$CLOUD_REMOTE}"
  safe_rclone_config || return 2
  verify_rclone_remote || return 2
  acquire_run_lock || return 1
  run_sync_targets
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  sync_main "$@"
fi
