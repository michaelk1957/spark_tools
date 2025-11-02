#!/usr/bin/env bash
# Mellanox ConnectX-7 Network Configuration Script
# Configures dual-port Mellanox CX7 devices for spark1 and spark2 machines

set -euo pipefail

# ==================== IP CONFIGURATION VARIABLES ====================
# Configure these variables to change IP addressing scheme - ALL IP LOGIC CENTRALIZED HERE

# Base subnets for each port
PORT0_SUBNET="192.168.100"      # Port 0 subnet: 192.168.100.x
PORT1_SUBNET="192.168.200"      # Port 1 subnet: 192.168.200.x

# Starting IP host numbers for each machine
SPARK1_START_IP=10              # spark1 starts at .10
SPARK2_START_IP=11              # spark2 starts at .11
IP_INCREMENT=10                 # Increment by 10 for additional interfaces

# Network mask
NETMASK=24                      # /24 subnet mask

# Bond interface names
BOND_PORT0_NAME="cx7port0"      # Bond name for port 0 interfaces  
BOND_PORT1_NAME="cx7port1"      # Bond name for port 1 interfaces
BOND_CROSS_NAME="cx7cross"      # Bond name for single cross-port bonding
BOND_CROSS0_NAME="cx7cross0"    # Bond name for first cross-port bond
BOND_CROSS1_NAME="cx7cross1"    # Bond name for second cross-port bond

# Cross-port bonding uses same subnets as regular ports
# No separate subnets needed - cross-port bonds use PORT0_SUBNET and PORT1_SUBNET

# ==================== CENTRALIZED IP CALCULATION FUNCTIONS ====================

# Get starting IP for current machine
get_machine_start_ip() {
    local machine="$1"
    if [[ "$machine" == "spark1" ]]; then
        echo "$SPARK1_START_IP"
    else
        echo "$SPARK2_START_IP"
    fi
}

# Get IP for specific port and interface index (0-based)
get_interface_ip() {
    local machine="$1"
    local port="$2"        # 0 or 1
    local iface_index="$3" # 0, 1, 2, ... (0-based)
    
    local start_ip=$(get_machine_start_ip "$machine")
    local host_num=$((start_ip + (iface_index * IP_INCREMENT)))
    
    if [[ "$port" == "0" ]]; then
        echo "${PORT0_SUBNET}.${host_num}"
    else
        echo "${PORT1_SUBNET}.${host_num}"
    fi
}

# Get bond interface IP (always uses index 0)
get_bond_ip() {
    local machine="$1"
    local port="$2"        # 0 or 1
    get_interface_ip "$machine" "$port" 0
}

# Get cross-port bond IP (single bond mode) - uses port 0 subnet
get_cross_bond_ip() {
    local machine="$1"
    local start_ip=$(get_machine_start_ip "$machine")
    echo "${PORT0_SUBNET}.${start_ip}"
}

# Get cross-port bond IP for dual bond mode
get_cross_bond_dual_ip() {
    local machine="$1"
    local bond_index="$2"  # 0 or 1
    local start_ip=$(get_machine_start_ip "$machine")
    
    if [[ "$bond_index" == "0" ]]; then
        echo "${PORT0_SUBNET}.${start_ip}"  # cx7cross0 uses port 0 subnet
    else
        echo "${PORT1_SUBNET}.${start_ip}"  # cx7cross1 uses port 1 subnet
    fi
}

# Calculate parameters for mlx_assign_ips.sh based on centralized configuration
get_mlx_assign_ips_params() {
    local machine="$1"
    
    # Get machine start IP
    local nn
    nn=$(get_machine_start_ip "$machine")
    
    # Use configured increment
    local increment="$IP_INCREMENT"
    
    # Use full subnets (new format) - no hardcoding of 192.168!
    echo "$PORT0_SUBNET $PORT1_SUBNET $nn $increment"
}

# ==================== INTERFACE DISCOVERY AND ASSIGNMENT FUNCTIONS ====================

