#!/usr/bin/env bash
set -euo pipefail

# ==============================================
# backup_all.sh - Combined Git and Docker Backup Script
# ==============================================

# Show help if requested
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat <<'EOF'
backup_all.sh - Combined Git and Docker Backup Script

USAGE:
  backup_all.sh

DESCRIPTION:
  Runs both git_backup.sh and docker_backup.sh in sequence to perform
  a complete backup of git repositories and Docker images.
  
  This script is designed to be run in crontab for automated backups.

ENVIRONMENT:
  LOG_FILE           Optional: Path to log file for output
                     If not set, outputs to stdout/stderr
  
  SKIP_GIT          If set to "1", skips git backup
  SKIP_DOCKER       If set to "1", skips docker backup

EXAMPLES:
  backup_all.sh                          # Run both backups interactively
  LOG_FILE=/var/log/backup.log backup_all.sh  # Log to file
  SKIP_DOCKER=1 backup_all.sh            # Only backup git repos

CRONTAB EXAMPLES:
  # Daily backup at 2 AM
  0 2 * * * /home/michael/spark1/dev/tools/backup_all.sh >> /home/michael/backup.log 2>&1
  
  # Every 6 hours
  0 */6 * * * /home/michael/spark1/dev/tools/backup_all.sh >> /home/michael/backup.log 2>&1

NOTES:
  - Requires both git_backup.sh and docker_backup.sh to be in the same directory
  - Exit code is 0 only if both backups succeed (unless skipped)
  - Timestamps are included in output for tracking
EOF
  exit 0
fi

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GIT_BACKUP_SCRIPT="$SCRIPT_DIR/git_backup.sh"
DOCKER_BACKUP_SCRIPT="$SCRIPT_DIR/docker_backup.sh"
HOST="$(hostname -s || echo host)"
TS="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"

SKIP_GIT="${SKIP_GIT:-0}"
SKIP_DOCKER="${SKIP_DOCKER:-0}"

# Track exit codes
GIT_EXIT_CODE=0
DOCKER_EXIT_CODE=0

echo "================================================"
echo "Combined Backup Script"
echo "================================================"
echo "Hostname: $HOST"
echo "Timestamp: $TS"
echo "================================================"
echo ""

# Validation
if [[ ! -f "$GIT_BACKUP_SCRIPT" ]]; then
  echo "❌ ERROR: git_backup.sh not found at: $GIT_BACKUP_SCRIPT"
  exit 1
fi

if [[ ! -f "$DOCKER_BACKUP_SCRIPT" ]]; then
  echo "❌ ERROR: docker_backup.sh not found at: $DOCKER_BACKUP_SCRIPT"
  exit 1
fi

if [[ ! -x "$GIT_BACKUP_SCRIPT" ]]; then
  echo "⚠️  WARNING: git_backup.sh is not executable, making it executable..."
  chmod +x "$GIT_BACKUP_SCRIPT"
fi

if [[ ! -x "$DOCKER_BACKUP_SCRIPT" ]]; then
  echo "⚠️  WARNING: docker_backup.sh is not executable, making it executable..."
  chmod +x "$DOCKER_BACKUP_SCRIPT"
fi

# Run Git Backup
if [[ "$SKIP_GIT" == "1" ]]; then
  echo "⊘ Skipping Git backup (SKIP_GIT=1)"
  echo ""
else
  echo "┌─────────────────────────────────────────────┐"
  echo "│  STEP 1: Git Repositories Backup           │"
  echo "└─────────────────────────────────────────────┘"
  echo ""
  
  if "$GIT_BACKUP_SCRIPT"; then
    echo ""
    echo "✓ Git backup completed successfully"
    GIT_EXIT_CODE=0
  else
    GIT_EXIT_CODE=$?
    echo ""
    echo "❌ Git backup FAILED with exit code: $GIT_EXIT_CODE"
  fi
  echo ""
fi

# Run Docker Backup
if [[ "$SKIP_DOCKER" == "1" ]]; then
  echo "⊘ Skipping Docker backup (SKIP_DOCKER=1)"
  echo ""
else
  echo "┌─────────────────────────────────────────────┐"
  echo "│  STEP 2: Docker Images Backup              │"
  echo "└─────────────────────────────────────────────┘"
  echo ""
  
  if "$DOCKER_BACKUP_SCRIPT"; then
    echo ""
    echo "✓ Docker backup completed successfully"
    DOCKER_EXIT_CODE=0
  else
    DOCKER_EXIT_CODE=$?
    echo ""
    echo "❌ Docker backup FAILED with exit code: $DOCKER_EXIT_CODE"
  fi
  echo ""
fi

# Final Summary
END_TS="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
echo "================================================"
echo "Backup Summary"
echo "================================================"
echo "Started:  $TS"
echo "Finished: $END_TS"
echo ""

if [[ "$SKIP_GIT" != "1" ]]; then
  if [[ $GIT_EXIT_CODE -eq 0 ]]; then
    echo "✓ Git backup: SUCCESS"
  else
    echo "❌ Git backup: FAILED (exit code: $GIT_EXIT_CODE)"
  fi
fi

if [[ "$SKIP_DOCKER" != "1" ]]; then
  if [[ $DOCKER_EXIT_CODE -eq 0 ]]; then
    echo "✓ Docker backup: SUCCESS"
  else
    echo "❌ Docker backup: FAILED (exit code: $DOCKER_EXIT_CODE)"
  fi
fi

echo "================================================"

# Exit with error if any backup failed
if [[ $GIT_EXIT_CODE -ne 0 ]] || [[ $DOCKER_EXIT_CODE -ne 0 ]]; then
  exit 1
fi

exit 0


