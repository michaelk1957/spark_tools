#!/usr/bin/env bash
set -euo pipefail

# ==============================================
# git_autobackup.sh - Automatic Git Backup Script
# ==============================================

# Show help if requested
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat <<'EOF'
git_autobackup.sh - Automatic Git Backup Script

USAGE:
  git_autobackup.sh [ROOT_DIR]

DESCRIPTION:
  Automatically backs up all git repositories found in subdirectories
  by committing staged changes and pushing to their origin remotes.

  #!/usr/bin/env bash
set -euo pipefail

# ==============================================
# git_autobackup.sh - Automatic Git Backup Script
# ==============================================

# Show help if requested
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat <<'EOF'
git_autobackup.sh - Automatic Git Backup Script

USAGE:
  git_autobackup.sh [ROOT_DIR]

DESCRIPTION:
  Automatically backs up all git repositories found in subdirectories
  by committing staged changes and pushing to their origin remotes.

  For each git repository found, the script will:
  1. Check if it's a valid git repository with a .git directory
  2. Verify it's not in detached HEAD state
  3. Ensure an 'origin' remote is configured
  4. Stage all changes (git add -A)
  5. Commit changes if any exist with timestamp
  6. Push new commits (including any previously unpushed ones)

  Directories without git repositories will be skipped with a warning.

ARGUMENTS:
  ROOT_DIR    Root directory to search for git repositories
              Default: $HOME/dev

EXAMPLES:
  git_autobackup.sh              # Backup all repos in $HOME/dev
  git_autobackup.sh /path/to/dev # Backup repos in a custom dir

NOTES:
  - Only processes directories that are already git repositories
  - Does NOT initialize new git repositories
  - Skips repositories without an 'origin' remote configured
  - Skips repositories in detached HEAD state
  - Commit message format: [auto] HOSTNAME TIMESTAMP
EOF
  exit 0
fi

ROOT="${1:-$HOME/dev}"
HOST="$(hostname -s || echo host)"
TS="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
PREFIX="[auto] $HOST $TS"

# Collect directories
mapfile -t ALL_DIRS < <(find "$ROOT" -mindepth 1 -maxdepth 1 -type d | sort)
mapfile -t REPOS < <(find "$ROOT" -type d -name .git -prune -print | sed 's#/.git$##' | sort)

echo "Checking for non-backed-up directories..."
for dir in "${ALL_DIRS[@]}"; do
  if [[ ! -d "$dir/.git" ]]; then
    echo "⚠️  WARNING: $(basename "$dir") - Not a git repository (not backed up)"
  fi
done
echo ""

# Process each git repo
for repo in "${REPOS[@]}"; do
  echo "==> $repo"
  [ -d "$repo/.git" ] || continue

  BRANCH="$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '')"
  if [[ -z "$BRANCH" || "$BRANCH" == "HEAD" ]]; then
    echo "    (detached HEAD; skipping push)"
    continue
  fi

  if ! git -C "$repo" remote get-url origin >/dev/null 2>&1; then
    echo "    (no origin remote; skipping)"
    continue
  fi

  # Stage everything
  git -C "$repo" add -A

  # Commit if there are changes
  if ! git -C "$repo" diff --cached --quiet; then
    git -C "$repo" commit -m "$PREFIX"
  fi

  # Always check for unpushed commits
  if ! git -C "$repo" fetch origin "$BRANCH" >/dev/null 2>&1; then
    echo "    ⚠️  Warning: could not fetch origin (network or auth issue)"
  fi

  if ! git -C "$repo" diff --quiet origin/"$BRANCH".."$BRANCH"; then
    echo "    Found unpushed commits, pushing to origin/$BRANCH..."
    if git -C "$repo" push origin "$BRANCH"; then
      echo "    ✓ Pushed successfully"
    else
      echo "    ❌ PUSH FAILED for $repo"
      echo "       (common causes: authentication, repo permissions, no network)"
    fi
  else
    echo "    (no changes and no unpushed commits)"
  fi
done
