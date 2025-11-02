#!/usr/bin/env bash
set -euo pipefail

# ==============================
# Function: Print detailed help
# ==============================
print_help() {
cat <<'EOF'
auto_diag_compare.sh — Run diagnostics on two Linux machines connected via Tailscale,
collect the results back to the local machine, and generate a single comparison report.
Now also runs iperf3 bandwidth tests in both directions (if iperf3 is available).

FUNCTIONALITY
  1) Verifies SSH connectivity to the remote machine before starting.
  2) Runs the local diagnostic script (tailscale_diag.sh) on THIS machine (A).
  3) Securely copies tailscale_diag.sh to the REMOTE machine (B) and runs it there.
  4) Packages and pulls REMOTE results back to the LOCAL machine.
  5) Runs iperf3 tests in both directions and stores results inside each diag folder:
       - Local → Remote (upload) and reverse (-R) → saved under LOCAL diag folder.
       - Remote → Local (upload) and reverse (-R) → saved under REMOTE diag folder.
  6) Cleans up temporary files on the REMOTE.
  7) Runs the Python comparator (compare_diags.py) locally to produce a side-by-side report.

REQUIREMENTS
  • Tailscale connectivity between the two machines (direct or via DERP).
  • SSH access from machine A → B without passwords (SSH keys set up).
      - On A:    ssh-keygen -t ed25519 -C "diag-key"
      - Copy:    ssh-copy-id -i ~/.ssh/id_ed25519.pub user@hostname
      - Test:    ssh user@hostname    (should not prompt for password)
  • Dependencies on LOCAL (A):
      - bash, ssh, scp, python3
      - tailscale CLI (to auto-detect local Tailscale IP for peer & iperf)
  • Files next to this script on LOCAL:
      - tailscale_diag.sh   (diagnostic collector)
      - compare_diags.py    (comparator)
  • iperf3 on BOTH machines for bandwidth tests (optional; otherwise skipped)
      - Install: sudo apt update && sudo apt install -y iperf3

USAGE
  ./auto_diag_compare.sh <REMOTE_USER> <REMOTE_HOSTNAME>

  Examples:
    ./auto_diag_compare.sh michael mk-spark2
    ./auto_diag_compare.sh michael 100.64.0.20   # if MagicDNS is off

OUTPUT
  - Local results:  auto_diag_results/diag_<local>_<timestamp>/
      net/iperf3_local_to_remote.txt
      net/iperf3_local_reverse_from_remote.txt
      net/iperf3_server_local.txt   (server log, one-off)
  - Remote results: auto_diag_results/diag_<remote>_<timestamp>/
      net/iperf3_remote_to_local.txt
      net/iperf3_remote_reverse_from_local.txt
      net/iperf3_server_remote.txt  (server log, one-off)
  - Comparison:     COMPARE_<UTC-ISO-TIMESTAMP>.txt

TROUBLESHOOTING
  • If SSH prompts for a password, fix keys/permissions on remote.
  • If hostname doesn't resolve, use the Tailscale IP or enable MagicDNS.
  • If iperf3 is missing, tests are skipped with a note file.
  • If compare fails, verify both diag folders exist in OUTDIR.

FLAGS
  -h, --help    Show this help and exit.
EOF
}

# ==============================
# Handle help flag and arguments
# ==============================
if [[ "${1-}" == "-h" || "${1-}" == "--help" ]]; then
  print_help
  exit 0
fi

