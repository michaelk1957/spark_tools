#!/usr/bin/env bash
set -euo pipefail

# Unified restic -> Google Drive (rclone) backup. Profiles: wsl, mk-spark1
# (mk-spark2 is accepted but not supported yet). Based on backup-projects.sh.
# The profile is mandatory, explicit, and checked for consistency with the host.

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
ORIG_ARGS=("$@")

show_help() {
  cat <<'EOF'
Usage:
  backup.sh [--dry-run] [--verbose] <wsl|mk-spark1|mk-spark2>
  backup.sh -h | --help

Profiles:
  wsl        Whole home directory  -> rclone:gdrive-mk:wsl_backup
               sources:    ~/
               exclusions: ~/.cache/restic
               log:        backup-wsl.log
  mk-spark1  Project trees + ~/.claude (full Claude Code environment: session
             transcripts for 'claude --resume', settings, history, plugins,
             file-history, .credentials.json)  -> rclone:gdrive-mk:mk-spark1_backup
               sources:    ~/Data ~/dev/llm_projects ~/dev/tools ~/.claude
               exclusions: none
               log:        backup-mk-spark1.log
  mk-spark2  Accepted but not supported yet (aborts with a message).

The profile must match the host: 'mk-spark1' only runs on host mk-spark1, and
'wsl' refuses to run on a spark host. If 'wsl' is used on a host that is neither
mk-spark1 nor mk-spark2, the hostname is shown and confirmation is requested.

Options (may appear before or after the profile):
  --dry-run    restic dry-run: show what would happen, create no snapshot.
  --verbose    List new and changed files during the backup.
  -h, --help   This help.

Recommended (redirect output to a log yourself; do NOT append "&"):
  ./backup.sh wsl       >> backup-wsl.log 2>&1
  ./backup.sh mk-spark1 >> backup-mk-spark1.log 2>&1

The script detaches into a separate session with 'setsid -f' because restic's
rclone backend can interfere with an interactive SSH shell when backgrounded.
The parent exits immediately; the detached child inherits stdout/stderr.

Monitor:            tail -f <logfile>
Running?            pgrep -af 'restic|rclone.*serve'
Progress update:    kill -USR1 "$(pgrep -o -x restic)"
List snapshots:     restic --repo <repo> --password-file <pwfile> snapshots
EOF
}

usage_error() { echo "Error: $*" >&2; echo "Run '$0 --help' for usage." >&2; exit 2; }
die()         { echo "Error: $*" >&2; exit 1; }

# --- Parse arguments (options before or after the profile) ---
PROFILE=""
DRY_RUN=false
VERBOSE=false
for arg in "$@"; do
  case "$arg" in
    -h|--help)     show_help; exit 0 ;;
    --dry-run)     DRY_RUN=true ;;
    --verbose)     VERBOSE=true ;;
    -*)            usage_error "Unknown option: $arg" ;;
    wsl|mk-spark1|mk-spark2)
      [[ -n "$PROFILE" ]] && usage_error "Only one profile may be given (have '$PROFILE', got '$arg')"
      PROFILE="$arg" ;;
    *)
      [[ -n "$PROFILE" ]] && usage_error "Unexpected argument: $arg"
      usage_error "Unknown profile: $arg (expected 'wsl', 'mk-spark1', or 'mk-spark2')" ;;
  esac
done
[[ -n "$PROFILE" ]] || usage_error "Missing required profile (wsl|mk-spark1|mk-spark2)"

# --- Validate HOME before it is used (the profile case dereferences it) ---
[[ -n "${HOME:-}" ]] || die "HOME is not set or is empty"
RESTIC_PASSWORD_FILE="$HOME/.config/restic/gdrive-mk_password"

