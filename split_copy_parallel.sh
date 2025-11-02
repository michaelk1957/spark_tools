#!/usr/bin/env bash
set -euo pipefail

# ===== util: timestamped echo =====
ts() { echo "$(date '+%H:%M:%S') $*"; }

# Defaults
CHUNK_SIZE="5G"
CONCURRENCY=4              # parallel copy jobs per destination
COPY_TOOL="scp"            # or "rsync"
MODE="both"                # "both" | "split" | "copy"
CHUNK_DIR="."              # where chunks live / will be created

usage() {
  cat <<EOF
Usage:
  $(basename "$0") -f <bigfile> -d1 <dest1> -d2 <dest2> [options]

Required:
  -f, --file            Path to the source big file (used for naming prefix)
  -d1                   Destination 1 (user@host:/path or /local/path)
  -d2                   Destination 2 (user@host:/path or /local/path)

Modes:
  --split-only          Only split the file into chunks; do not copy
  --copy-only           Only copy existing chunks; do not split
                        (script infers chunk names from -f)
Options:
  -s, --size            Chunk size for splitting (default: ${CHUNK_SIZE})
  -c, --concurrency     Parallel copy jobs per destination (default: ${CONCURRENCY})
  --rsync               Use rsync instead of scp (shows progress)
  --chunk-dir DIR       Directory where chunks are/will be stored (default: .)
  -h, --help            Show this help

Notes:
  * Chunks are named: <basename>.part.000, 001, ...
  * Chunks are alternated across destinations (even -> d1, odd -> d2)
  * Reassemble on destination:  cat <basename>.part.* > <basename>

Examples:
  # Split and copy (default):
  $(basename "$0") -f /data/big.bin -d1 user@A:/dst/ -d2 user@B:/dst/

  # Split only (put chunks in /scratch):
  $(basename "$0") -f /data/big.bin --split-only --chunk-dir /scratch

  # Copy only (chunks already exist under /scratch):
  $(basename "$0") -f /data/big.bin --copy-only --chunk-dir /scratch -d1 A:/dst/ -d2 B:/dst/
EOF
}

# ---- Parse args ----
FILE=""
DEST1=""
DEST2=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--file) FILE="${2:-}"; shift 2 ;;
    -d1) DEST1="${2:-}"; shift 2 ;;
    -d2) DEST2="${2:-}"; shift 2 ;;
    -s|--size) CHUNK_SIZE="${2:-}"; shift 2 ;;
    -c|--concurrency) CONCURRENCY="${2:-}"; shift 2 ;;
    --rsync) COPY_TOOL="rsync"; shift ;;
    --split-only) MODE="split"; shift ;;
    --copy-only) MODE="copy"; shift ;;
    --chunk-dir) CHUNK_DIR="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) ts "Unknown option: $1"; usage; exit 1 ;;
  esac
done

# ---- Validate common inputs ----
[[ -n "$FILE" ]] || { ts "ERROR: -f/--file is required."; usage; exit 1; }
# Only check if file exists when we need to split it
if [[ "$MODE" == "split" || "$MODE" == "both" ]]; then
  [[ -f "$FILE" ]] || { ts "ERROR: File not found: $FILE"; exit 1; }
fi
if [[ "$MODE" != "split" ]]; then
  [[ -n "$DEST1" && -n "$DEST2" ]] || { ts "ERROR: -d1 and -d2 are required for copy/both modes."; usage; exit 1; }
fi

# Tools check
command -v split >/dev/null || { ts "ERROR: split not found."; exit 1; }
command -v xargs >/dev/null || { ts "ERROR: xargs not found."; exit 1; }
command -v ssh >/dev/null || { ts "ERROR: ssh not found."; exit 1; }
if [[ "$COPY_TOOL" == "scp" ]]; then
  command -v scp >/dev/null || { ts "ERROR: scp not found."; exit 1; }
else
  command -v rsync >/dev/null || { ts "ERROR: rsync not found."; exit 1; }
fi

# ---- Compute names/paths ----
BASE="$(basename -- "$FILE")"
SRC_DIR="$(cd "$(dirname -- "$FILE")" && pwd -P)"
# Ensure CHUNK_DIR exists
mkdir -p -- "$CHUNK_DIR"
CHUNK_DIR="$(cd "$CHUNK_DIR" && pwd -P)"
PREFIX="${CHUNK_DIR}/${BASE}.part."

# ---- Split (if needed) ----
if [[ "$MODE" == "split" || "$MODE" == "both" ]]; then
  ts "Splitting '$FILE' into ${CHUNK_SIZE} chunks -> '${PREFIX}xxx' ..."
  split -b "$CHUNK_SIZE" -d -a 3 -- "$FILE" "$PREFIX"
  ts "Split completed."
fi

# ---- Build chunk list (always do; copy-only needs it, split-only prints it) ----
# Primary search: CHUNK_DIR
mapfile -t CHUNKS < <(ls -1 "${PREFIX}"* 2>/dev/null | sort || true)