if [[ $# -lt 2 ]]; then
  echo "ERROR: Missing required arguments."
  echo "Usage: $0 <REMOTE_USER> <REMOTE_HOSTNAME>"
  echo "Run '$0 --help' for details."
  exit 1
fi

REMOTE_USER="$1"
REMOTE_HOSTNAME="$2"

# ==============================
# Configurable settings
# ==============================
DIAG_SCRIPT="./tailscale_diag.sh"    # Local path to diagnostic script
REPORT_SCRIPT="./compare_diags.py"   # Local path to comparator script
OUTDIR="auto_diag_results"           # Where results are stored
LOCAL_TS_IP="${LOCAL_TS_IP:-}"       # Auto-detect unless overridden
IPERF_DURATION="${IPERF_DURATION:-15}"  # seconds per iperf test

# ==============================
# Sanity checks
# ==============================
command -v ssh >/dev/null 2>&1 || { echo "ERROR: ssh not found"; exit 1; }
command -v scp >/dev/null 2>&1 || { echo "ERROR: scp not found"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 not found"; exit 1; }

[[ -f "$DIAG_SCRIPT" ]]   || { echo "ERROR: $DIAG_SCRIPT not found"; exit 1; }
[[ -f "$REPORT_SCRIPT" ]] || { echo "ERROR: $REPORT_SCRIPT not found"; exit 1; }

mkdir -p "$OUTDIR"

# ==============================
# Verify remote host and user
# ==============================
echo "=== [Check] Verifying SSH access to ${REMOTE_USER}@${REMOTE_HOSTNAME} ==="
if ! ssh -o BatchMode=yes -o ConnectTimeout=5 "${REMOTE_USER}@${REMOTE_HOSTNAME}" "echo OK" 2>/dev/null | grep -q "OK"; then
  echo "ERROR: Unable to connect to ${REMOTE_USER}@${REMOTE_HOSTNAME} via SSH."
  echo "Check hostname/IP, MagicDNS, SSH keys, and Tailscale connectivity."
  exit 1
fi
echo "SSH connection verified."

# ==============================
# Auto-detect local Tailscale IP
# ==============================
if [[ -z "$LOCAL_TS_IP" ]]; then
  if command -v tailscale >/dev/null 2>&1; then
    set +e
    LOCAL_TS_IP=$(tailscale ip -4 | head -n1)
    set -e
  fi
fi
if [[ -z "$LOCAL_TS_IP" ]]; then
  echo "WARN: Could not auto-detect local Tailscale IP. Remote iperf client tests will be skipped."
fi

# Helper: check for iperf3 availability locally and remotely
has_local_iperf() { command -v iperf3 >/dev/null 2>&1; }
has_remote_iperf() { ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "command -v iperf3 >/dev/null 2>&1 && echo yes || echo no"; }

# ==============================
# Run local diagnostics
# ==============================
echo "=== [A] Running local diagnostics on $(hostname -s) ==="
if [[ -n "$REMOTE_HOSTNAME" ]]; then
  "$DIAG_SCRIPT" --peer "$REMOTE_HOSTNAME" --peer-hostname remote >/dev/null
else
  "$DIAG_SCRIPT" >/dev/null
fi
LOCAL_DIR="$(ls -td diag_* | head -n1)"
echo "Local results: $LOCAL_DIR"
mv "$LOCAL_DIR" "$OUTDIR/"
LOCAL_PATH="$OUTDIR/$LOCAL_DIR"
mkdir -p "$LOCAL_PATH/net"

# ==============================
# Prepare remote temp environment
# ==============================
REMOTE_TMP="tsdiag_$$"
REMOTE_WORK="/tmp/${REMOTE_TMP}"

cleanup_remote() {
  ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "rm -rf '${REMOTE_WORK}'" >/dev/null 2>&1 || true
}
trap cleanup_remote EXIT

echo "=== [B] Preparing remote (${REMOTE_USER}@${REMOTE_HOSTNAME}) ==="
ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "mkdir -p '${REMOTE_WORK}'"

# ==============================
# Copy diag script to remote
# ==============================
echo "=== [B] Copying diagnostic script to remote ==="
scp -q "$DIAG_SCRIPT" "${REMOTE_USER}@${REMOTE_HOSTNAME}":"${REMOTE_WORK}/tailscale_diag.sh"

# ==============================
# Run remote diagnostics and package results (with iperf preparation)
# ==============================
echo "=== [B] Running diagnostics on remote and packaging results ==="

REMOTE_OUT=$(
  if [[ -n "$LOCAL_TS_IP" ]]; then
    ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" bash -s <<EOF
set -euo pipefail
cd "${REMOTE_WORK}"
chmod +x ./tailscale_diag.sh
./tailscale_diag.sh --peer "${LOCAL_TS_IP}" --peer-hostname local >/dev/null
RDIR=\$(ls -td diag_* | head -n1)
mkdir -p "\${RDIR}/net"
printf "%s\n" "\${RDIR}"
EOF
  else
    ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" bash -s <<'EOF'
set -euo pipefail
cd "${REMOTE_WORK}"
chmod +x ./tailscale_diag.sh
./tailscale_diag.sh >/dev/null
RDIR=$(ls -td diag_* | head -n1)
mkdir -p "${RDIR}/net"
printf "%s\n" "${RDIR}"
EOF
  fi
)

REMOTE_RDIR=$(echo "$REMOTE_OUT" | awk 'NF{last=$0} END{print last}' | tr -d '\r')
if [[ -z "$REMOTE_RDIR" ]]; then
  echo "ERROR: could not determine remote diag directory."
  exit 1
fi

# ==============================
# iperf3 tests (both directions)
# ==============================
echo "=== [iperf] Running bandwidth tests (if iperf3 present) ==="
LOCAL_IPERF_OK="no"; REMOTE_IPERF_OK="no"
if has_local_iperf; then LOCAL_IPERF_OK="yes"; fi
if [[ "$(has_remote_iperf)" == "yes" ]]; then REMOTE_IPERF_OK="yes"; fi

if [[ "$LOCAL_IPERF_OK" == "yes" && "$REMOTE_IPERF_OK" == "yes" ]]; then
  echo "iperf3 found on both machines."

  # ---- Remote server for Local → Remote (and reverse) ----
  echo "Starting iperf3 server on remote (one-off)..."
  ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "nohup iperf3 -s --one-off > '${REMOTE_WORK}/${REMOTE_RDIR}/net/iperf3_server_remote.txt' 2>&1 &" || true
  sleep 1

  echo "Running local client to remote..."
  iperf3 -c "${REMOTE_HOSTNAME}" -t "${IPERF_DURATION}" > "${LOCAL_PATH}/net/iperf3_local_to_remote.txt" 2>&1 || echo "iperf3 client failed" >> "${LOCAL_PATH}/net/iperf3_local_to_remote.txt"
  echo "Running local client (reverse from remote)..."
  iperf3 -c "${REMOTE_HOSTNAME}" -t "${IPERF_DURATION}" -R > "${LOCAL_PATH}/net/iperf3_local_reverse_from_remote.txt" 2>&1 || echo "iperf3 client -R failed" >> "${LOCAL_PATH}/net/iperf3_local_reverse_from_remote.txt"

  # ---- Local server for Remote → Local (and reverse) ----
  if [[ -n "${LOCAL_TS_IP}" ]]; then
    echo "Starting iperf3 server locally (one-off)..."
    nohup iperf3 -s --one-off > "${LOCAL_PATH}/net/iperf3_server_local.txt" 2>&1 &
    sleep 1

    echo "Running remote client to local..."
    ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "iperf3 -c '${LOCAL_TS_IP}' -t '${IPERF_DURATION}' > '${REMOTE_WORK}/${REMOTE_RDIR}/net/iperf3_remote_to_local.txt' 2>&1 || echo iperf3 remote client failed >> '${REMOTE_WORK}/${REMOTE_RDIR}/net/iperf3_remote_to_local.txt'"
    echo "Running remote client (reverse from local)..."
    ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "iperf3 -c '${LOCAL_TS_IP}' -t '${IPERF_DURATION}' -R > '${REMOTE_WORK}/${REMOTE_RDIR}/net/iperf3_remote_reverse_from_local.txt' 2>&1 || echo iperf3 remote client -R failed >> '${REMOTE_WORK}/${REMOTE_RDIR}/net/iperf3_remote_reverse_from_local.txt'"
  else
    echo "Local Tailscale IP not available; skipping remote→local iperf runs."
    echo "Skipped remote->local iperf: no LOCAL_TS_IP" > "${LOCAL_PATH}/net/iperf3_skipped_remote_to_local.txt"
    # Also note on remote
    ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "echo 'Skipped remote->local iperf: no LOCAL_TS_IP' > '${REMOTE_WORK}/${REMOTE_RDIR}/net/iperf3_skipped.txt'"
  fi

else
  echo "iperf3 not available on both machines; skipping iperf tests."
  [[ "$LOCAL_IPERF_OK" == "yes" ]] || echo "No iperf3 on LOCAL" > "${LOCAL_PATH}/net/iperf3_skipped.txt"
  # record on remote too
  if [[ "$REMOTE_IPERF_OK" == "yes" ]]; then
    ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "echo 'No iperf3 on LOCAL' > '${REMOTE_WORK}/${REMOTE_RDIR}/net/iperf3_skipped.txt'"
  else
    # remote missing
    if [[ "$LOCAL_IPERF_OK" == "yes" ]]; then
      echo "No iperf3 on REMOTE" > "${LOCAL_PATH}/net/iperf3_skipped.txt"
    fi
    ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" "mkdir -p '${REMOTE_WORK}/${REMOTE_RDIR}/net'; echo 'No iperf3 on REMOTE' > '${REMOTE_WORK}/${REMOTE_RDIR}/net/iperf3_skipped.txt'" || true
  fi
fi

# ==============================
# Package remote results
# ==============================
REMOTE_TAR=$(
  ssh -o BatchMode=yes -o LogLevel=ERROR "${REMOTE_USER}@${REMOTE_HOSTNAME}" bash -s <<EOF
set -euo pipefail
cd "${REMOTE_WORK}"
tar czf "${REMOTE_RDIR}.tar.gz" "${REMOTE_RDIR}"
printf "%s\n" "${REMOTE_RDIR}.tar.gz"
EOF
)
REMOTE_TAR=$(echo "$REMOTE_TAR" | awk 'NF{last=$0} END{print last}' | tr -d '\r')
echo "Remote package: ${REMOTE_TAR}"

# ==============================
# Fetch remote tarball back to local
# ==============================
echo "=== [B→A] Fetching remote results ==="
scp -q "${REMOTE_USER}@${REMOTE_HOSTNAME}:${REMOTE_WORK}/${REMOTE_TAR}" "$OUTDIR/"

tar -xzf "$OUTDIR/${REMOTE_TAR}" -C "$OUTDIR/"
REMOTE_DIR="${REMOTE_TAR%.tar.gz}"
REMOTE_PATH="$OUTDIR/${REMOTE_DIR}"
rm -f "$OUTDIR/${REMOTE_TAR}"   # cleanup local tarball

# ==============================
# Run comparison
# ==============================
echo "=== [A] Comparing results ==="
python3 "$REPORT_SCRIPT" "$LOCAL_PATH" "$REMOTE_PATH" || {
  echo "Comparison failed; verify both paths exist:"
  echo "  LOCAL:  $LOCAL_PATH"
  echo "  REMOTE: $REMOTE_PATH"
  exit 1
}

echo "=== Done. Outputs are in: $OUTDIR ==="