# Check if interface is Mellanox mlx5
is_mlx5() {
    local ifc="$1"
    [[ -e "/sys/class/net/${ifc}/device/driver/module/drivers/pci:mlx5_core" ]] && return 0
    if command -v ethtool >/dev/null 2>&1; then
        if ethtool -i "$ifc" 2>/dev/null | grep -q '^driver: mlx5_core'; then
            return 0
        fi
    fi
    return 1
}

# Get port number from sysfs
get_port_from_sysfs() {
    local ifc="$1"
    local pfile="/sys/class/net/${ifc}/phys_port_name"
    if [[ -r "$pfile" ]]; then
        local name
        name=$(<"$pfile")
        if [[ "$name" =~ ^p([0-9]+)$ ]]; then
            echo "${BASH_REMATCH[1]}"
            return 0
        fi
    fi
    echo ""
    return 1
}

# Get port number from devlink
get_port_from_devlink() {
    local ifc="$1"
    command -v devlink >/dev/null 2>&1 || { echo ""; return 1; }
    local line port
    line=$(devlink port show 2>/dev/null | awk -v IF="$ifc" '$0 ~ "netdev "IF"$" {print $1; exit}')
    [[ -n "$line" ]] || { echo ""; return 1; }
    port="${line##*/}"
    port="${port%:}"
    if [[ "$port" =~ ^[0-9]+$ ]]; then
        echo $(( port - 1 ))  # Convert to 0-based
        return 0
    fi
    echo ""
    return 1
}

# Get PCI BDF for deterministic ordering
get_pci_bdf() {
    local ifc="$1"
    local devpath
    devpath=$(readlink -f "/sys/class/net/${ifc}/device" || true)
    [[ -n "$devpath" ]] || { echo "zzzz:zz:zz.z"; return 0; }
    basename "$devpath"
}

# Discover and group Mellanox interfaces by port
discover_mellanox_interfaces() {
    info "Discovering Mellanox ConnectX interfaces..."
    
    # Find all Mellanox interfaces
    local -a IFACES_MLX=()
    for ifc in /sys/class/net/*; do
        ifc="${ifc##*/}"
        [[ "$ifc" == "lo" ]] && continue
        if is_mlx5 "$ifc"; then
            IFACES_MLX+=("$ifc")
        fi
    done
    
    (( ${#IFACES_MLX[@]} > 0 )) || err "No Mellanox (mlx5_core) Ethernet interfaces found."
    
    # Group interfaces by port
    declare -ga PORT0_INTERFACES=()  # Global arrays
    declare -ga PORT1_INTERFACES=()
    
    for ifc in "${IFACES_MLX[@]}"; do
        port="$(get_port_from_sysfs "$ifc")"
        if [[ -z "$port" ]]; then
            port="$(get_port_from_devlink "$ifc")"
        fi
        [[ -n "$port" ]] || { warn "Could not determine port for $ifc; skipping."; continue; }
        
        case "$port" in
            0) PORT0_INTERFACES+=("$ifc") ;;
            1) PORT1_INTERFACES+=("$ifc") ;;
            *) warn "Unexpected port '$port' for $ifc; skipping." ;;
        esac
    done
    
    # Sort interfaces by PCI BDF for consistent ordering
    sort_interfaces_by_pci PORT0_INTERFACES
    sort_interfaces_by_pci PORT1_INTERFACES
    
    info "Port 0 interfaces: ${PORT0_INTERFACES[*]:-<none>}"
    info "Port 1 interfaces: ${PORT1_INTERFACES[*]:-<none>}"
}

# Sort interface array by PCI BDF
sort_interfaces_by_pci() {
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


# Note: Individual interface IP assignment is now handled by mlx_assign_ips.sh
# This provides consistency and avoids code duplication

# ==================== SCRIPT CONFIGURATION ====================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Function definitions
err() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "INFO: $*"; }
warn() { echo "WARNING: $*" >&2; }

