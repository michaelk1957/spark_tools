#!/usr/bin/env bash
# Standalone IP Assignment Script for Mellanox ConnectX NICs
# Assign IPs to Mellanox (mlx5) NICs on a dual-root-complex card with 2 ports (-> 4 netdevs).
# 
# This script works independently and is fully functional.
# For integrated configuration with bonding, consider: sudo ./mlx_config.sh <MACHINE_NAME> [OPTIONS]
#
# Usage: sudo ./mlx_assign_ips.sh <PORT0_SUBNET> <PORT1_SUBNET> <NN> [INCREMENT] [PORT_FILTER]
#   Port 0: PORT0_SUBNET.NN/24  and PORT0_SUBNET.(NN+INCREMENT)/24
#   Port 1: PORT1_SUBNET.NN/24 and PORT1_SUBNET.(NN+INCREMENT)/24
#   Default INCREMENT is 10 (configurable)

set -euo pipefail

err() { echo "ERROR: $*" >&2; exit 1; }

usage() {
  cat >&2 <<EOF
Usage: sudo $0 <PORT0_SUBNET> <PORT1_SUBNET> <NN> [INCREMENT] [PORT_FILTER]
       $0 --help

DESCRIPTION:
    Standalone script to assign IP addresses to Mellanox (mlx5) network interfaces.
    This script works independently and is fully functional.
    
    🏗️ SYSTEM INTEGRATION:
    This script is part of the integrated Mellanox network configuration system. It can be 
    used standalone or is called by mlx_config.sh (recommended) and mlx_bond_interfaces.sh.
    For complete network configuration, prefer: sudo ./mlx_config.sh <MACHINE_NAME> [OPTIONS]
    System documentation: MLX_SCRIPTS_DOCUMENTATION.md

PARAMETERS:
- PORT0_SUBNET: Full subnet for port 0 (e.g., "192.168.100", "10.10.100", "172.16.10")
- PORT1_SUBNET: Full subnet for port 1 (e.g., "192.168.200", "10.10.200", "172.16.20")
- NN : host number for the first iface on each port (1..244) so NN+INCREMENT <= 254
- INCREMENT: IP increment for second interface (default: 10)
- PORT_FILTER: Optional port filter - "0" (port 0 only), "1" (port 1 only), or "all"/"" (both ports)

OPTIONS:
--help    Show this help message (no sudo required)

IP ASSIGNMENT SCHEME:
  Port 0 interfaces: PORT0_SUBNET.NN, PORT0_SUBNET.(NN+INCREMENT), etc.
  Port 1 interfaces: PORT1_SUBNET.NN, PORT1_SUBNET.(NN+INCREMENT), etc.

Examples:
  $0 --help                                    # Show this help (no sudo needed)
  sudo $0 <PORT0_SUBNET> <PORT1_SUBNET> 10          # Both ports with default increment
  sudo $0 <PORT0_SUBNET> <PORT1_SUBNET> 11 10        # Custom starting IP and increment
  sudo $0 <PORT0_SUBNET> <PORT1_SUBNET> 15 5         # Custom starting IP and smaller increment
  sudo $0 <PORT0_SUBNET> <PORT1_SUBNET> 10 10 0      # Port 0 only
  sudo $0 <PORT0_SUBNET> <PORT1_SUBNET> 10 10 1      # Port 1 only

ALTERNATIVE - INTEGRATED CONFIGURATION:
    For machine-specific configuration with bonding support:
    sudo ./mlx_config.sh spark1                    # Individual interfaces
    sudo ./mlx_config.sh spark2 --bond-same-port all  # Bonded interfaces
    
NOTE: This script is also used internally by mlx_bond_interfaces.sh for partial bonding.
EOF
  exit 2
}

