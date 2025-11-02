#!/usr/bin/env bash
# Mellanox Interface Bonding Script
# Bonds Mellanox network interfaces using active-backup mode for high availability

set -euo pipefail

usage() {
    cat <<EOF
Usage: sudo $0 <PORTS>

DESCRIPTION:
    Bonds Mellanox network interfaces using Linux bonding driver in active-backup mode.
    Creates bond interfaces for specified ports to provide high availability and failover
    between physical functions (PFs) on the same physical port.

    Port 0 interfaces: enp1s0f0np0, enP2p1s0f0np0 -> cx7port0
    Port 1 interfaces: enp1s0f1np1, enP2p1s0f1np1 -> cx7port1

ARGUMENTS:
    PORTS    Specify which ports to bond:
             all - Bond interfaces on both port 0 and port 1 (creates cx7port0 and cx7port1)
             0   - Bond interfaces on port 0 only (creates cx7port0)  
             1   - Bond interfaces on port 1 only (creates cx7port1)

OPTIONS:
    --help   Show this help message

EXAMPLES:
    sudo $0 all    # Bond both ports
    sudo $0 0      # Bond port 0 interfaces only
    sudo $0 1      # Bond port 1 interfaces only

REQUIREMENTS:
    - Root privileges (run with sudo)
    - Mellanox network interfaces present
    - Linux bonding kernel module available

BOND CONFIGURATION:
    - Mode: balance-xor (XOR policy) - active-active bonding
    - Hash policy: layer2+3 (MAC + IP based load balancing)
    - MII monitoring: 100ms intervals
    - Optimized for multiple functions on same physical port
    - No switch configuration required

NOTE:
    This script assumes standard Mellanox interface naming. Adjust interface names
    if your system uses different naming conventions.
EOF
    exit 0
}

err() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "INFO: $*"; }
warn() { echo "WARNING: $*" >&2; }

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
    # Returns port number if discoverable, empty otherwise.
    local ifc="$1"
    local pfile="/sys/class/net/${ifc}/phys_port_name"
    if [[ -r "$pfile" ]]; then
        local name
        name=$(<"$pfile")
        # Common mlx5 format: "p0", "p1", etc.
        if [[ "$name" =~ ^p([0-9]+)$ ]]; then
            echo "${BASH_REMATCH[1]}"
            return 0
        fi
    fi
    echo ""
    return 1
}

