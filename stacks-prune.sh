#!/usr/bin/env bash
# Local backup retention: runs restic forget [--prune] per enabled stack under the shared flock.
# stdout: JSON Lines; stderr: human-readable diagnostics.
set -Eeuo pipefail

PRUNE_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$PRUNE_SCRIPT_DIR/stacks-backup.sh"

prune_usage() {
  cat <<'HELP'
Usage:
  sudo bash stacks-prune.sh [-c FILE | --config FILE] [--stack NAME] [--dry-run] [--no-prune]
  bash stacks-prune.sh --help

Options:
  -c, --config FILE  Configuration file (overrides BACKUP_CONFIG).
                     Default: backup.env alongside the scripts.
  --stack NAME       Prune only STACKS_DIR/NAME; requires its .backup file.
                     Without this option, process all enabled stacks.
  --dry-run          Simulate restic forget without deleting snapshots or pruning packs.
  --no-prune         Run restic forget without --prune (do not repack/remove pack files).
  -h, --help         Show this help without contacting Docker.

Retention policy:
  Global defaults come from RETENTION_KEEP_{LAST,DAILY,WEEKLY,MONTHLY,YEARLY} in backup.env.
  Per-stack overrides in .backup (keep-last=N, keep-daily=N, keep-weekly=N,
  keep-monthly=N, keep-yearly=N) replace the global policy for that stack.
  Use retention=off in .backup to skip automatic rotation for a stack.

Examples:
  sudo bash stacks-prune.sh -c backup.env --dry-run
  sudo bash stacks-prune.sh -c backup.env --stack traefik-proxy --dry-run
  sudo bash stacks-prune.sh --stack traefik-proxy
HELP
}