# Check for help first (no sudo required)
if [[ $# -eq 1 && "$1" == "--help" ]]; then
    usage
fi

# Validate argument count
[[ $# -ge 3 && $# -le 5 ]] || usage

# Check for root privileges (only after help check)
[[ ${EUID} -eq 0 ]] || err "Please run as root (sudo)."

# Parse parameters: PORT0_SUBNET PORT1_SUBNET NN [INCREMENT] [PORT_FILTER]
SUBNET0="$1"
SUBNET1="$2"
NN="$3"
INCREMENT="${4:-10}"
PORT_FILTER="${5:-all}"

# Validate PORT_FILTER
case "$PORT_FILTER" in
    0|1|all|"")
        [[ "$PORT_FILTER" == "" ]] && PORT_FILTER="all"
        ;;
    *)
        err "PORT_FILTER must be '0', '1', 'all', or empty (defaults to 'all')"
        ;;
esac

# Validate subnet format: must be exactly 3 octets (XXX.XXX.XXX)
validate_subnet() {
    local subnet="$1"
    local name="$2"
    
    # Check for exactly 2 dots (3 octets)
    local dot_count
    dot_count=$(echo "$subnet" | tr -cd '.' | wc -c)
    [[ $dot_count -eq 2 ]] || err "$name must have exactly 3 octets (e.g., 'A.B.C', not '$subnet')"
    
    # Split into octets and validate each
    local IFS='.'
    local -a octets
    read -ra octets <<< "$subnet"
    
    # Must have exactly 3 octets
    [[ ${#octets[@]} -eq 3 ]] || err "$name must have exactly 3 octets (e.g., 'A.B.C', not '$subnet')"
    
    # Each octet must be numeric and in range 0-255
    for i in "${!octets[@]}"; do
        local octet="${octets[$i]}"
        [[ -n "$octet" ]] || err "$name octet $((i+1)) is empty in '$subnet'"
        [[ "$octet" =~ ^[0-9]+$ ]] || err "$name octet $((i+1)) '$octet' must be numeric in '$subnet'"
        (( octet >= 0 && octet <= 255 )) || err "$name octet $((i+1)) '$octet' must be 0-255 in '$subnet'"
        # Prevent leading zeros (except for "0" itself)
        [[ "$octet" == "0" || "${octet:0:1}" != "0" ]] || err "$name octet $((i+1)) '$octet' has invalid leading zero in '$subnet'"
    done
}

# Validate both subnet parameters
validate_subnet "$SUBNET0" "PORT0_SUBNET"
validate_subnet "$SUBNET1" "PORT1_SUBNET"

# Validate numeric parameters
[[ "$NN" =~ ^[0-9]+$ ]] || err "NN must be an integer."
[[ "$INCREMENT" =~ ^[0-9]+$ ]] || err "INCREMENT must be an integer."
(( NN >= 1 && NN <= 244 )) || err "NN must be in 1..244 (so NN+INCREMENT <= 254)."
(( INCREMENT >= 1 && INCREMENT <= 253 )) || err "INCREMENT must be in 1..253."

NN_NEXT=$(( NN + INCREMENT ))
(( NN_NEXT <= 254 )) || err "NN+INCREMENT would exceed 254."

echo "INFO: Configuring with subnets: Port0=$SUBNET0, Port1=$SUBNET1, Filter=$PORT_FILTER"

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

  # Second iface (if present) -> NN+INCREMENT
  if (( ${#arr[@]} >= 2 )); then
    local if2="${arr[1]}"
    echo "Configuring ${if2} -> ${subnet}.${NN_NEXT}/24"
    ip -4 addr flush dev "$if2" || true
    ip link set dev "$if2" up
    ip addr add "${subnet}.${NN_NEXT}/24" dev "$if2"
  fi
}

echo "=== Detected Mellanox interfaces ==="
printf "Port 0: %s\n" "${PORT0_IFS[*]:-<none>}"
printf "Port 1: %s\n" "${PORT1_IFS[*]:-<none>}"
echo "===================================="

# Apply PORT_FILTER to determine which ports to configure
case "$PORT_FILTER" in
    all)
        assign_pair PORT0_IFS "$SUBNET0"
        assign_pair PORT1_IFS "$SUBNET1"
        ;;
    0)
        echo "INFO: Configuring port 0 only (filter=$PORT_FILTER)"
        assign_pair PORT0_IFS "$SUBNET0"
        ;;
    1)
        echo "INFO: Configuring port 1 only (filter=$PORT_FILTER)"
        assign_pair PORT1_IFS "$SUBNET1"
        ;;
esac

echo "Done."
echo "Summary:"
for ifc in "${PORT0_IFS[@]}"; do ip -4 addr show dev "$ifc" | awk -v I="$ifc" '/inet /{print "  " I ": "$2}'; done
for ifc in "${PORT1_IFS[@]}"; do ip -4 addr show dev "$ifc" | awk -v I="$ifc" '/inet /{print "  " I ": "$2}'; done

echo "NOTE: If NetworkManager or other services manage these interfaces, they may override settings."
echo "      For persistence across reboots, add equivalent config (e.g., Netplan, ifcfg, or nmcli profiles)."

echo ""
echo "INFO: For integrated configuration with bonding support, consider using:"
echo "      sudo ./mlx_config.sh <MACHINE_NAME> [OPTIONS]"