get_port_from_devlink() {
    # Returns port number via devlink if possible; empty on failure.
    local ifc="$1"
    command -v devlink >/dev/null 2>&1 || { echo ""; return 1; }
    local line port
    line=$(devlink port show 2>/dev/null | awk -v IF="$ifc" '$0 ~ "netdev "IF"$" {print $1; exit}')
    [[ -n "$line" ]] || { echo ""; return 1; }
    port="${line##*/}"       # e.g., "1:" or "2:"
    port="${port%:}"         # strip trailing colon -> "1"
    if [[ "$port" =~ ^[0-9]+$ ]]; then
        # devlink ports are 1-based; convert to 0-based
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

discover_mellanox_interfaces() {
    info "Discovering Mellanox ConnectX interfaces..."
    
    # Find all Mellanox interfaces
    local -a IFACES_MLX=()
    for ifc in /sys/class/net/*; do
        ifc="${ifc##*/}"
        [[ "$ifc" == "lo" ]] && continue
        if is_mlx5 "$ifc"; then
            IFACES_MLX+=("$ifc")
            info "Found Mellanox interface: $ifc"
        fi
    done

    (( ${#IFACES_MLX[@]} > 0 )) || err "No Mellanox (mlx5_core) Ethernet interfaces found."

    # Group interfaces by port
    declare -gA PORT_INTERFACES=()  # Global associative array
    declare -gA PORT_PRIMARY=()     # Global associative array
    declare -a ALL_PORTS=()

    for ifc in "${IFACES_MLX[@]}"; do
        port="$(get_port_from_sysfs "$ifc")"
        if [[ -z "$port" ]]; then
            port="$(get_port_from_devlink "$ifc")"
        fi
        [[ -n "$port" ]] || { warn "Could not determine port for $ifc; skipping."; continue; }
        
        # Add port to list if not seen before
        if [[ ! " ${ALL_PORTS[*]:-} " =~ " $port " ]]; then
            ALL_PORTS+=("$port")
        fi
        
        # Add interface to port group
        if [[ -n "${PORT_INTERFACES[$port]:-}" ]]; then
            PORT_INTERFACES[$port]="${PORT_INTERFACES[$port]} $ifc"
        else
            PORT_INTERFACES[$port]="$ifc"
        fi
        
        # Set primary interface (first one discovered for each port)
        if [[ -z "${PORT_PRIMARY[$port]:-}" ]]; then
            PORT_PRIMARY[$port]="$ifc"
        fi
    done

    # Sort interfaces within each port by PCI BDF for consistency
    for port in "${!PORT_INTERFACES[@]}"; do
        local interfaces_str="${PORT_INTERFACES[$port]}"
        local -a interfaces
        read -ra interfaces <<< "$interfaces_str"
        
        # Sort by PCI BDF
        local -a sorted_interfaces=()
        while IFS= read -r line; do
            sorted_interfaces+=("${line#* }")  # Remove PCI BDF, keep interface name
        done < <(
            for ifc in "${interfaces[@]}"; do
                printf "%s %s\n" "$(get_pci_bdf "$ifc")" "$ifc"
            done | sort -k1,1V
        )
        
        PORT_INTERFACES[$port]="${sorted_interfaces[*]}"
        info "Port $port interfaces: ${PORT_INTERFACES[$port]} (primary: ${PORT_PRIMARY[$port]})"
    done

    info "Discovered ${#IFACES_MLX[@]} Mellanox interfaces on ${#ALL_PORTS[@]} ports"
}

# Parse arguments
if [[ $# -eq 1 && "$1" == "--help" ]]; then
    usage
fi

# Check for root privileges (only required for actual operations, not --help)
[[ $EUID -eq 0 ]] || err "This script requires root privileges. Please run with sudo."

# Validate required arguments
[[ $# -eq 1 ]] || err "Missing required PORTS argument. Usage: $0 <PORTS>. Use --help for usage information."

PORTS="$1"

# Validate ports argument
case "$PORTS" in
    all|0|1)
        info "Bonding ports: $PORTS"
        ;;
    *)
        err "Invalid --ports value: $PORTS. Must be 'all', '0', or '1'."
        ;;
esac

# Discover Mellanox interfaces dynamically
discover_mellanox_interfaces

# Load bonding driver
info "Loading bonding kernel module..."
modprobe bonding || err "Failed to load bonding module"

bond_port() {
    local port_num="$1"
    local bond_name="cx7port${port_num}"
    
    # Validate port number
    [[ -n "${PORT_INTERFACES[$port_num]:-}" ]] || err "Invalid port number: $port_num. Supported ports: ${!PORT_INTERFACES[*]}"
    
    # Get interface names for this port
    local interfaces=(${PORT_INTERFACES[$port_num]})
    local primary_iface="${PORT_PRIMARY[$port_num]}"
    
    info "Creating $bond_name for Port $port_num interfaces (${interfaces[*]})..."
    
    # Create bond interface with balance-xor for active-active bonding (same physical port)
    ip link add "$bond_name" type bond mode balance-xor miimon 100 xmit_hash_policy layer2+3 || \
        err "Failed to create $bond_name"
    
    # Set stable MAC address (use MAC of primary interface)
    local mac_addr
    if mac_addr=$(cat "/sys/class/net/$primary_iface/address" 2>/dev/null); then
        ip link set dev "$bond_name" address "$mac_addr"
        info "Set $bond_name MAC address to: $mac_addr (from $primary_iface)"
    else
        info "Warning: Could not read MAC address for $primary_iface"
    fi
    
    # Enslave all interfaces for this port
    info "Adding port $port_num interfaces to $bond_name..."
    for iface in "${interfaces[@]}"; do
        ip link set dev "$iface" down
        ip link set dev "$iface" master "$bond_name" || err "Failed to add $iface to $bond_name"
    done
    
    # Note: balance-xor mode uses both interfaces actively based on hash policy
    info "Using balance-xor mode - traffic distributed across interfaces based on MAC+IP hash"
    
    # Bring everything up
    ip link set dev "$bond_name" up
    for iface in "${interfaces[@]}"; do
        ip link set dev "$iface" up
    done
    
    info "$bond_name created successfully for port $port_num interfaces (${interfaces[*]})"
}

# Execute bonding based on ports argument
case "$PORTS" in
    all)
        bond_port 0
        bond_port 1
        ;;
    0)
        bond_port 0
        ;;
    1)
        bond_port 1
        ;;
esac

info "Active-active bonding operation completed successfully"
info ""
info "Bonding multiple functions on the same physical port:"
info "  - Both interfaces will actively transmit traffic"
info "  - Load balancing based on MAC address + IP address hash"
info "  - No switch configuration required"
info "  - Physical port bandwidth is shared between bonded interfaces"
info ""
info "You can now assign IP addresses to the bond interface(s):"
if [[ "$PORTS" == "all" || "$PORTS" == "0" ]]; then
    info "  Example: ip addr add 192.168.100.10/24 dev cx7port0"
fi
if [[ "$PORTS" == "all" || "$PORTS" == "1" ]]; then
    info "  Example: ip addr add 192.168.101.10/24 dev cx7port1"
fi
info ""
info "To check bond status: cat /proc/net/bonding/cx7port0 (or cx7port1)"
info "Both interfaces should show 'MII Status: up' and 'Link Failure Count: 0'"