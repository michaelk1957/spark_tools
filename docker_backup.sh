#!/usr/bin/env bash
set -euo pipefail

# ==============================================
# docker_backup.sh - Docker Images to GHCR Backup Script
# ==============================================

# Show help if requested
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat <<'EOF'
docker_backup.sh - Docker Images to GHCR Backup Script

USAGE:
  docker_backup.sh [GITHUB_USERNAME]  (default: michaelk1957)

DESCRIPTION:
  Backs up all local Docker images to GitHub Container Registry (GHCR).
  
  For each Docker image found, the script will:
  1. Login to GHCR using token from GHCR_token.txt
  2. List all local Docker images
  3. Tag each image for GHCR (ghcr.io/username/imagename:tag)
  4. Push the images to GHCR
  5. Report success or failure for each image

  Images that are already tagged with ghcr.io will be pushed as-is.
  Other images will be retagged to ghcr.io/username/imagename:tag format.

ARGUMENTS:
  GITHUB_USERNAME    Your GitHub username for GHCR
                     Default: michaelk1957
                     Can also be set via GITHUB_USERNAME env variable

ENVIRONMENT:
  GITHUB_USERNAME    GitHub username if not provided as argument
  GHCR_TOKEN_FILE    Path to GHCR token file
                     Default: ./GHCR_token.txt

EXAMPLES:
  docker_backup.sh                      # Backup all images (uses default username)
  docker_backup.sh myusername           # Backup with custom username
  GITHUB_USERNAME=myuser docker_backup.sh  # Using env variable

NOTES:
  - Requires docker command to be available
  - GHCR_token.txt must contain a valid GitHub Personal Access Token
    with packages:write and packages:read permissions
  - Skips <none> images (dangling/untagged images)
  - Each image:tag combination is backed up individually
EOF
  exit 0
fi

# Configuration
GITHUB_USERNAME="${1:-${GITHUB_USERNAME:-michaelk1957}}"
GHCR_TOKEN_FILE="${GHCR_TOKEN_FILE:-$(dirname "$0")/GHCR_token.txt}"
HOST="$(hostname -s || echo host)"
TS="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"

# Validation
if [[ -z "$GITHUB_USERNAME" ]]; then
  echo "❌ ERROR: GitHub username could not be determined"
  echo "This should not happen with the default value set"
  exit 1
fi

if [[ ! -f "$GHCR_TOKEN_FILE" ]]; then
  echo "❌ ERROR: GHCR token file not found: $GHCR_TOKEN_FILE"
  echo "Create a file with your GitHub Personal Access Token"
  exit 1
fi

if ! command -v docker &> /dev/null; then
  echo "❌ ERROR: docker command not found"
  echo "Please install Docker first"
  exit 1
fi

# Read token
GHCR_TOKEN="$(cat "$GHCR_TOKEN_FILE" | tr -d '[:space:]')"
if [[ -z "$GHCR_TOKEN" ]]; then
  echo "❌ ERROR: GHCR token file is empty"
  exit 1
fi

echo "================================================"
echo "Docker Images Backup to GHCR"
echo "================================================"
echo "GitHub Username: $GITHUB_USERNAME"
echo "Hostname: $HOST"
echo "Timestamp: $TS"
echo "================================================"
echo ""

# Login to GHCR
echo "Logging into GHCR..."
if echo "$GHCR_TOKEN" | docker login ghcr.io -u "$GITHUB_USERNAME" --password-stdin 2>/dev/null; then
  echo "✓ Successfully logged into GHCR"
else
  echo "❌ FAILED to login to GHCR"
  echo "   Check your token and username"
  exit 1
fi
echo ""

# Get all docker images (excluding <none> tags)
mapfile -t IMAGES < <(docker images --format "{{.Repository}}:{{.Tag}}" | grep -v "<none>" | sort)

if [[ ${#IMAGES[@]} -eq 0 ]]; then
  echo "No Docker images found to backup"
  exit 0
fi

echo "Found ${#IMAGES[@]} image(s) to backup"
echo ""

# Counters
SUCCESS_COUNT=0
SKIP_COUNT=0
FAIL_COUNT=0

# Process each image
for image in "${IMAGES[@]}"; do
  echo "==> $image"
  
  # Skip if already a GHCR image
  if [[ "$image" == ghcr.io/* ]]; then
    echo "    Already tagged for GHCR, pushing directly..."
    PUSH_OUTPUT=$(docker push "$image" 2>&1)
    if echo "$PUSH_OUTPUT" | grep -q "digest:"; then
      echo "    ✓ Pushed successfully"
      ((SUCCESS_COUNT++))
    else
      echo "    ❌ PUSH FAILED"
      echo "$PUSH_OUTPUT" | sed 's/^/       /' | head -10
      ((FAIL_COUNT++))
    fi
    continue
  fi
  
  # Extract repository and tag
  REPO="${image%:*}"
  TAG="${image##*:}"
  
  # Create GHCR tag (lowercase username required by GHCR)
  GITHUB_USERNAME_LOWER="$(echo "$GITHUB_USERNAME" | tr '[:upper:]' '[:lower:]')"
  
  # Handle image names with slashes and colons (e.g., nvidia/cuda or registry.com:5000/image)
  # Convert to: ghcr.io/username/nvidia-cuda:tag or ghcr.io/username/registry.com-5000-image:tag
  CLEAN_REPO="$(echo "$REPO" | tr '/:' '-' | tr '[:upper:]' '[:lower:]')"
  GHCR_IMAGE="ghcr.io/$GITHUB_USERNAME_LOWER/$CLEAN_REPO:$TAG"
  
  echo "    Tagging as: $GHCR_IMAGE"
  if ! docker tag "$image" "$GHCR_IMAGE"; then
    echo "    ❌ TAGGING FAILED"
    ((FAIL_COUNT++))
    continue
  fi
  
  echo "    Pushing to GHCR..."
  PUSH_OUTPUT=$(docker push "$GHCR_IMAGE" 2>&1)
  if echo "$PUSH_OUTPUT" | grep -q "digest:"; then
    echo "    ✓ Pushed successfully"
    ((SUCCESS_COUNT++))
  else
    echo "    ❌ PUSH FAILED"
    echo "$PUSH_OUTPUT" | sed 's/^/       /' | head -10
    ((FAIL_COUNT++))
  fi
done

echo ""
echo "================================================"
echo "Backup Summary"
echo "================================================"
echo "Total images: ${#IMAGES[@]}"
echo "✓ Successfully pushed: $SUCCESS_COUNT"
echo "❌ Failed: $FAIL_COUNT"
echo "================================================"

if [[ $FAIL_COUNT -gt 0 ]]; then
  exit 1
fi

