#!/usr/bin/env bash
# Mellanox Interface Unbonding Script  
# Automatically discovers and removes all bonding configurations from Mellanox network interfaces

set -euo pipefail

usage() {
    cat <<EOF
Usage: sudo $0 [--help]

DESCRIPTION:
    Automatically discovers and removes Linux bonding configuration from ALL Mellanox 
    ConnectX network interfaces, regardless of bond names.
    
    🏗️ SYSTEM INTEGRATION:
    This script is part of the integrated Mellanox network configuration system and is 
    typically called by mlx_config.sh during automatic cleanup phase.
    For complete network configuration, prefer: sudo ./mlx_config.sh <MACHINE_NAME> [OPTIONS]
    System documentation: MLX_SCRIPTS_DOCUMENTATION.md
    
    This script will:
    - Discover all existing bond interfaces in the system
    - Identify which bonds contain Mellanox ConnectX interfaces
    - Unbond ALL discovered Mellanox bonds automatically
    - Restore individual interface operation

OPTIONS:
    --help   Show this help message

EXAMPLES:
    sudo $0           # Discover and unbond all Mellanox bonds

REQUIREMENTS:
    - Root privileges (run with sudo)
    - Existing bond interfaces containing Mellanox interfaces

UNBOND PROCESS:
    1. Discover all bond interfaces in /proc/net/bonding/
    2. Check each bond for Mellanox slave interfaces
    3. For each Mellanox bond found:
       - Display current bond status
       - Flush IP addresses from bond interface
       - Bring bond interface down
       - Detach slave interfaces from bond
       - Delete bond interface
       - Bring individual Mellanox interfaces back up

NOTE:
    After unbonding, individual interfaces will be up but without IP addresses.
    You'll need to manually assign IP addresses to the interfaces you want to use.
    
    Example:
      ip addr add <PORT0_IP>/24 dev <port0_interface>
      ip addr add <PORT1_IP>/24 dev <port1_interface>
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

discover_bond_interfaces() {
    # Discover all bond interfaces in the system
    local -a bond_interfaces=()
    
    info "Discovering bond interfaces in the system..."
    
    if [[ ! -d "/proc/net/bonding" ]]; then
        info "No bonding directory found - no bond interfaces exist"
        return 0
    fi
    
    for bond_file in /proc/net/bonding/*; do
        [[ -f "$bond_file" ]] || continue
        local bond_name
        bond_name="${bond_file##*/}"
        bond_interfaces+=("$bond_name")
        info "Found bond interface: $bond_name"
    done
    
    if (( ${#bond_interfaces[@]} == 0 )); then
        info "No bond interfaces found in the system"
        return 0
    fi
    
    # Set global array for use by other functions
    declare -ga BOND_INTERFACES=("${bond_interfaces[@]}")
    info "Found ${#bond_interfaces[@]} bond interface(s): ${bond_interfaces[*]}"
}

bond_contains_mellanox() {
    # Check if a bond interface contains any Mellanox slave interfaces
    local bond_name="$1"
    
    # Get list of slave interfaces from the bond
    if [[ ! -r "/sys/class/net/$bond_name/bonding/slaves" ]]; then
        return 1
    fi
    
    local slaves_str
    slaves_str=$(<"/sys/class/net/$bond_name/bonding/slaves")
    [[ -n "$slaves_str" ]] || return 1
    
    local -a slave_interfaces
    read -ra slave_interfaces <<< "$slaves_str"
    
    # Check if any slave is a Mellanox interface
    for iface in "${slave_interfaces[@]}"; do
        if is_mlx5 "$iface"; then
            return 0  # Found at least one Mellanox interface
        fi
    done
    
    return 1  # No Mellanox interfaces found
}

unbond_mellanox_bond() {
    local bond_name="$1"
    
    info "Unbonding Mellanox bond: $bond_name"
    
    # Check if bond exists
    if [[ ! -e "/proc/net/bonding/$bond_name" ]]; then
        warn "$bond_name no longer exists, skipping"
        return 0
    fi
    
    # Get list of slave interfaces from the bond
    local -a slave_interfaces=()
    local -a mellanox_interfaces=()
    
    if [[ -r "/sys/class/net/$bond_name/bonding/slaves" ]]; then
        local slaves_str
        slaves_str=$(<"/sys/class/net/$bond_name/bonding/slaves")
        if [[ -n "$slaves_str" ]]; then
            read -ra slave_interfaces <<< "$slaves_str"
            
            # Filter out only Mellanox interfaces
            for iface in "${slave_interfaces[@]}"; do
                if is_mlx5 "$iface"; then
                    mellanox_interfaces+=("$iface")
                fi
            done
            
            info "Found slave interfaces in $bond_name: ${slave_interfaces[*]}"
            info "Mellanox interfaces in bond: ${mellanox_interfaces[*]}"
        fi
    fi
    
    # Show current bond status
    info "Current $bond_name status:"
    cat "/proc/net/bonding/$bond_name" | head -n 10 || warn "Could not read $bond_name status"
    
    # Remove IPs from the bond
    info "Flushing IP addresses from $bond_name..."
    ip addr flush dev "$bond_name" 2>/dev/null || warn "Could not flush $bond_name addresses"
    
    # Bring the bond down
    info "Bringing $bond_name down..."
    ip link set "$bond_name" down || warn "Could not bring $bond_name down"
    
    # Detach all slave interfaces
    if (( ${#slave_interfaces[@]} > 0 )); then
        info "Detaching slave interfaces from $bond_name..."
        for iface in "${slave_interfaces[@]}"; do
            info "Removing $iface from $bond_name..."
            ip link set "$iface" down 2>/dev/null || warn "Could not bring down $iface"
            ip link set "$iface" nomaster 2>/dev/null || warn "Could not remove $iface from $bond_name"
        done
    else
        warn "No slave interfaces found for $bond_name"
    fi
    
    # Delete the bond device
    info "Deleting $bond_name interface..."
    ip link delete "$bond_name" || err "Failed to delete $bond_name"
    
    # Bring Mellanox interfaces back up
    if (( ${#mellanox_interfaces[@]} > 0 )); then
        info "Bringing Mellanox interfaces back up..."
        for iface in "${mellanox_interfaces[@]}"; do
            ip link set "$iface" up || warn "Could not bring up $iface"
            
            # Display port information if available
            local port
            port="$(get_port_from_sysfs "$iface")"
            if [[ -z "$port" ]]; then
                port="$(get_port_from_devlink "$iface")"
            fi
            if [[ -n "$port" ]]; then
                info "Brought up Mellanox interface: $iface (port $port)"
            else
                info "Brought up Mellanox interface: $iface"
            fi
        done
        
        info "$bond_name unbonding completed successfully (${mellanox_interfaces[*]})"
    else
        info "$bond_name unbonding completed (no Mellanox interfaces found)"
    fi
}

# Parse arguments
if [[ $# -gt 0 && "$1" == "--help" ]]; then
    usage
fi

# Check for root privileges
[[ $EUID -eq 0 ]] || err "This script requires root privileges. Please run with sudo."

# No other arguments should be provided
[[ $# -eq 0 ]] || err "No arguments required. This script auto-discovers all Mellanox bonds. Use --help for usage information."

info "=== Automatic Mellanox Bond Discovery and Unbonding ==="
info ""

# Discover all bond interfaces
declare -a BOND_INTERFACES=()
discover_bond_interfaces

# If no bonds found, exit early
if (( ${#BOND_INTERFACES[@]} == 0 )); then
    info "No bond interfaces found in the system. Nothing to unbond."
    exit 0
fi

info ""
info "=== Analyzing bonds for Mellanox interfaces ==="

# Find bonds that contain Mellanox interfaces
declare -a MELLANOX_BONDS=()
for bond_name in "${BOND_INTERFACES[@]}"; do
    if bond_contains_mellanox "$bond_name"; then
        MELLANOX_BONDS+=("$bond_name")
        info "✓ $bond_name contains Mellanox interfaces"
    else
        info "✗ $bond_name does not contain Mellanox interfaces (skipping)"
    fi
done

# If no Mellanox bonds found, exit
if (( ${#MELLANOX_BONDS[@]} == 0 )); then
    info ""
    info "No bonds containing Mellanox interfaces found. Nothing to unbond."
    exit 0
fi

info ""
info "Found ${#MELLANOX_BONDS[@]} bond(s) containing Mellanox interfaces: ${MELLANOX_BONDS[*]}"
info ""
info "=== Unbonding Mellanox bonds ==="

# Unbond all Mellanox bonds
for bond_name in "${MELLANOX_BONDS[@]}"; do
    info ""
    info "--- Processing $bond_name ---"
    unbond_mellanox_bond "$bond_name"
done

info ""
info "=== Unbonding Summary ==="
info "Successfully processed ${#MELLANOX_BONDS[@]} Mellanox bond(s): ${MELLANOX_BONDS[*]}"
info "All individual Mellanox interfaces are now up and available for use"
info ""
info "To assign IP addresses to individual interfaces, use commands like:"
info "  ip addr add <IP_ADDRESS>/24 dev <interface_name>"
info ""
info "Use 'ip link show' to see all available network interfaces"

exit 0