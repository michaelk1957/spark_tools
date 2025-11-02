#!/usr/bin/env bash
# ===========================================================
# git_setup.sh - Initialize and push local folder to GitHub
#
# Usage:
#   git_setup.sh <directory_path> [repo_name]
#
# Examples:
#   git_setup.sh ~/dev/2-node
#   git_setup.sh ~/dev/AI_models AI-lab
#
# Options:
#   -h, --help   Show this help message and exit
#
# Description:
#   • Initializes a local Git repo if missing
#   • Checks if GitHub repo exists
#   • If not found, prints clear instructions and exits
#   • Commits all files (creates empty commit if needed)
#   • Pushes to: git@github.com:michaelk1957/<repo_name>.git
# ===========================================================

set -euo pipefail

# ---- Helper: print usage ----
usage() {
  sed -n '2,24p' "$0" | sed 's/^# //'
  exit 0
}

# ---- Handle --help / -h ----
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
fi

# ---- Validate args ----
if [[ $# -lt 1 ]]; then
  echo "❌ Missing argument: <directory_path>"
  echo "Use --help for usage."
  exit 1
fi

DIR_PATH="$1"
REPO_NAME="${2:-}"

# ---- Validate directory ----
if [[ ! -d "$DIR_PATH" ]]; then
  echo "❌ Error: Directory '$DIR_PATH' not found."
  exit 1
fi

cd "$DIR_PATH"
DIR_NAME=$(basename "$DIR_PATH")

# ---- Ask for repo name if not given ----
if [[ -z "$REPO_NAME" ]]; then
  read -rp "Enter GitHub repository name for '$DIR_NAME' (default: $DIR_NAME): " REPO_NAME
  REPO_NAME="${REPO_NAME:-$DIR_NAME}"
fi

echo "📁 Local directory: $DIR_PATH"
echo "📦 GitHub repository: $REPO_NAME"
echo

# ---- Ensure SSH works ----
echo "🔍 Checking GitHub SSH authentication..."
SSH_TEST=$(ssh -T git@github.com 2>&1 || true)
if echo "$SSH_TEST" | grep -q "Hi michaelk1957!"; then
  echo "✅ GitHub SSH authentication confirmed."
else
  echo "⚠️  SSH authentication not confirmed."
  echo "Run this once manually:"
  echo "   ssh -T git@github.com"
  echo "Then re-run this script."
  exit 1
fi

# ---- Check if remote repo exists ----
REMOTE_URL="git@github.com:michaelk1957/${REPO_NAME}.git"
if ! git ls-remote "$REMOTE_URL" &>/dev/null; then
  echo "❌ GitHub repository '$REPO_NAME' does not exist."
  echo
  echo "👉 Please create it manually at:"
  echo "   https://github.com/new"
  echo
  echo "   Repository name: ${REPO_NAME}"
  echo "   Owner: michaelk1957"
  echo "   Do NOT initialize with README, .gitignore, or license."
  echo
  echo "Then re-run this command:"
  echo "   $0 \"$DIR_PATH\" \"$REPO_NAME\""
  exit 1
else
  echo "✅ Repository exists on GitHub."
fi

# ---- Initialize git if needed ----
if [[ ! -d ".git" ]]; then
  echo "🧱 Initializing git repository..."
  git init
  git checkout -b main
else
  echo "✅ Git repository already initialized."
fi

# ---- Stage and commit ----
git add -A

# If repo has no commits yet, create initial commit (even if empty)
if ! git rev-parse HEAD >/dev/null 2>&1; then
  echo "🪄 Creating initial commit (repository had none)..."
  git commit --allow-empty -m "Initial empty commit for $REPO_NAME"
elif ! git diff --cached --quiet; then
  git commit -m "Auto-update on $(date +'%Y-%m-%d %H:%M:%S')"
else
  echo "ℹ️  No new changes to commit."
fi

# ---- Add or update remote ----
if git remote get-url origin >/dev/null 2>&1; then
  git remote set-url origin "$REMOTE_URL"
else
  git remote add origin "$REMOTE_URL"
fi

# ---- Push to GitHub ----
echo "⬆️  Pushing to GitHub..."
git branch -M main
if ! git push -u origin main; then
  echo "⚠️  Push failed — possible empty branch or missing permissions."
  echo "Try manually running:"
  echo "   git push -u origin main"
  exit 1
fi

echo
echo "✅ Done!"
echo "   Repository available at:"
echo "   https://github.com/michaelk1957/${REPO_NAME}"

