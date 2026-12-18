#!/usr/bin/env bash
# End-to-end backup pipeline: backup -> prune -> cloud sync -> log cleanup -> Uptime Kuma push.
# stdout: JSON Lines; stderr: human-readable diagnostics.
set -Eeuo pipefail

RUN_ALL_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$RUN_ALL_SCRIPT_DIR/stacks-backup.sh"

run_all_usage() {
  cat <<'HELP'
Usage:
  sudo bash stacks-run-all.sh [-c FILE | --config FILE] [--stack NAME] [--remote NAME] [--dry-run] [--no-notify]
  bash stacks-run-all.sh --help

Options:
  -c, --config FILE  Configuration file (overrides BACKUP_CONFIG).
                     Default: backup.env alongside the scripts.
  --stack NAME       Run pipeline only for one stack/repository.
  --remote NAME      Override CLOUD_REMOTE for the sync phase.
  --dry-run          Run --check, prune --dry-run and sync --dry-run; skip log cleanup and push notification.
  --no-notify        Skip Uptime Kuma push notification even if NOTIFY_PUSH_URL is set.
  -h, --help         Show this help without contacting Docker, rclone or Uptime Kuma.

Behavior:
  1. Backup: runs stacks-backup.sh --backup (or --check in --dry-run).
  2. Prune:  runs stacks-prune.sh only if Backup succeeded (avoids deleting snapshots after backup errors).
  3. Sync:   runs stacks-sync.sh if CLOUD_REMOTE (or --remote) is set, even if one stack failed backup,
             so healthy repositories are still pushed off-site.
  4. Logs:   deletes *.log files older than LOG_RETENTION_DAYS in BACKUP_LOG_DIR (if > 0).
  5. Notify: sends Uptime Kuma push (status=up or status=down) if NOTIFY_PUSH_URL is set in backup.env.

Examples:
  sudo bash stacks-run-all.sh -c backup.env --dry-run
  sudo bash stacks-run-all.sh -c backup.env --stack nospace.net --no-notify
  sudo bash stacks-run-all.sh -c /opt/restic-manager/backup.env
HELP
}

