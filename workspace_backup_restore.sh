#!/bin/bash
# workspace-backup.sh
# Backup or restore workspace (home, Docker, packages) with progress.
# Author: Michael Kagan

show_help() {
cat << EOF
Usage: $(basename "$0") [--backup | --restore] --dir <PATH>

Backup or restore your entire workspace including:
  • Home directory (with hidden files)
  • Docker images and volumes
  • Installed package list
  • Basic system info

REQUIRED:
  --backup           Run in backup mode
  --restore          Run in restore mode
  --dir PATH         Target directory (backup destination or restore source)

OPTIONS:
  -h, --help         Show this help message

EXAMPLES:
  $(basename "$0") --backup --dir /mnt/usb
  $(basename "$0") --restore --dir /mnt/usb/system_backup_20251019
EOF
}

# --- Parse args ---
MODE=""
DIR=""
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --backup) MODE="backup"; shift ;;
    --restore) MODE="restore"; shift ;;
    --dir) DIR="$2"; shift 2 ;;
    -h|--help) show_help; exit 0 ;;
    *) echo "Unknown option: $1"; show_help; exit 1 ;;
  esac
done

if [[ -z "$MODE" || -z "$DIR" ]]; then
  echo "❌ Error: Must specify --backup or --restore and --dir <PATH>"
  show_help
  exit 1
fi

DATE=$(date +%Y%m%d_%H%M)
BACKUP_DIR="$DIR/system_backup_$DATE"

# Helper to print headers
section() { echo -e "\n🟦 $1\n------------------------------------------------------------"; }

# Detect Docker & pv
docker_available=false
if command -v docker &>/dev/null; then docker_available=true; fi
use_pv=false
if command -v pv &>/dev/null; then use_pv=true; fi

# =====================================================================
# BACKUP MODE
# =====================================================================
if [[ "$MODE" == "backup" ]]; then
  section "Starting workspace backup..."
  mkdir -p "$BACKUP_DIR"

  section "Backing up home directory"
  HOME_TAR="$BACKUP_DIR/home_${USER}.tar.gz"
  if $use_pv; then
    tar -cf - --exclude="$BACKUP_DIR" --one-file-system "/home/$USER" | pv -s "$(du -sb /home/$USER | awk '{print $1}')" | gzip > "$HOME_TAR"
  else
    tar -czf "$HOME_TAR" --exclude="$BACKUP_DIR" --one-file-system "/home/$USER"
  fi

  section "Saving package list"
  dpkg --get-selections > "$BACKUP_DIR/installed_packages.list"
  uname -a > "$BACKUP_DIR/system_info.txt"
  lsb_release -a >> "$BACKUP_DIR/system_info.txt" 2>/dev/null || true

  if $docker_available; then
    section "Saving Docker images"
    mkdir -p "$BACKUP_DIR/docker_images"
    images=($(docker images --format "{{.Repository}}:{{.Tag}}" | grep -v "<none>"))
    total=${#images[@]}
    count=1
    for image in "${images[@]}"; do
      safe_name=$(echo "$image" | tr '/:' '__')
      echo "[$count/$total] Saving $image..."
      if $use_pv; then
        docker save "$image" | pv > "$BACKUP_DIR/docker_images/${safe_name}.tar"
      else
        docker save -o "$BACKUP_DIR/docker_images/${safe_name}.tar" "$image"
      fi
      ((count++))
    done

    section "Saving Docker volumes"
    mkdir -p "$BACKUP_DIR/docker_volumes"
    vols=($(docker volume ls -q))
    total=${#vols[@]}
    count=1
    for v in "${vols[@]}"; do
      echo "[$count/$total] Backing up volume $v..."
      docker run --rm -v "$v":/volume -v "$BACKUP_DIR/docker_volumes":/backup busybox \
        sh -c "cd /volume && tar -cf - . | ${use_pv:+pv |} gzip > /backup/${v}.tar.gz" || echo "⚠️ Failed to backup $v"
      ((count++))
    done
  else
    echo "⚠️ Docker not installed or not running — skipping Docker backup."
  fi

  section "Creating checksums"
  (cd "$BACKUP_DIR" && sha256sum * > SHA256SUMS)

  section "✅ Backup complete"
  echo "All files saved in: $BACKUP_DIR"
  exit 0
fi

# =====================================================================
# RESTORE MODE
# =====================================================================
if [[ "$MODE" == "restore" ]]; then
  section "Starting restoration from $DIR"

  if [[ ! -d "$DIR" ]]; then
    echo "❌ Directory not found: $DIR"
    exit 1
  fi

  if [[ -f "$DIR/SHA256SUMS" ]]; then
    section "Verifying checksums"
    (cd "$DIR" && sha256sum -c SHA256SUMS)
  fi

  section "Restoring home directory"
  home_tar=$(find "$DIR" -name "home_*.tar.gz" | head -n1)
  if [[ -n "$home_tar" ]]; then
    if $use_pv; then
      pv "$home_tar" | sudo tar -xzf - -C /
    else
      sudo tar -xzf "$home_tar" -C /
    fi
  else
    echo "⚠️ No home backup found."
  fi

  section "Restoring packages"
  if [[ -f "$DIR/installed_packages.list" ]]; then
    sudo apt update
    sudo dpkg --set-selections < "$DIR/installed_packages.list"
    sudo apt-get dselect-upgrade -y
  fi

  if $docker_available && [[ -d "$DIR/docker_images" ]]; then
    section "Restoring Docker images"
    files=("$DIR"/docker_images/*.tar)
    total=${#files[@]}
    count=1
    for f in "${files[@]}"; do
      echo "[$count/$total] Loading $(basename "$f")..."
      if $use_pv; then
        pv "$f" | docker load
      else
        docker load -i "$f"
      fi
      ((count++))
    done
  fi

  if $docker_available && [[ -d "$DIR/docker_volumes" ]]; then
    section "Restoring Docker volumes"
    for f in "$DIR"/docker_volumes/*.tar.gz; do
      vname=$(basename "$f" .tar.gz)
      echo "Restoring volume: $vname"
      docker volume create "$vname" >/dev/null
      if $use_pv; then
        pv "$f" | docker run --rm -i -v "$vname":/volume busybox tar -xzf - -C /volume
      else
        docker run --rm -v "$vname":/volume -v "$DIR/docker_volumes":/backup busybox \
          tar -xzf "/backup/${vname}.tar.gz" -C /volume
      fi
    done
  fi

  section "✅ Restoration complete"
  exit 0
fi