usage() {
    cat <<EOF
Usage: sudo $0 <MACHINE_NAME> [OPTIONS]

DESCRIPTION:
    Configures Mellanox ConnectX-7 dual-port network interfaces for spark1 and spark2 machines.
    Each machine has a dual-port Mellanox CX7 device connected back-to-back between machines.
    
    🏗️ SYSTEM ARCHITECTURE:
    This is the MAIN ORCHESTRATOR of the Mellanox network configuration system. It coordinates
    multiple specialized scripts (mlx_bond_interfaces.sh, mlx_assign_ips.sh, mlx_unbond_interfaces.sh, 
    mlx_flush.sh) and centralizes all IP configuration. For system documentation see:
    MLX_SCRIPTS_DOCUMENTATION.md
    
    IP Addressing Scheme:
    - spark1 port0: ${PORT0_SUBNET}.${SPARK1_START_IP}/24, ${PORT0_SUBNET}.$((SPARK1_START_IP + IP_INCREMENT))/24, etc.
    - spark1 port1: ${PORT1_SUBNET}.${SPARK1_START_IP}/24, ${PORT1_SUBNET}.$((SPARK1_START_IP + IP_INCREMENT))/24, etc.
    - spark2 port0: ${PORT0_SUBNET}.${SPARK2_START_IP}/24, ${PORT0_SUBNET}.$((SPARK2_START_IP + IP_INCREMENT))/24, etc.
    - spark2 port1: ${PORT1_SUBNET}.${SPARK2_START_IP}/24, ${PORT1_SUBNET}.$((SPARK2_START_IP + IP_INCREMENT))/24, etc.

ARGUMENTS:
    MACHINE_NAME    Required. Must be either 'spark1' or 'spark2'

OPTIONS:
    --bond-same-port <PORT>   Bond interfaces associated with the same physical port:
                             all - Bond both port 0 and port 1 interfaces separately
                             0   - Bond only port 0 interfaces (creates ${BOND_PORT0_NAME})
                             1   - Bond only port 1 interfaces (creates ${BOND_PORT1_NAME})
                             
    --bond-cross-port <COUNT> Bond interfaces from different physical ports together:
                             single - Create one cross-port bond (creates ${BOND_CROSS_NAME} with IP ${PORT0_SUBNET}.x)
                             dual   - Create two cross-port bonds (creates ${BOND_CROSS0_NAME} + ${BOND_CROSS1_NAME})
                             
    --help                   Show this help message

NOTE:
    This script automatically performs cleanup before configuration:
    - Removes all existing Mellanox bonds
    - Flushes all IP addresses from Mellanox interfaces  
    - Ensures clean state before applying new configuration

EXAMPLES:
    sudo $0 spark1                          # Configure spark1 with individual interfaces
    sudo $0 spark2 --bond-same-port all     # Bond both ports separately (cx7port0 + cx7port1)
    sudo $0 spark1 --bond-same-port 0       # Bond port 0 interfaces (cx7port0) + individual IPs for port 1
    sudo $0 spark1 --bond-same-port 1       # Bond port 1 interfaces (cx7port1) + individual IPs for port 0
    sudo $0 spark2 --bond-cross-port single # Bond interfaces from different ports (cx7cross)
    sudo $0 spark1 --bond-cross-port dual   # Create two cross-port bonds (cx7cross0 + cx7cross1)

REQUIREMENTS:
    - Root privileges (run with sudo)
    - Mellanox ConnectX-7 network interfaces present
    - Existing mlx_* helper scripts in same directory

BOND MODES:
    - Same-port bonding: Groups interfaces from the same physical port for redundancy
      Uses balance-xor mode with layer2+3 hash policy for active-active operation
      
    - Cross-port bonding: Bonds interfaces from different physical ports together  
      Provides true load balancing across physical ports (experimental)
      Uses balance-xor mode with layer3+4 hash policy
      Single mode: Creates one bond using one interface from each port
      Dual mode: Creates two bonds using all available interfaces across ports

NOTES:
    - This script automatically cleans up (unbonds + flushes) before configuration
    - Calls existing mlx_assign_ips.sh, mlx_bond_interfaces.sh, mlx_unbond_interfaces.sh, mlx_flush.sh
    - ALL IP addresses are configured via centralized variables at the top of this script
    - Individual interface mode: uses mlx_assign_ips.sh with calculated parameters for consistency
    - Bonded interface mode: assigns IPs directly to bond interfaces
    - To change IP scheme: modify variables at top of script - changes apply everywhere automatically
EOF
    exit 0
}