parse_run_all_arguments() {
  SELECTED_STACK=""
  CLI_REMOTE=""
  PIPELINE_DRY_RUN=0
  PIPELINE_NO_NOTIFY=0
  while (($#)); do
    case "$1" in
      --stack)
        if (($# < 2)) || [[ -z "$2" || "$2" == -* ]]; then
          printf 'ERROR: --stack requires a stack name\n' >&2
          run_all_usage >&2
          return 2
        fi
        [[ -z "$SELECTED_STACK" ]] || { printf 'ERROR: specify --stack only once\n' >&2; run_all_usage >&2; return 2; }
        SELECTED_STACK="$2"
        shift 2 ;;
      --stack=*)
        [[ -z "$SELECTED_STACK" && -n "${1#*=}" ]] || { printf 'ERROR: specify --stack once with a nonempty stack name\n' >&2; run_all_usage >&2; return 2; }
        SELECTED_STACK="${1#*=}"
        shift ;;
      --remote)
        if (($# < 2)) || [[ -z "$2" || "$2" == -* ]]; then
          printf 'ERROR: --remote requires a remote name\n' >&2
          run_all_usage >&2
          return 2
        fi
        [[ -z "$CLI_REMOTE" ]] || { printf 'ERROR: specify --remote only once\n' >&2; run_all_usage >&2; return 2; }
        CLI_REMOTE="$2"
        shift 2 ;;
      --remote=*)
        [[ -z "$CLI_REMOTE" && -n "${1#*=}" ]] || { printf 'ERROR: specify --remote once with a nonempty remote name\n' >&2; run_all_usage >&2; return 2; }
        CLI_REMOTE="${1#*=}"
        shift ;;
      --dry-run)
        PIPELINE_DRY_RUN=1
        shift ;;
      --no-notify)
        PIPELINE_NO_NOTIFY=1
        shift ;;
      *)
        printf 'ERROR: unknown option: %s\n' "$1" >&2
        run_all_usage >&2
        return 2 ;;
    esac
  done
  if [[ -n "$SELECTED_STACK" && ( "$SELECTED_STACK" == */* || "$SELECTED_STACK" == .* || "$SELECTED_STACK" == -* || "$SELECTED_STACK" =~ [[:cntrl:]] ) ]]; then
    printf 'ERROR: --stack must name one immediate stack directory, without a path\n' >&2
    run_all_usage >&2
    return 2
  fi
  if [[ -n "$CLI_REMOTE" && ( ! "$CLI_REMOTE" =~ ^[A-Za-z0-9._-]+$ || "$CLI_REMOTE" == -* ) ]]; then
    printf 'ERROR: invalid --remote name\n' >&2
    run_all_usage >&2
    return 2
  fi
}

run_all_finish() {
  local code=$?
  trap - EXIT
  trap '' INT TERM
  flush_events
  exit "$code"
}

# Normalizes NOTIFY_PUSH_URL into PUSH_URL by stripping any '?...' query string
# so users can paste the full URL directly from Uptime Kuma.
# Returns: 0 = valid URL loaded; 1 = not configured (skip silently); 2 = invalid URL.
resolve_push_url() {
  local url="${NOTIFY_PUSH_URL:-}"
  PUSH_URL=""
  [[ -n "$url" ]] || return 1
  url="${url%%\?*}"
  if [[ ! "$url" =~ ^https?://[^[:space:]]+$ || "$url" =~ [[:cntrl:]] ]]; then
    log_warn 'invalid NOTIFY_PUSH_URL format'
    return 2
  fi
  PUSH_URL="$url"
  return 0
}

send_kuma_push() {
  local status="$1" msg="$2" ping_ms="$3" rc=0
  if ((PIPELINE_NO_NOTIFY)); then
    log_info 'NOTIFY: skipped (--no-notify)'
    return 0
  fi
  resolve_push_url || rc=$?
  if ((rc == 1)); then
    log_info 'NOTIFY: skipped (NOTIFY_PUSH_URL not configured)'
    return 0
  elif ((rc != 0)); then
    emit_event 'notify_complete' '' 'error' 'invalid_push_url'
    return 1
  fi
  if ! command -v curl >/dev/null 2>&1; then
    log_warn 'NOTIFY: curl unavailable; cannot send Uptime Kuma push'
    emit_event 'notify_complete' '' 'error' 'curl_unavailable'
    return 1
  fi
  if curl -fsS --max-time "$NOTIFY_TIMEOUT" --retry 3 --retry-delay 5 \
      --get \
      --data-urlencode "status=$status" \
      --data-urlencode "msg=$msg" \
      --data-urlencode "ping=$ping_ms" \
      "$PUSH_URL" >/dev/null 2>&1; then
    log_info "NOTIFY: Uptime Kuma push sent (status=$status)"
    emit_event 'notify_complete' '' 'success' "status=$status"
    return 0
  else
    log_warn "NOTIFY: Uptime Kuma push failed (status=$status)"
    emit_event 'notify_complete' '' 'error' "status=$status; curl_failed"
    return 1
  fi
}

cleanup_old_logs() {
  if [[ -z "$LOG_RETENTION_DAYS" || "$LOG_RETENTION_DAYS" == 0 ]]; then
    return 0
  fi
  if [[ ! -d "$BACKUP_LOG_DIR" ]]; then
    return 0
  fi
  if ! safe_directory "$BACKUP_LOG_DIR" || [[ ! -O "$BACKUP_LOG_DIR" ]] ||
      [[ "$(stat -c %a -- "$BACKUP_LOG_DIR")" != 700 ]]; then
    log_warn "LOG CLEANUP: skipped (directory not owned by current user with mode 700)"
    return 0
  fi
  find "$BACKUP_LOG_DIR" -maxdepth 1 -type f -name '*.log' -mtime "+$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
}

run_phase_cmd() {
  "$@"
}

run_pipeline() {
  local start=$SECONDS overall=0
  local backup_st=error prune_st=skipped sync_st=skipped
  local -a common_args=(-c "$BACKUP_CONFIG")
  local -a b_cmd p_cmd s_cmd
  local effective_remote="${CLI_REMOTE:-$CLOUD_REMOTE}"

  [[ -z "$SELECTED_STACK" ]] || common_args+=(--stack "$SELECTED_STACK")

  # 1. Backup (or --check in dry-run)
  if ((PIPELINE_DRY_RUN)); then
    b_cmd=(bash "$RUN_ALL_SCRIPT_DIR/stacks-backup.sh" "${common_args[@]}" --check)
  else
    b_cmd=(bash "$RUN_ALL_SCRIPT_DIR/stacks-backup.sh" "${common_args[@]}" --backup)
  fi
  log_info "PIPELINE [1/3]: starting backup (dry_run=$PIPELINE_DRY_RUN)"
  if run_phase_cmd "${b_cmd[@]}"; then
    backup_st=ok
  else
    backup_st=error
    overall=1
  fi

  # 2. Prune (only if backup succeeded)
  if [[ "$backup_st" == ok ]]; then
    p_cmd=(bash "$RUN_ALL_SCRIPT_DIR/stacks-prune.sh" "${common_args[@]}")
    ((PIPELINE_DRY_RUN)) && p_cmd+=(--dry-run)
    log_info "PIPELINE [2/3]: starting prune (dry_run=$PIPELINE_DRY_RUN)"
    if run_phase_cmd "${p_cmd[@]}"; then
      prune_st=ok
    else
      prune_st=error
      overall=1
    fi
  else
    log_warn 'PIPELINE [2/3]: prune skipped because backup failed'
  fi

  # 3. Sync (run if a cloud remote is configured, even if one stack failed backup)
  if [[ -n "$effective_remote" ]]; then
    s_cmd=(bash "$RUN_ALL_SCRIPT_DIR/stacks-sync.sh" "${common_args[@]}")
    [[ -z "$CLI_REMOTE" ]] || s_cmd+=(--remote "$CLI_REMOTE")
    ((PIPELINE_DRY_RUN)) && s_cmd+=(--dry-run)
    log_info "PIPELINE [3/3]: starting cloud sync (remote=$effective_remote, dry_run=$PIPELINE_DRY_RUN)"
    if run_phase_cmd "${s_cmd[@]}"; then
      sync_st=ok
    else
      sync_st=error
      overall=1
    fi
  else
    log_info 'PIPELINE [3/3]: sync skipped (no CLOUD_REMOTE configured)'
  fi

  local elapsed=$((SECONDS - start))
  local ping_ms=$((elapsed * 1000))

  if ((! PIPELINE_DRY_RUN)); then
    cleanup_old_logs
    if ((overall == 0)); then
      send_kuma_push 'up' "OK: backup=$backup_st prune=$prune_st sync=$sync_st (${elapsed}s)" "$ping_ms" || true
    else
      send_kuma_push 'down' "FAIL: backup=$backup_st prune=$prune_st sync=$sync_st (${elapsed}s)" "$ping_ms" || true
    fi
  fi

  if ((overall)); then
    emit_event 'pipeline_summary' '' 'error' "backup=$backup_st; prune=$prune_st; sync=$sync_st; dry_run=$PIPELINE_DRY_RUN; duration_s=$elapsed"
    log_error "PIPELINE SUMMARY: FAILED (backup=$backup_st, prune=$prune_st, sync=$sync_st, ${elapsed}s)"
    return 1
  fi
  emit_event 'pipeline_summary' '' 'success' "backup=$backup_st; prune=$prune_st; sync=$sync_st; dry_run=$PIPELINE_DRY_RUN; duration_s=$elapsed"
  log_info "PIPELINE SUMMARY: OK (backup=$backup_st, prune=$prune_st, sync=$sync_st, ${elapsed}s)"
}

run_all_main() {
  parse_config_arguments "$@" || { run_all_usage >&2; return 2; }
  if ((CLI_HELP)); then run_all_usage; return 0; fi
  parse_run_all_arguments "${CLI_ARGS[@]}" || return 2
  initialize_config || return 2
  trap run_all_finish EXIT
  trap 'interrupted INT 130' INT
  trap 'interrupted TERM 143' TERM
  check_requirements || return 2
  if (( EUID != 0 )); then
    record_error '' 'stacks-run-all.sh requires root privileges'
    return 2
  fi
  run_pipeline
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  run_all_main "$@"
fi
