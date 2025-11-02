#!/usr/bin/env bash
# Assign IPs to Mellanox (mlx5) NICs on a dual-root-complex card with 2 ports (-> 4 netdevs).
# Usage: sudo ./mlnx_dualrc_assign.sh <SSS> <NN>
#   Port 0: 192.168.SSS.NN/24  and 192.168.SSS.(NN+1)/24
#   Port 1: 192.168.(SSS+100).NN/24 and 192.168.(SSS+100).(NN+1)/24

set -euo pipefail

err() { echo "ERROR: $*" >&2; exit 1; }

usage() {
  cat >&2 <<EOF
Usage: sudo $0 <SSS> <NN>

- SSS: base subnet (0..154) so that (SSS+100) <= 254
- NN : host number for the first iface on each port (1..253) so NN+1 <= 254

Examples:
  sudo $0 40 10     # Port0 -> 192.168.40.10, .11 ; Port1 -> 192.168.140.10, .11
EOF
  exit 2
}

[[ ${EUID} -eq 0 ]] || err "Please run as root (sudo)."
[[ $# -eq 2 ]] || usage

SSS="$1"
NN="$2"

[[ "$SSS" =~ ^[0-9]+$ ]] || err "SSS must be an integer."
[[ "$NN"  =~ ^[0-9]+$ ]] || err "NN must be an integer."
(( SSS >= 0 && SSS <= 154 )) || err "SSS must be in 0..154 (so SSS+100 <= 254)."
(( NN  >= 1 && NN  <= 253 )) || err "NN must be in 1..253 (so NN+1 <= 254)."

SS1=$(( SSS + 100 ))
NN_NEXT=$(( NN + 1 ))
(( SS1 <= 254 )) || err "Computed SS1=SSS+100 would exceed 254."
(( NN_NEXT <= 254 )) || err "NN+1 would exceed 254."

is_mlx5() {
  local ifc="$1"
  # Robust check: look for mlx5_core driver binding
  [[ -e "/sys/class/net/${ifc}/device/driver/module/drivers/pci:mlx5_core" ]] && return 0
  # Fallback: ethtool -i (if available)
  if command -v ethtool >/dev/null 2>&1; then
    if ethtool -i "$ifc" 2>/dev/null | grep -q '^driver: mlx5_core'; then
      return 0
    fi
  fi
  return 1
}

get_port_from_sysfs() {
  # Returns "0" or "1" if discoverable, empty otherwise.
  local ifc="$1"
  local pfile="/sys/class/net/${ifc}/phys_port_name"
  if [[ -r "$pfile" ]]; then
    local name
    name=$(<"$pfile")
    # Common mlx5 format: "p0" or "p1"
    if [[ "$name" =~ ^p([0-9]+)$ ]]; then
      echo "${BASH_REMATCH[1]}"
      return 0
    fi
  fi
  echo ""
  return 1
}

get_port_from_devlink() {
  # Returns "0" or "1" via devlink if possible; empty on failure.
  local ifc="$1"
  command -v devlink >/dev/null 2>&1 || { echo ""; return 1; }
  # devlink port show lines look like:
  # pci/0000:af:00.1/1: type eth netdev eth0
  # We match the netdev, then extract the last path component (1 or 2), convert to 0/1.
  local line port
  line=$(devlink port show 2>/dev/null | awk -v IF="$ifc" '$0 ~ "netdev "IF"$" {print $1; exit}')
  [[ -n "$line" ]] || { echo ""; return 1; }
  port="${line##*/}"       # e.g., "1:" or "2:"
  port="${port%:}"         # strip trailing colon -> "1"
  if [[ "$port" =~ ^[0-9]+$ ]]; then
    # devlink ports are 1-based; convert to 0/1
    echo $(( port - 1 ))
    return 0
  fi
  echo ""
  return 1
}

get_pci_bdf() {
  # For deterministic ordering within a port, use PCI BDF
  local ifc="$1"
  local devpath
  devpath=$(readlink -f "/sys/class/net/${ifc}/device" || true)
  [[ -n "$devpath" ]] || { echo "zzzz:zz:zz.z"; return 0; }  # sort-last fallback
  basename "$devpath"
}

declare -a IFACES_MLX=()
for ifc in /sys/class/net/*; do
  ifc="${ifc##*/}"
  [[ "$ifc" == "lo" ]] && continue
  is_mlx5 "$ifc" && IFACES_MLX+=("$ifc")
done

(( ${#IFACES_MLX[@]} > 0 )) || err "No Mellanox (mlx5) Ethernet interfaces found."

# Determine port number for each iface.
declare -a PORT0_IFS=()
declare -a PORT1_IFS=()
for ifc in "${IFACES_MLX[@]}"; do
  port="$(get_port_from_sysfs "$ifc")"
  if [[ -z "$port" ]]; then
    port="$(get_port_from_devlink "$ifc")"
  fi
  [[ -n "$port" ]] || { echo "WARN: Could not determine port for $ifc; skipping." >&2; continue; }
  case "$port" in
    0) PORT0_IFS+=("$ifc") ;;
    1) PORT1_IFS+=("$ifc") ;;
    *) echo "WARN: Unexpected port '$port' for $ifc; skipping." >&2 ;;
  esac
done

(( ${#PORT0_IFS[@]} + ${#PORT1_IFS[@]} > 0 )) || err "Found mlx5 NICs, but could not map any to port 0/1."

# Sort each group deterministically by PCI BDF
sort_by_pci() {
  local -n arr_ref=$1
  if (( ${#arr_ref[@]} == 0 )); then
    return
  fi
  mapfile -t arr_ref < <(
    for x in "${arr_ref[@]}"; do
      printf "%s %s\n" "$(get_pci_bdf "$x")" "$x"
    done | sort -k1,1V | awk '{print $2}'
  )
}

sort_by_pci PORT0_IFS
sort_by_pci PORT1_IFS

assign_pair() {
  local -n arr=$1
  local subnet=$2     # e.g., "192.168.${SSS}"
  if (( ${#arr[@]} == 0 )); then
    echo "INFO: No interfaces found for subnet ${subnet}. Skipping."
    return
  fi
  if (( ${#arr[@]} == 1 )); then
    echo "INFO: Only one interface on this port; assigning the NN address to ${arr[0]}."
  fi

  # First iface -> NN
  local if1="${arr[0]}"
  echo "Configuring ${if1} -> ${subnet}.${NN}/24"
  ip -4 addr flush dev "$if1" || true
  ip link set dev "$if1" up
  ip addr add "${subnet}.${NN}/24" dev "$if1"

  # Second iface (if present) -> NN+1
  if (( ${#arr[@]} >= 2 )); then
    local if2="${arr[1]}"
    echo "Configuring ${if2} -> ${subnet}.${NN_NEXT}/24"
    ip -4 addr flush dev "$if2" || true
    ip link set dev "$if2" up
    ip addr add "${subnet}.${NN_NEXT}/24" dev "$if2"
  fi
}

SUBNET0="192.168.${SSS}"
SUBNET1="192.168.${SS1}"

echo "=== Detected Mellanox interfaces ==="
printf "Port 0: %s\n" "${PORT0_IFS[*]:-<none>}"
printf "Port 1: %s\n" "${PORT1_IFS[*]:-<none>}"
echo "===================================="

assign_pair PORT0_IFS "$SUBNET0"
assign_pair PORT1_IFS "$SUBNET1"

echo "Done."
echo "Summary:"
for ifc in "${PORT0_IFS[@]}"; do ip -4 addr show dev "$ifc" | awk -v I="$ifc" '/inet /{print "  " I ": "$2}'; done
for ifc in "${PORT1_IFS[@]}"; do ip -4 addr show dev "$ifc" | awk -v I="$ifc" '/inet /{print "  " I ": "$2}'; done

echo "NOTE: If NetworkManager or other services manage these interfaces, they may override settings."
echo "      For persistence across reboots, add equivalent config (e.g., Netplan, ifcfg, or nmcli profiles)."