# Parse arguments
if [[ $# -eq 0 ]]; then
    err "Missing required MACHINE_NAME argument. Use --help for usage information."
fi

MACHINE_NAME=""
BOND_MODE="none"  # Values: none, same-port, cross-port
BOND_PORTS=""     # For same-port bonding: all, 0, 1
CROSS_COUNT=""    # For cross-port bonding: single, dual

while [[ $# -gt 0 ]]; do
    case $1 in
        --help)
            usage
            ;;
        --bond-same-port)
            if [[ "$BOND_MODE" != "none" ]]; then
                err "Cannot specify multiple bonding modes. Use either --bond-same-port or --bond-cross-port."
            fi
            BOND_MODE="same-port"
            shift
            if [[ $# -eq 0 || "$1" =~ ^-- ]]; then
                err "--bond-same-port requires a port argument (all, 0, or 1)"
            fi
            case "$1" in
                all|0|1)
                    BOND_PORTS="$1"
                    shift
                    ;;
                *)
                    err "Invalid port argument for --bond-same-port: $1. Must be 'all', '0', or '1'."
                    ;;
            esac
            ;;
        --bond-cross-port)
            if [[ "$BOND_MODE" != "none" ]]; then
                err "Cannot specify multiple bonding modes. Use either --bond-same-port or --bond-cross-port."
            fi
            BOND_MODE="cross-port"
            shift
            if [[ $# -eq 0 || "$1" =~ ^-- ]]; then
                err "--bond-cross-port requires a count argument (single or dual)"
            fi
            case "$1" in
                single|dual)
                    CROSS_COUNT="$1"
                    shift
                    ;;
                *)
                    err "Invalid count argument for --bond-cross-port: $1. Must be 'single' or 'dual'."
                    ;;
            esac
            ;;
        spark1|spark2)
            if [[ -n "$MACHINE_NAME" ]]; then
                err "Machine name already specified: $MACHINE_NAME. Cannot specify multiple machine names."
            fi
            MACHINE_NAME="$1"
            shift
            ;;
        *)
            err "Unknown argument: $1. Use --help for usage information."
            ;;
    esac
done

# Validate required arguments
[[ -n "$MACHINE_NAME" ]] || err "Missing required MACHINE_NAME. Must be 'spark1' or 'spark2'."

case "$MACHINE_NAME" in
    spark1|spark2)
        info "Configuring machine: $MACHINE_NAME"
        ;;
    *)
        err "Invalid MACHINE_NAME: $MACHINE_NAME. Must be 'spark1' or 'spark2'."
        ;;
esac

# Check for root privileges (only required for actual operations, not --help)
[[ $EUID -eq 0 ]] || err "This script requires root privileges. Please run with sudo."

# Check for required helper scripts
check_script() {
    local script="$1"
    local path="$SCRIPT_DIR/$script"
    if [[ ! -f "$path" ]]; then
        err "Required helper script not found: $path"
    fi
    if [[ ! -x "$path" ]]; then
        warn "Helper script not executable, making executable: $path"
        chmod +x "$path"
    fi
}

check_script "mlx_assign_ips.sh"
check_script "mlx_bond_interfaces.sh"
check_script "mlx_unbond_interfaces.sh"
check_script "mlx_flush.sh"

# Calculate IP parameters based on machine name
if [[ "$MACHINE_NAME" == "spark1" ]]; then
    HOST_START=$SPARK1_START_IP
else
    HOST_START=$SPARK2_START_IP
fi

info "=== Mellanox ConnectX-7 Configuration for $MACHINE_NAME ==="
info "IP Configuration:"
info "  Port 0 subnet: $PORT0_SUBNET.x/$NETMASK"
info "  Port 1 subnet: $PORT1_SUBNET.x/$NETMASK"
info "  Host IP start: $HOST_START (increment by $IP_INCREMENT)"
case "$BOND_MODE" in
    same-port)
        info "Bond mode: $BOND_MODE ($BOND_PORTS)"
        ;;
    cross-port)
        info "Bond mode: $BOND_MODE ($CROSS_COUNT)"
        ;;
    none)
        info "Bond mode: $BOND_MODE"
        ;;
