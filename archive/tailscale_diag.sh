#!/usr/bin/env bash
set -u

# ------------ Config / Args ------------
PEER_IP=""
PEER_HOSTNAME=""
IPERF_MODE=""     # "server" or "client"
IPERF_TARGET=""   # ip when client
PING_COUNT="${PING_COUNT:-10}"
OUTDIR=""
NOW="$(date -u +'%Y-%m-%dT%H-%M-%SZ')"
HOST="$(hostname -s 2>/dev/null || hostname)"
OSREL="/etc/os-release"

# Parse args
while [[ $# -gt 0 ]]; do
  case "$1" in
    --peer)          PEER_IP="$2"; shift 2;;
    --peer-hostname) PEER_HOSTNAME="$2"; shift 2;;
    --iperf-server)  IPERF_MODE="server"; shift 1;;
    --iperf-client)  IPERF_MODE="client"; IPERF_TARGET="$2"; shift 2;;
    --help|-h)
      cat <<EOF
Usage: $0 [--peer 100.x.y.z] [--peer-hostname NAME] [--iperf-server] [--iperf-client 100.x.y.z]

Runs a comprehensive diagnostic on this machine and saves results to:
  diag_<hostname>_<UTC-ISO-TIMESTAMP>

Options:
  --peer <ip>            Tailscale IP (100.x.y.z) of the other machine for ping tests
  --peer-hostname <name> Optional hostname for 'tailscale ping <name>'
  --iperf-server         Run iperf3 in server mode for 20s (in background during collection)
  --iperf-client <ip>    Run iperf3 client test to the given IP for 20s
EOF
      exit 0;;
    *)
      echo "Unknown option: $1"; exit 1;;
  esac
done

# Output directory
OUTDIR="diag_${HOST}_${NOW}"
mkdir -p "$OUTDIR"

# Helper to run a command if it exists
run_if_present() {
  local cmd="$1"; shift
  if command -v "$cmd" >/dev/null 2>&1; then
    "$cmd" "$@"
    return $?
  else
    return 127
  fi
}

save_cmd() {
  # save_cmd "filename.txt" cmd args...
  local file="$1"; shift
  {
    echo "## CMD: $*"
    echo
    "$@" 2>&1
  } > "${OUTDIR}/${file}"
}

save_note() {
  # save a quick note to a file
  local file="$1"; shift
  {
    echo "$*"
  } >> "${OUTDIR}/${file}"
}

# ------------ Begin Collection ------------
echo "Collecting diagnostics in: ${OUTDIR}"

# TL;DR summary skeleton
SUMMARY="${OUTDIR}/SUMMARY.txt"
cat > "$SUMMARY" <<EOF
=== Quick Summary for ${HOST} @ ${NOW} (UTC) ===

System
------
Hostname: ${HOST}
Uptime:   (see system/uptime.txt)
CPU:      (see system/cpu.txt)
Memory:   (see system/mem.txt)
Swap:     (see system/swap.txt)
Disks:    (see storage/lsblk.txt, storage/df.txt)

Load & Top Processes
--------------------
(see perf/top.txt, perf/loadavg.txt, perf/ps_cpu_top.txt, perf/ps_mem_top.txt)

Disk & Memory Pressure
----------------------
(see perf/iostat.txt, perf/vmstat.txt)

Network
-------
Interfaces & routes: (see net/ip_addr.txt, net/ip_route.txt)
Sockets summary:     (see net/ss_s.txt)
Pings:               (see net/ping_*.txt)
Traceroutes:         (see net/trace_*.txt if traceroute present)
iperf3:              (see net/iperf3_*.txt if used)

Tailscale
---------
Version/status/netcheck: (see tailscale/version.txt, tailscale/status.txt, tailscale/netcheck.txt)
tailscale ping:          (see tailscale/ping_*.txt)

Errors / Warnings
-----------------
dmesg (tail):    storage/dmesg_tail.txt
journalctl -p3:  storage/journal_errors.txt

EOF

# Make subdirs
mkdir -p "${OUTDIR}/system" "${OUTDIR}/perf" "${OUTDIR}/storage" "${OUTDIR}/net" "${OUTDIR}/tailscale"

# ------------ System Info ------------
# OS
if [[ -f "$OSREL" ]]; then cp "$OSREL" "${OUTDIR}/system/os-release.txt"; fi
save_cmd "system/uname.txt" uname -a
run_if_present lsb_release >/dev/null 2>&1 && save_cmd "system/lsb_release.txt" lsb_release -a

# Uptime & time
save_cmd "system/uptime.txt" uptime
save_cmd "system/date.txt" date -u

# CPU / mem / swap
save_cmd "system/cpu.txt" sh -c 'run_if_present lscpu || true'
save_cmd "system/mem.txt" free -h
save_cmd "system/swap.txt" sh -c 'swapon --show || true'
save_cmd "system/proc_cpuinfo.txt" sh -c 'grep -E "^(model name|cpu MHz|cpu cores|siblings)" /proc/cpuinfo || true'

# Storage / FS
save_cmd "storage/lsblk.txt" sh -c 'lsblk -o NAME,MAJ:MIN,RM,SIZE,RO,TYPE,MOUNTPOINTS,FSTYPE || true'
save_cmd "storage/df.txt" df -hT

# ------------ Performance Snapshots ------------
# Load averages
save_cmd "perf/loadavg.txt" cat /proc/loadavg

# top processes
save_cmd "perf/top.txt" sh -c 'top -b -n1 | head -n 80'
save_cmd "perf/ps_cpu_top.txt" sh -c 'ps -eo pid,ppid,comm,%cpu,%mem,etimes --sort=-%cpu | head -n 30'
save_cmd "perf/ps_mem_top.txt" sh -c 'ps -eo pid,ppid,comm,%mem,%cpu,etimes --sort=-%mem | head -n 30'