# Fallback search: if none found and CHUNK_DIR != SRC_DIR, try SRC_DIR (legacy behavior)
if (( ${#CHUNKS[@]} == 0 )) && [[ "$CHUNK_DIR" != "$SRC_DIR" ]]; then
  ALT_PREFIX="${SRC_DIR}/${BASE}.part."
  mapfile -t CHUNKS < <(ls -1 "${ALT_PREFIX}"* 2>/dev/null | sort || true)
  if (( ${#CHUNKS[@]} > 0 )); then
    ts "INFO: Chunks found under source dir; using '${ALT_PREFIX}xxx'."
    PREFIX="$ALT_PREFIX"
  fi
fi

if (( ${#CHUNKS[@]} == 0 )); then
  if [[ "$MODE" == "split" ]]; then
    ts "ERROR: No chunks found after split at '${PREFIX}*'."; exit 1
  else
    ts "ERROR: No chunks found for copy-only/both. Expected '${PREFIX}*'."; exit 1
  fi
fi

ts "Detected ${#CHUNKS[@]} chunk(s):"
for c in "${CHUNKS[@]}"; do
  ts "  $(basename "$c")"
done

# Exit early if split-only
if [[ "$MODE" == "split" ]]; then
  ts "Split-only mode complete."
  exit 0
fi

# ---- Partition: alternate chunks across d1/d2 (prints for verification) ----
D1_LIST=()
D2_LIST=()
for i in "${!CHUNKS[@]}"; do
  if (( i % 2 == 0 )); then
    D1_LIST+=("${CHUNKS[$i]}")
  else
    D2_LIST+=("${CHUNKS[$i]}")
  fi
done
ts "Assigning ${#D1_LIST[@]} chunks to DEST1, ${#D2_LIST[@]} to DEST2."
ts "[DEST1 list]"
for f in "${D1_LIST[@]}"; do ts "  $(basename "$f")"; done
ts "[DEST2 list]"
for f in "${D2_LIST[@]}"; do ts "  $(basename "$f")"; done

# ---- SSH / Dest prep helpers ----
prep_dest() {
  local dest="$1"
  if [[ "$dest" != *:* ]]; then
    mkdir -p -- "$dest"
    ts "Prepared local dir: $dest"
    return 0
  fi
  local host="${dest%%:*}"
  local rpath="${dest#*:}"
  ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$host" "mkdir -p -- '$rpath'"
  ssh -MNf \
    -o ControlMaster=auto \
    -o ControlPersist=120 \
    -o ControlPath="$HOME/.ssh/cm-%r@%h:%p" \
    -o StrictHostKeyChecking=accept-new \
    "$host" || true
  ts "Prepared remote dir and SSH mux for: $host:$rpath"
}

prep_dest "$DEST1"
prep_dest "$DEST2"

# ---- Copy function wrappers (resilient) ----
copy_scp() {
  local src="$1" dest="$2" try=0 max=4
  while (( try < max )); do
    scp -q \
      -o BatchMode=yes \
      -o StrictHostKeyChecking=accept-new \
      -o ConnectTimeout=20 \
      -o ControlMaster=auto \
      -o ControlPersist=120 \
      -o ControlPath="$HOME/.ssh/cm-%r@%h:%p" \
      -- "$src" "$dest" && return 0
    ((try++))
    echo "$(date '+%H:%M:%S') WARN: scp failed for '$src' -> '$dest' (attempt $try/$max). Retrying in 3s..." >&2
    sleep 3
  done
  echo "$(date '+%H:%M:%S') ERROR: scp ultimately failed for '$src' -> '$dest'" >&2
  return 1
}

copy_rsync() {
  rsync -a --partial --inplace --progress \
    -e "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ControlMaster=auto -o ControlPersist=120 -o ControlPath=$HOME/.ssh/cm-%r@%h:%p" \
    "$1" "$2"
}

export -f ts copy_scp copy_rsync

# Prepare temp files with NUL-separated lists for safe xargs
D1_LIST_FILE="$(mktemp)"
D2_LIST_FILE="$(mktemp)"
trap 'rm -f "$D1_LIST_FILE" "$D2_LIST_FILE"' EXIT
printf '%s\0' "${D1_LIST[@]}" > "$D1_LIST_FILE"
printf '%s\0' "${D2_LIST[@]}" > "$D2_LIST_FILE"

# ---- Run parallel copies ----
ts "Starting parallel copies (concurrency per destination: ${CONCURRENCY}) ..."
if [[ "$COPY_TOOL" == "scp" ]]; then
  xargs -0 -P "$CONCURRENCY" -I{} bash -c 'copy_scp "$1" "$2"' _ {} "$DEST1" < "$D1_LIST_FILE" &
  P1=$!
  xargs -0 -P "$CONCURRENCY" -I{} bash -c 'copy_scp "$1" "$2"' _ {} "$DEST2" < "$D2_LIST_FILE" &
  P2=$!
else
  xargs -0 -P "$CONCURRENCY" -I{} bash -c 'copy_rsync "$1" "$2"' _ {} "$DEST1" < "$D1_LIST_FILE" &
  P1=$!
  xargs -0 -P "$CONCURRENCY" -I{} bash -c 'copy_rsync "$1" "$2"' _ {} "$DEST2" < "$D2_LIST_FILE" &
  P2=$!
fi

wait "$P1" "$P2"
ts "All chunk copies completed."

# ---- Manifest & reassemble hint ----
MANIFEST="${CHUNK_DIR}/${BASE}.manifest.txt"
{
  ts "Source file: $FILE"
  ts "Chunk dir:   $CHUNK_DIR"
  ts "Chunk size:  $CHUNK_SIZE"
  ts "Total chunks: ${#CHUNKS[@]}"
  ts "Prefix:      ${PREFIX}"
  echo
  ts "[DEST1: $DEST1] (${#D1_LIST[@]} files)"
  printf '  %s\n' "${D1_LIST[@]}"
  echo
  ts "[DEST2: $DEST2] (${#D2_LIST[@]} files)"
  printf '  %s\n' "${D2_LIST[@]}"
  echo
  ts "Reassemble on destination:"
  ts "  cat $(basename "$PREFIX")* > ${BASE}"
} > "$MANIFEST"

ts "Wrote manifest: $MANIFEST"
ts "Done."