esac

# Step 1: Always clean up existing configuration for reliable state
info ""
info "=== Step 1: Cleaning up existing configuration ==="
info "Removing existing Mellanox bonds..."
"$SCRIPT_DIR/mlx_unbond_interfaces.sh"

# Additional verification: ensure cross-port bonds are specifically removed
info "Verifying cross-port bond cleanup..."
for cross_bond in "$BOND_CROSS_NAME" "$BOND_CROSS0_NAME" "$BOND_CROSS1_NAME"; do
    if ip link show "$cross_bond" >/dev/null 2>&1; then
        warn "Cross-port bond $cross_bond still exists, forcing removal..."
        ip link set "$cross_bond" down 2>/dev/null || true
        ip link delete "$cross_bond" 2>/dev/null || true
        if ip link show "$cross_bond" >/dev/null 2>&1; then
            warn "Failed to remove $cross_bond, continuing anyway..."
        else
            info "Successfully removed $cross_bond"
        fi
    fi
done

info "Flushing all Mellanox interface IP addresses..."
"$SCRIPT_DIR/mlx_flush.sh"

# Step 2: Discover interfaces first (needed for bond creation)
info ""
info "=== Step 2: Discovering interfaces ==="
discover_mellanox_interfaces

# Step 3: Configure bonding if requested
if [[ "$BOND_MODE" != "none" ]]; then
    info ""
    info "=== Step 3: Creating bond interfaces ==="
    
    case "$BOND_MODE" in
        same-port)
            "$SCRIPT_DIR/mlx_bond_interfaces.sh" same-port "$BOND_PORTS" "$MACHINE_NAME" "$PORT0_SUBNET" "$PORT1_SUBNET" "$SPARK1_START_IP" "$SPARK2_START_IP" "$IP_INCREMENT"
            ;;
        cross-port)
            "$SCRIPT_DIR/mlx_bond_interfaces.sh" cross-port "$CROSS_COUNT" "$PORT0_SUBNET" "$PORT1_SUBNET" "$SPARK1_START_IP" "$SPARK2_START_IP" "$IP_INCREMENT"
            ;;
    esac
    
    # Note: Slave interfaces are already clean from Step 1 cleanup (mlx_flush.sh)
    # No additional flushing needed since no IPs were assigned between cleanup and bonding
fi

# Step 4: Assign IP addresses  
info ""
info "=== Step 4: Assigning IP addresses ==="
info "DEBUG: Starting bond IP assignment (BOND_MODE=$BOND_MODE)"

