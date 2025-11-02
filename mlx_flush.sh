#!/usr/bin/env bash
# Flush IP addresses from Mellanox ConnectX network interfaces
set -euo pipefail

usage() {
    cat <<EOF
Usage: sudo $0 [--help]

DESCRIPTION:
    Flushes all IPv4 and IPv6 addresses from Mellanox ConnectX network interfaces.
    
    🏗️ SYSTEM INTEGRATION:
    This script is part of the integrated Mellanox network configuration system and is 
    typically called by mlx_config.sh during automatic cleanup phase.
    For complete network configuration, prefer: sudo ./mlx_config.sh <MACHINE_NAME> [OPTIONS]
    System documentation: MLX_SCRIPTS_DOCUMENTATION.md

OPTIONS:
    --help   Show this help message

EXAMPLES:
    sudo $0              # Flush all IPs from Mellanox interfaces

REQUIREMENTS:
    - Root privileges (run with sudo)
    - Mellanox ConnectX network interfaces present
EOF
    exit 0
}

# Parse arguments
if [[ $# -gt 0 && "$1" == "--help" ]]; then
    usage
fi

VENDOR_ID="0x15b3"   # Mellanox / NVIDIA ConnectX

# must run as root to flush addresses
if [[ $EUID -ne 0 ]]; then
  echo "Please run as root: sudo $0"
  echo "Use $0 --help for usage information."
  exit 1
fi

for p in /sys/class/net/*; do
  IF="${p##*/}"
  [[ -e "$p/device/vendor" ]] || continue
  [[ "$(cat "$p/device/vendor")" == "$VENDOR_ID" ]] || continue
  echo "Flushing IPs on $IF"
  ip -4 addr flush dev "$IF" || true
  ip -6 addr flush dev "$IF" || true
done

echo "Done."