parse_prune_arguments() {
  SELECTED_STACK=""
  PRUNE_DRY_RUN=0
  PRUNE_NO_PRUNE=0
  while (($#)); do
    case "$1" in
      --stack)
        if (($# < 2)) || [[ -z "$2" || "$2" == -* ]]; then
          printf 'ERROR: --stack requires a stack name\n' >&2
          prune_usage >&2
          return 2
        fi
        if [[ -n "$SELECTED_STACK" ]]; then
          printf 'ERROR: specify --stack only once\n' >&2
          prune_usage >&2
          return 2
        fi
        SELECTED_STACK="$2"
        shift 2 ;;
      --stack=*)
        if [[ -n "$SELECTED_STACK" || -z "${1#*=}" ]]; then
          printf 'ERROR: specify --stack once with a nonempty stack name\n' >&2
          prune_usage >&2
          return 2
        fi
        SELECTED_STACK="${1#*=}"
        shift ;;
      --dry-run)
        PRUNE_DRY_RUN=1
        shift ;;
      --no-prune)
        PRUNE_NO_PRUNE=1
        shift ;;
      *)
        printf 'ERROR: unknown option: %s\n' "$1" >&2
        prune_usage >&2
        return 2 ;;
    esac
  done
  if [[ -n "$SELECTED_STACK" && ( "$SELECTED_STACK" == */* || "$SELECTED_STACK" == .* || "$SELECTED_STACK" == -* || "$SELECTED_STACK" =~ [[:cntrl:]] ) ]]; then
    printf 'ERROR: --stack must name one immediate stack directory, without a path\n' >&2
    prune_usage >&2
    return 2
  fi
}

prune_finish() {
  local code=$?
  trap - EXIT
  trap '' INT TERM
  cleanup_container || code=1
  [[ -z "$RUN_TEMP" ]] || rm -rf -- "$RUN_TEMP"
  flush_events
  exit "$code"
}

# Resolve effective retention flags for one stack.
# Sets PRUNE_SKIP (0|1) and PRUNE_ARGS (array of --keep-* flags).
resolve_retention_policy() {
  local name="$1" descriptor="$STACKS_DIR/$1/.backup"
  local line rkey rval retention_off_seen=0 keep_seen=0
  local -A stack_keep=()
  PRUNE_SKIP=0
  PRUNE_ARGS=()

  if ! safe_directory "$STACKS_DIR/$name" || [[ -L "$descriptor" || ! -f "$descriptor" || ! -r "$descriptor" ]]; then
    record_error "$name" 'descriptor or stack inaccessible or linked'
    return 1
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]] && continue
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ "$line" == retention=* ]]; then
      rval="${line#retention=}"
      if [[ "$rval" != off ]] || ((retention_off_seen)); then
        record_error "$name" "invalid or duplicate retention directive: $line"
        return 1
      fi
      retention_off_seen=1
      continue
    fi
    if [[ "$line" =~ ^(keep-last|keep-daily|keep-weekly|keep-monthly|keep-yearly)=(.*)$ ]]; then
      rkey="${BASH_REMATCH[1]}"
      rval="${BASH_REMATCH[2]}"
      if [[ -n "${stack_keep[$rkey]:-}" || ! "$rval" =~ ^[0-9]+$ ]]; then
        record_error "$name" "invalid or duplicate retention directive: $line"
        return 1
      fi
      stack_keep["$rkey"]="$rval"
      keep_seen=1
      continue
    fi
  done < "$descriptor"

  if ((retention_off_seen && keep_seen)); then
    record_error "$name" 'retention=off cannot be combined with keep-* directives'
    return 1
  fi
  if ((retention_off_seen)); then
    PRUNE_SKIP=1
    return 0
  fi

  if ((keep_seen)); then
    for rkey in keep-last keep-daily keep-weekly keep-monthly keep-yearly; do
      rval="${stack_keep[$rkey]:-0}"
      if (( rval > 0 )); then
        PRUNE_ARGS+=("--$rkey" "$rval")
      fi
    done
    if ((${#PRUNE_ARGS[@]} == 0)); then
      record_error "$name" 'at least one keep-* directive must be greater than 0 (or use retention=off)'
      return 1
    fi
    return 0
  fi

  # Fall back to global policy from backup.env / environment.
  local -A global_map=(
    [keep-last]="${RETENTION_KEEP_LAST:-0}"
    [keep-daily]="${RETENTION_KEEP_DAILY:-0}"
    [keep-weekly]="${RETENTION_KEEP_WEEKLY:-0}"
    [keep-monthly]="${RETENTION_KEEP_MONTHLY:-0}"
    [keep-yearly]="${RETENTION_KEEP_YEARLY:-0}"
  )
  for rkey in keep-last keep-daily keep-weekly keep-monthly keep-yearly; do
    rval="${global_map[$rkey]}"
    if [[ ! "$rval" =~ ^[0-9]+$ ]]; then
      record_error "$name" "invalid global retention value for $rkey"
      return 1
    fi
    if (( rval > 0 )); then
      PRUNE_ARGS+=("--$rkey" "$rval")
    fi
  done
  if ((${#PRUNE_ARGS[@]} == 0)); then
    record_error "$name" 'no retention policy configured (set RETENTION_KEEP_* or stack keep-*)'
    return 1
  fi
}

prune_stack() {
  local name="$1" start=$SECONDS result=0 do_prune=0 counts kept removed
  local -a cmd

  resolve_retention_policy "$name" || return 1
  if ((PRUNE_SKIP)); then
    log_info "STACK $name: prune skipped (retention=off)"
    emit_event 'prune_skipped' "$name" 'skipped' 'retention=off'
    return 0
  fi

  check_repository "$name"
  if [[ "$REPO_STATUS" == not_initialized ]]; then
    log_info "STACK $name: prune skipped (repository not initialized)"
    emit_event 'prune_skipped' "$name" 'skipped' 'not_initialized'
    return 0
  fi
  if [[ "$REPO_STATUS" != ready ]]; then
    record_error "$name" "repository not ready for prune ($REPO_STATUS)"
    return 1
  fi

  cmd=(forget --json --group-by host "${PRUNE_ARGS[@]}")
  if ((PRUNE_DRY_RUN)); then
    cmd+=(--dry-run)
  elif ((! PRUNE_NO_PRUNE)); then
    cmd+=(--prune)
    do_prune=1
  fi

  log_info "STACK $name: running retention (${PRUNE_ARGS[*]}; dry_run=$PRUNE_DRY_RUN; prune=$do_prune)"
  emit_event 'prune_started' "$name" 'started' "dry_run=$PRUNE_DRY_RUN; prune=$do_prune"
  run_engine "$name" prune "$RESTIC_PRUNE_TIMEOUT" "${cmd[@]}" || result=$?
  if ((result)); then
    record_error "$name" "prune failed (exit=$result)"
    emit_event 'prune_complete' "$name" 'error' "exit=$result; dry_run=$PRUNE_DRY_RUN; duration_s=$((SECONDS-start))"
    return 1
  fi

  # restic forget --json emits one JSON array (or null for empty repo) on line 1;
  # with --prune, additional plain-text prune lines may follow.
  counts="$(head -n 1 -- "$ENGINE_OUTPUT" | jq -er '
    if . == null then "0 0"
    elif type == "array" then
      ([.[] | (.keep // []) | length] | add // 0 | tostring) + " " +
      ([.[] | (.remove // []) | length] | add // 0 | tostring)
    else error("invalid forget output") end
  ' 2>/dev/null)" || counts="unknown unknown"
  kept="${counts%% *}"
  removed="${counts#* }"

  log_info "STACK $name: prune complete (kept=$kept, removed=$removed, dry_run=$PRUNE_DRY_RUN, $((SECONDS-start))s)"
  emit_event 'prune_complete' "$name" 'success' "kept=$kept; removed=$removed; dry_run=$PRUNE_DRY_RUN; prune=$do_prune; duration_s=$((SECONDS-start))"
}

run_prune_targets() {
  local stack name overall=0 processed=0 skipped=0
  local -a targets=()

  if ! safe_directory "$STACKS_DIR"; then
    record_error '' 'stack directory inaccessible or linked'
    return 1
  fi

  if [[ -n "${SELECTED_STACK:-}" ]]; then
    name="$SELECTED_STACK"
    stack="$STACKS_DIR/$name/"
    if ! safe_directory "$stack"; then
      record_error "$name" 'selected stack directory missing, inaccessible or linked'
      return 1
    fi
    if [[ -L "$stack.backup" || ! -f "$stack.backup" ]]; then
      record_error "$name" 'selected stack has no valid .backup descriptor'
      return 1
    fi
    targets+=("$name")
  else
    shopt -s nullglob
    for stack in "$STACKS_DIR"/*/; do
      [[ -d "$stack" ]] || continue
      name="$(basename "$stack")"
      if [[ -L "$stack.backup" ]]; then
        record_error "$name" 'descriptor must be a regular file, not a link'
        overall=1
        continue
      fi
      [[ -f "$stack.backup" ]] || continue
      targets+=("$name")
    done
  fi

  if ((${#targets[@]} == 0)); then
    record_error '' 'no enabled stacks found for prune'
    return 1
  fi

  for name in "${targets[@]}"; do
    PRUNE_SKIP=0
    if prune_stack "$name"; then
      if ((PRUNE_SKIP)) || [[ "$REPO_STATUS" == not_initialized ]]; then
        skipped=$((skipped + 1))
      else
        processed=$((processed + 1))
      fi
    else
      overall=1
    fi
  done

  if ((overall)); then
    emit_event 'prune_summary' '' 'error' "processed=$processed; skipped=$skipped; errors=$ERRORS"
    return 1
  fi
  emit_event 'prune_summary' '' 'success' "processed=$processed; skipped=$skipped; dry_run=$PRUNE_DRY_RUN"
  log_info "PRUNE SUMMARY: $processed stack(s) processed, $skipped skipped (dry_run=$PRUNE_DRY_RUN)"
}

prune_main() {
  parse_config_arguments "$@" || { prune_usage >&2; return 2; }
  if ((CLI_HELP)); then prune_usage; return 0; fi
  parse_prune_arguments "${CLI_ARGS[@]}" || return 2
  initialize_config || return 2
  trap prune_finish EXIT
  trap 'interrupted INT 130' INT
  trap 'interrupted TERM 143' TERM
  check_requirements || return 2
  if (( EUID != 0 )); then
    record_error '' 'stacks-prune.sh requires root privileges'
    return 2
  fi
  detect_restic || return 2
  if ! safe_password; then
    record_error '' 'Restic password file missing or unreadable'
    return 2
  fi
  acquire_run_lock || return 1
  run_prune_targets
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  prune_main "$@"
fi