# iostat / vmstat (if available)
run_if_present iostat >/dev/null 2>&1 \
  && save_cmd "perf/iostat.txt" iostat -xm 3 5 \
  || save_note "perf/iostat.txt" "iostat not installed (sudo apt install sysstat)"

run_if_present vmstat >/dev/null 2>&1 \
  && save_cmd "perf/vmstat.txt" vmstat 5 5 \
  || save_note "perf/vmstat.txt" "vmstat not found"

# GPU (if present)
run_if_present nvidia-smi >/dev/null 2>&1 && save_cmd "perf/nvidia_smi.txt" nvidia-smi

# Docker (if present)
run_if_present docker >/dev/null 2>&1 && save_cmd "perf/docker_info.txt" sh -c 'docker info || true'

# ------------ Network ------------
save_cmd "net/ip_addr.txt" ip addr
save_cmd "net/ip_link.txt" ip -s link
save_cmd "net/ip_route.txt" ip route
run_if_present ss >/dev/null 2>&1 && save_cmd "net/ss_s.txt" ss -s

# Pings
save_cmd "net/ping_public_1.1.1.1.txt" sh -c "ping -c ${PING_COUNT} 1.1.1.1 || true"
save_cmd "net/ping_public_8.8.8.8.txt"   sh -c "ping -c ${PING_COUNT} 8.8.8.8 || true"
if [[ -n "$PEER_IP" ]]; then
  save_cmd "net/ping_peer_${PEER_IP}.txt" sh -c "ping -c ${PING_COUNT} ${PEER_IP} || true"
fi

# Traceroute (if available)
if command -v traceroute >/dev/null 2>&1; then
  save_cmd "net/trace_1.1.1.1.txt" traceroute -n 1.1.1.1
  save_cmd "net/trace_8.8.8.8.txt" traceroute -n 8.8.8.8
  [[ -n "$PEER_IP" ]] && save_cmd "net/trace_peer_${PEER_IP}.txt" traceroute -n "$PEER_IP"
fi

# iperf3
if [[ "$IPERF_MODE" == "server" ]]; then
  if command -v iperf3 >/dev/null 2>&1; then
    # Run a short server stint in background
    (iperf3 -s --one-off > "${OUTDIR}/net/iperf3_server.txt" 2>&1 &) 
    save_note "net/iperf3_server.txt" "iperf3 server started --one-off; waiting for a single client..."
  else
    save_note "net/iperf3_server.txt" "iperf3 not installed (sudo apt install iperf3)"
  fi
elif [[ "$IPERF_MODE" == "client" && -n "$IPERF_TARGET" ]]; then
  if command -v iperf3 >/dev/null 2>&1; then
    save_cmd "net/iperf3_client_${IPERF_TARGET}.txt" iperf3 -c "$IPERF_TARGET" -t 20
  else
    save_note "net/iperf3_client_${IPERF_TARGET}.txt" "iperf3 not installed (sudo apt install iperf3)"
  fi
fi

# ------------ Tailscale ------------
# Version
if command -v tailscale >/dev/null 2>&1; then
  save_cmd "tailscale/version.txt" tailscale version
  save_cmd "tailscale/status.txt"  tailscale status
  run_if_present tailscale >/dev/null 2>&1 && save_cmd "tailscale/status_json.txt" sh -c "tailscale status --json || true"
  save_cmd "tailscale/netcheck.txt" sh -c "tailscale netcheck || true"
  if [[ -n "$PEER_HOSTNAME" ]]; then
    save_cmd "tailscale/ping_${PEER_HOSTNAME}.txt" sh -c "tailscale ping ${PEER_HOSTNAME} || true"
  fi
  if [[ -n "$PEER_IP" ]]; then
    save_cmd "tailscale/ping_${PEER_IP}.txt" sh -c "tailscale ping ${PEER_IP} || true"
  fi
  # service status (if systemd)
  run_if_present systemctl >/dev/null 2>&1 && save_cmd "tailscale/tailscaled_status.txt" sh -c "systemctl status tailscaled || true"
else
  save_note "tailscale/version.txt" "tailscale CLI not found on this Linux instance."
fi

# ------------ Logs / Errors ------------
# dmesg and journalctl might need sudo for full detail
if command -v dmesg >/dev/null 2>&1; then
  (dmesg --time-format iso 2>/dev/null | tail -n 300) > "${OUTDIR}/storage/dmesg_tail.txt" || true
fi

if command -v journalctl >/dev/null 2>&1; then
  (journalctl -p 3 -n 300 2>/dev/null) > "${OUTDIR}/storage/journal_errors.txt" || true
fi

# ------------ Quick Grep Summary ------------
# Load avg, Mem, Routes, TS route type
{
  echo
  echo "---- QUICK NUMBERS ----"
  echo -n "Loadavg: "; cat "${OUTDIR}/perf/loadavg.txt" 2>/dev/null || true
  echo
  echo "[free -h]"
  free -h 2>/dev/null || true
  echo
  echo "[ip route] (top 10)"
  ip route 2>/dev/null | head -n 10 || true
  echo
  if [[ -f "${OUTDIR}/tailscale/status.txt" ]]; then
    echo "[tailscale route hints]"
    grep -E 'derp|direct' -i "${OUTDIR}/tailscale/status.txt" || true
  fi
} >> "$SUMMARY"

echo
echo "Done. Results saved in: ${OUTDIR}"
echo "For quick comparison, open: ${SUMMARY}"