# --- Host / profile consistency (parent only: the wsl prompt needs a terminal,
# which the detached child does not have). ---
if [[ "${BACKUP_DETACHED:-0}" != "1" ]]; then
  HOST="$(hostname -s 2>/dev/null || hostname)"
  case "$PROFILE" in
    mk-spark2)
      die "profile 'mk-spark2' is not supported yet (host '$HOST'). Aborting." ;;
    mk-spark1)
      [[ "$HOST" == "mk-spark1" ]] \
        || die "profile 'mk-spark1' does not match host '$HOST'. Aborting." ;;
    wsl)
      if [[ "$HOST" == "mk-spark1" || "$HOST" == "mk-spark2" ]]; then
        die "profile 'wsl' selected on spark host '$HOST'. Aborting."
      fi
      # Non-spark host: probably WSL, but confirm on the terminal before running.
      { : >/dev/tty; } 2>/dev/null \
        || die "wsl backup needs interactive confirmation but no terminal is available (host '$HOST')."
      printf "Host is '%s' (not mk-spark1/mk-spark2). Really run the wsl backup? [y/N] " "$HOST" >/dev/tty
      read -r reply </dev/tty || reply="n"
      [[ "$reply" == [yY] || "$reply" == [yY][eE][sS] ]] \
        || die "wsl backup not confirmed for host '$HOST'. Aborting." ;;
  esac
fi

# --- Profile configuration ---
case "$PROFILE" in
  wsl)
    REPO="rclone:gdrive-mk:wsl_backup"
    LOG_FILE_NAME="backup-wsl.log"
    SOURCES=("$HOME")
    EXCLUDES=("$HOME/.cache/restic")
    ;;
  mk-spark1)
    REPO="rclone:gdrive-mk:mk-spark1_backup"
    LOG_FILE_NAME="backup-mk-spark1.log"
    SOURCES=("$HOME/Data" "$HOME/dev/llm_projects" "$HOME/dev/tools" "$HOME/.claude")
    EXCLUDES=()
    ;;
esac

# --- Validation ---
for cmd in restic rclone setsid; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found in PATH: $cmd"
done
[[ -f "$RESTIC_PASSWORD_FILE" ]] || die "restic password file not found: $RESTIC_PASSWORD_FILE"
[[ -r "$RESTIC_PASSWORD_FILE" ]] || die "restic password file is not readable: $RESTIC_PASSWORD_FILE"
for src in "${SOURCES[@]}"; do
  [[ -e "$src" ]] || die "backup source does not exist: $src"
  [[ -r "$src" ]] || die "backup source is not readable: $src"
done

# --- Detach once into a separate session, then re-run (see comment above). ---
# BACKUP_DETACHED is an internal flag marking the relaunched child.
if [[ "${BACKUP_DETACHED:-0}" != "1" ]]; then
  setsid -f env \
    BACKUP_DETACHED=1 \
    "$SCRIPT_PATH" "${ORIG_ARGS[@]}" \
    </dev/null
  exit 0
fi

# --- Startup summary (no secrets) ---
echo "==== backup start at $(date '+%Y-%m-%d %H:%M:%S') ===="
echo "==================== backup.sh ===================="
echo "Profile:       $PROFILE"
echo "Repository:    $REPO"
echo "Log file:      $LOG_FILE_NAME"
echo "Sources:"
printf '  - %s\n' "${SOURCES[@]}"
if [[ ${#EXCLUDES[@]} -gt 0 ]]; then
  echo "Exclusions:"
  printf '  - %s\n' "${EXCLUDES[@]}"
else
  echo "Exclusions:    none"
fi
echo "Dry-run:       $DRY_RUN"
echo "Verbose:       $VERBOSE"
echo "==================================================="

# --- Build and run restic (array, never a string; no eval) ---
cmd=(restic --repo "$REPO" --password-file "$RESTIC_PASSWORD_FILE" backup)
[[ "$DRY_RUN" == true ]] && cmd+=(--dry-run)
[[ "$VERBOSE" == true ]] && cmd+=(--verbose=2)
for e in "${EXCLUDES[@]}"; do cmd+=(--exclude "$e"); done
cmd+=("${SOURCES[@]}")

# Run restic, capturing its exit status so we can emit the completion delimiter
# and still exit with restic's own code. (set -e is paused only around the run.)
set +e
if [[ "$VERBOSE" == true ]]; then
  "${cmd[@]}" | sed -u '/^unchanged[[:space:]]/d'
  rc=${PIPESTATUS[0]}
else
  "${cmd[@]}"
  rc=$?
fi
set -e

echo "==== backup done  at $(date '+%Y-%m-%d %H:%M:%S') ===="
exit "$rc"