if [[ "$BOND_MODE" != "none" ]]; then
    # In bond mode, assign IPs to bond interfaces using centralized IP logic
    info "Configuring bonded interfaces..."
    
    case "$BOND_MODE" in
        same-port)
            # Assign IP to port 0 bond if it exists
            if [[ ("$BOND_PORTS" == "all" || "$BOND_PORTS" == "0") ]] && ip link show "$BOND_PORT0_NAME" >/dev/null 2>&1; then
                port0_ip=$(get_bond_ip "$MACHINE_NAME" "0")
                info "Assigning ${port0_ip}/$NETMASK to $BOND_PORT0_NAME"
                ip addr flush dev "$BOND_PORT0_NAME" 2>/dev/null || true
                ip addr add "${port0_ip}/$NETMASK" dev "$BOND_PORT0_NAME"
                ip link set dev "$BOND_PORT0_NAME" up
            elif [[ ("$BOND_PORTS" == "all" || "$BOND_PORTS" == "0") ]]; then
                warn "Bond interface $BOND_PORT0_NAME not found"
            fi
            
            # Assign IP to port 1 bond if it exists
            if [[ ("$BOND_PORTS" == "all" || "$BOND_PORTS" == "1") ]] && ip link show "$BOND_PORT1_NAME" >/dev/null 2>&1; then
                port1_ip=$(get_bond_ip "$MACHINE_NAME" "1")
                info "Assigning ${port1_ip}/$NETMASK to $BOND_PORT1_NAME"
                ip addr flush dev "$BOND_PORT1_NAME" 2>/dev/null || true
                ip addr add "${port1_ip}/$NETMASK" dev "$BOND_PORT1_NAME"
                ip link set dev "$BOND_PORT1_NAME" up
            elif [[ ("$BOND_PORTS" == "all" || "$BOND_PORTS" == "1") ]]; then
                warn "Bond interface $BOND_PORT1_NAME not found"
            fi
            ;;
            
        cross-port)
            # Give bonds a moment to stabilize after creation
            info "Waiting for cross-port bond interfaces to stabilize..."
            sleep 2
            
            case "$CROSS_COUNT" in
                single)
                    # Check if bond exists and show debug info
                    info "Checking for cross-port bond: $BOND_CROSS_NAME"
                    if ip link show "$BOND_CROSS_NAME" >/dev/null 2>&1; then
                        info "Bond $BOND_CROSS_NAME found, checking status..."
                        if [[ -f "/proc/net/bonding/$BOND_CROSS_NAME" ]]; then
                            info "Bond status available, proceeding with IP assignment"
                            cross_ip=$(get_cross_bond_ip "$MACHINE_NAME")
                            info "Assigning ${cross_ip}/$NETMASK to $BOND_CROSS_NAME"
                            ip addr flush dev "$BOND_CROSS_NAME" 2>/dev/null || true
                            ip addr add "${cross_ip}/$NETMASK" dev "$BOND_CROSS_NAME"
                            ip link set dev "$BOND_CROSS_NAME" up
                            info "Successfully configured $BOND_CROSS_NAME with IP ${cross_ip}/$NETMASK"
                        else
                            warn "Bond $BOND_CROSS_NAME exists but bonding info not available"
                        fi
                    else
                        warn "Cross-port bond interface $BOND_CROSS_NAME not found"
                        info "Available network interfaces:"
                        ip link show | grep -E "^[0-9]+:" | head -10
                    fi
                    ;;
                dual)
                    # Assign IPs to dual cross-port bonds
                    for bond_idx in 0 1; do
                        if [[ "$bond_idx" == "0" ]]; then
                            bond_name="$BOND_CROSS0_NAME"
                            cross_ip=$(get_cross_bond_dual_ip "$MACHINE_NAME" "0")
                        else
                            bond_name="$BOND_CROSS1_NAME"
                            cross_ip=$(get_cross_bond_dual_ip "$MACHINE_NAME" "1")
                        fi
                        
                        info "Checking for cross-port bond: $bond_name"
                        if ip link show "$bond_name" >/dev/null 2>&1; then
                            info "Bond $bond_name found, checking status..."
                            if [[ -f "/proc/net/bonding/$bond_name" ]]; then
                                info "Bond status available, proceeding with IP assignment"
                                info "Assigning ${cross_ip}/$NETMASK to $bond_name"
                                ip addr flush dev "$bond_name" 2>/dev/null || true
                                ip addr add "${cross_ip}/$NETMASK" dev "$bond_name"
                                ip link set dev "$bond_name" up
                                info "Successfully configured $bond_name with IP ${cross_ip}/$NETMASK"
                            else
                                warn "Bond $bond_name exists but bonding info not available"
                            fi
                        else
                            warn "Cross-port bond interface $bond_name not found"
                        fi
                    done
                    ;;
            esac
            ;;
    esac
    
    
else
    # In individual interface mode, call mlx_assign_ips.sh with centralized parameters
    info "Configuring individual interfaces using mlx_assign_ips.sh..."
    
    # Calculate parameters based on centralized configuration
    params=$(get_mlx_assign_ips_params "$MACHINE_NAME")
    read -r port0_subnet port1_subnet nn increment <<< "$params"
    
    info "Calling: mlx_assign_ips.sh $port0_subnet $port1_subnet $nn $increment"
    info "  (Port 0: ${port0_subnet}.${nn}, ${port0_subnet}.$((nn + increment)))"
    info "  (Port 1: ${port1_subnet}.${nn}, ${port1_subnet}.$((nn + increment)))"
    
    # Call the standalone script with calculated parameters (new format)
    "$SCRIPT_DIR/mlx_assign_ips.sh" "$port0_subnet" "$port1_subnet" "$nn" "$increment"
