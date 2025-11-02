#!/usr/bin/env bash
set -euo pipefail

VENDOR_ID="0x15b3"   # Mellanox / NVIDIA ConnectX

# must run as root to flush addresses
if [[ $EUID -ne 0 ]]; then
  echo "Please run as root: sudo $0"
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