fi

# Step 6: Display configuration summary
info ""
info "=== Configuration Summary ==="

# Show all Mellanox interface IP assignments
# Find and display all Mellanox interfaces and their IPs
for ifc in /sys/class/net/*; do
    ifc="${ifc##*/}"
    [[ "$ifc" == "lo" ]] && continue
    
    if is_mlx5 "$ifc" || [[ "$ifc" == "$BOND_PORT0_NAME" ]] || [[ "$ifc" == "$BOND_PORT1_NAME" ]] || [[ "$ifc" == "$BOND_CROSS_NAME" ]] || [[ "$ifc" == "$BOND_CROSS0_NAME" ]] || [[ "$ifc" == "$BOND_CROSS1_NAME" ]]; then
        ip_info=$(ip -4 addr show dev "$ifc" 2>/dev/null | awk '/inet /{print $2}' | head -1)
        if [[ -n "$ip_info" ]]; then
            info "  $ifc: $ip_info"
        else
            info "  $ifc: no IP assigned"
        fi
    fi
done

info ""
info "Mellanox ConnectX-7 configuration completed for $MACHINE_NAME"
case "$BOND_MODE" in
    same-port)
        info "Mode: same-port bonded interfaces ($BOND_PORTS)"
        ;;
    cross-port)
        info "Mode: cross-port bonded interfaces"
        ;;
    none)
        info "Mode: individual interfaces"
        ;;
esac

if [[ "$BOND_MODE" != "none" ]]; then
    info ""
    info "Bond status can be checked with:"
    case "$BOND_MODE" in
        same-port)
            if [[ "$BOND_PORTS" == "all" || "$BOND_PORTS" == "0" ]]; then
                info "  cat /proc/net/bonding/$BOND_PORT0_NAME"
            fi
            if [[ "$BOND_PORTS" == "all" || "$BOND_PORTS" == "1" ]]; then
                info "  cat /proc/net/bonding/$BOND_PORT1_NAME"
            fi
            ;;
        cross-port)
            case "$CROSS_COUNT" in
                single)
                    info "  cat /proc/net/bonding/$BOND_CROSS_NAME"
                    ;;
                dual)
                    info "  cat /proc/net/bonding/$BOND_CROSS0_NAME"
                    info "  cat /proc/net/bonding/$BOND_CROSS1_NAME"
                    ;;
            esac
            ;;
    esac
fi

info ""
info "To test connectivity between machines, try:"
# Calculate other machine's IPs using centralized functions
if [[ "$MACHINE_NAME" == "spark1" ]]; then
    other_machine="spark2"
else
    other_machine="spark1"
fi

case "$BOND_MODE" in
    same-port)
        if [[ "$BOND_PORTS" == "all" || "$BOND_PORTS" == "0" ]]; then
            other_port0_ip=$(get_bond_ip "$other_machine" "0")
            info "  ping $other_port0_ip  # Test port 0 connectivity"
        fi
        if [[ "$BOND_PORTS" == "all" || "$BOND_PORTS" == "1" ]]; then
            other_port1_ip=$(get_bond_ip "$other_machine" "1")
            info "  ping $other_port1_ip  # Test port 1 connectivity"
        fi
        ;;
    cross-port)
        case "$CROSS_COUNT" in
            single)
                other_cross_ip=$(get_cross_bond_ip "$other_machine")
                info "  ping $other_cross_ip  # Test cross-port connectivity"
                ;;
            dual)
                other_cross0_ip=$(get_cross_bond_dual_ip "$other_machine" "0")
                other_cross1_ip=$(get_cross_bond_dual_ip "$other_machine" "1")
                info "  ping $other_cross0_ip  # Test first cross-port bond connectivity"
                info "  ping $other_cross1_ip  # Test second cross-port bond connectivity"
                ;;
        esac
        ;;
    none)
        other_port0_ip=$(get_bond_ip "$other_machine" "0")
        other_port1_ip=$(get_bond_ip "$other_machine" "1")
        info "  ping $other_port0_ip  # Test port 0 connectivity"
        info "  ping $other_port1_ip  # Test port 1 connectivity"
        ;;
esac
