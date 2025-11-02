#!/usr/bin/env bash
# Mellanox Interface Bonding Script
# Bonds Mellanox network interfaces using active-backup mode for high availability

set -euo pipefail

# Helper function to call mlx_assign_ips.sh for a specific port
assign_port_ips_via_script() {
    local machine="$1"
    local port="$2"        # 0 or 1
    local port0_subnet="$3"
    local port1_subnet="$4"
    local spark1_start_ip="$5"
    local spark2_start_ip="$6"
    local increment="$7"
    
    info "Assigning IPs to port $port interfaces using mlx_assign_ips.sh"
    
    # Get machine-specific starting IP
    local start_ip
    if [[ "$machine" == "spark1" ]]; then
        start_ip="$spark1_start_ip"
    else
        start_ip="$spark2_start_ip"
    fi
    
    # Get the directory where this script is located
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    
    # Call mlx_assign_ips.sh with port filter
    info "Calling: $script_dir/mlx_assign_ips.sh $port0_subnet $port1_subnet $start_ip $increment $port"
    "$script_dir/mlx_assign_ips.sh" "$port0_subnet" "$port1_subnet" "$start_ip" "$increment" "$port"
}

usage() {
    cat <<EOF
Usage: sudo $0 <BOND_MODE> [PORT|COUNT] [MACHINE_NAME] [PORT0_SUBNET] [PORT1_SUBNET] [SPARK1_IP] [SPARK2_IP] [INCREMENT]

DESCRIPTION:
    Bonds Mellanox network interfaces using Linux bonding driver in active-active mode.
    Supports two bonding modes: same-port bonding and cross-port bonding.
    
    🏗️ SYSTEM INTEGRATION:
    This script is part of the integrated Mellanox network configuration system and is 
    typically called by mlx_config.sh which provides centralized IP parameter management.
    For complete network configuration, prefer: sudo ./mlx_config.sh <MACHINE_NAME> [OPTIONS]
    System documentation: MLX_SCRIPTS_DOCUMENTATION.md

ARGUMENTS:
    BOND_MODE    Specify bonding mode:
                 same-port - Bond interfaces from the same physical port
                 cross-port - Bond interfaces from different physical ports
                 
    PORT         Required for same-port mode:
                 all - Bond interfaces on both port 0 and port 1 (creates cx7port0 and cx7port1)
                 0   - Bond interfaces on port 0 only (creates cx7port0)  
                 1   - Bond interfaces on port 1 only (creates cx7port1)
                 
    COUNT        Required for cross-port mode:
                 single - Create one cross-port bond (creates cx7cross)
                 dual   - Create two cross-port bonds (creates cx7cross0 and cx7cross1)
                 
    MACHINE_NAME Optional for same-port mode:
                 spark1 or spark2 - When provided for partial bonding (0 or 1), 
                 calls mlx_assign_ips.sh to assign IPs to unbonded port interfaces

OPTIONS:
    --help       Show this help message

EXAMPLES:
    sudo $0 same-port all               # Bond both ports separately (cx7port0 + cx7port1)
    sudo $0 same-port 0                 # Bond port 0 interfaces only (cx7port0)
    sudo $0 same-port 0 spark1          # Bond port 0 + assign IPs to port 1 interfaces
    sudo $0 same-port 1 spark2          # Bond port 1 + assign IPs to port 0 interfaces
    sudo $0 cross-port single           # Bond interfaces from different ports (cx7cross)
    sudo $0 cross-port dual             # Create two cross-port bonds (cx7cross0 + cx7cross1)

REQUIREMENTS:
    - Root privileges (run with sudo)
    - Mellanox network interfaces present
    - Linux bonding kernel module available

BOND CONFIGURATIONS:
    Same-port bonding:
      - Mode: balance-xor (XOR policy) - active-active bonding
      - Hash policy: layer2+3 (MAC + IP based load balancing)
      - Bonds interfaces from the same physical port for redundancy
      - No switch configuration required
      
    Cross-port bonding:
      - Mode: balance-xor (XOR policy) - active-active bonding  
      - Hash policy: layer3+4 (IP + Port based load balancing)
      - Bonds interfaces from different physical ports AND different root complexes
      - Single mode: Creates one bond using interfaces from different root complexes
      - Dual mode: Creates two bonds maximizing root complex diversity
      - Optimized for maximum bandwidth across PCIe root complexes

NOTE:
    This script dynamically discovers Mellanox interfaces and groups them by port.
    Cross-port bonding distributes interfaces across physical ports for load balancing.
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

get_pci_domain() {
    # Get PCI domain (root complex) for interface
    local ifc="$1"
    local pci_bdf
    pci_bdf=$(get_pci_bdf "$ifc")
    echo "${pci_bdf%%:*}"  # Extract domain (e.g., "0000" from "0000:01:00.0")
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
if [[ $# -eq 0 ]]; then
    err "Missing required BOND_MODE argument. Usage: $0 <BOND_MODE> [PORT]. Use --help for usage information."
fi

BOND_MODE="$1"
PORTS=""
MACHINE_NAME=""

# Validate bond mode and get port argument if needed
case "$BOND_MODE" in
    same-port)
        if [[ $# -lt 2 ]]; then
            err "same-port mode requires a PORT argument and optional MACHINE_NAME. Usage: $0 same-port <PORT> [MACHINE_NAME]. Use --help for usage information."
        fi
        PORTS="$2"
        MACHINE_NAME="${3:-}"  # Optional third parameter
        
        # Extract IP configuration parameters after same-port arguments
        PORT0_SUBNET="${4:-}"
        PORT1_SUBNET="${5:-}"
        SPARK1_START_IP="${6:-}"
        SPARK2_START_IP="${7:-}"
        IP_INCREMENT="${8:-}"
        
        # Validate IP configuration parameters if machine name is provided
        if [[ -n "$MACHINE_NAME" ]]; then
            [[ -n "$PORT0_SUBNET" && -n "$PORT1_SUBNET" && -n "$SPARK1_START_IP" && -n "$SPARK2_START_IP" && -n "$IP_INCREMENT" ]] || \
                err "IP configuration parameters required when MACHINE_NAME is provided. Got: PORT0='$PORT0_SUBNET' PORT1='$PORT1_SUBNET' SPARK1='$SPARK1_START_IP' SPARK2='$SPARK2_START_IP' INC='$IP_INCREMENT'"
        fi
        
        case "$PORTS" in
            all|0|1)
                if [[ -n "$MACHINE_NAME" ]]; then
                    info "Same-port bonding for ports: $PORTS (machine: $MACHINE_NAME)"
                else
                    info "Same-port bonding for ports: $PORTS"
                fi
                ;;
            *)
                err "Invalid PORT value for same-port mode: $PORTS. Must be 'all', '0', or '1'."
                ;;
        esac
        ;;
    cross-port)
        if [[ $# -lt 2 ]]; then
            err "cross-port mode requires a COUNT argument. Usage: $0 cross-port <COUNT>. Use --help for usage information."
        fi
        CROSS_COUNT="$2"
        
        # Extract IP configuration parameters after cross-port arguments  
        PORT0_SUBNET="${3:-}"
        PORT1_SUBNET="${4:-}"
        SPARK1_START_IP="${5:-}"
        SPARK2_START_IP="${6:-}"
        IP_INCREMENT="${7:-}"
        
        case "$CROSS_COUNT" in
            single|dual)
                info "Cross-port bonding mode: $CROSS_COUNT"
                ;;
            *)
                err "Invalid COUNT value for cross-port mode: $CROSS_COUNT. Must be 'single' or 'dual'."
                ;;
        esac
        ;;
    *)
        err "Invalid BOND_MODE: $BOND_MODE. Must be 'same-port' or 'cross-port'. Use --help for usage information."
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

bond_cross_port_single() {
    local bond_name="cx7cross"
    
    # Need at least 2 ports for cross-port bonding
    local available_ports=(${!PORT_INTERFACES[@]})
    if (( ${#available_ports[@]} < 2 )); then
        err "Cross-port bonding requires at least 2 ports. Found only: ${available_ports[*]}"
    fi
    
    # Group interfaces by port and root complex
    declare -A port_root_interfaces  # key: "port:domain", value: "interface list"
    
    for port in "${available_ports[@]}"; do
        local interfaces=(${PORT_INTERFACES[$port]})
        for iface in "${interfaces[@]}"; do
            local domain
            domain=$(get_pci_domain "$iface")
            local key="${port}:${domain}"
            if [[ -n "${port_root_interfaces[$key]:-}" ]]; then
                port_root_interfaces[$key]="${port_root_interfaces[$key]} $iface"
            else
                port_root_interfaces[$key]="$iface"
            fi
        done
    done
    
    info "Interface groups by port:domain:"
    for key in "${!port_root_interfaces[@]}"; do
        info "  $key -> ${port_root_interfaces[$key]}"
    done
    
    # Find interfaces from different ports and different root complexes
    local -a cross_interfaces=()
    local -a cross_ports=()
    local -a cross_domains=()
    local primary_iface=""
    
    # Try to select one interface from each port, preferring different root complexes
    local port0 port1
    local available_ports_sorted=($(printf '%s\n' "${available_ports[@]}" | sort))
    port0="${available_ports_sorted[0]}"
    port1="${available_ports_sorted[1]}"
    
    # Get available domains for each port
    local -a port0_domains=()
    local -a port1_domains=()
    
    for key in "${!port_root_interfaces[@]}"; do
        if [[ "$key" =~ ^${port0}:(.+)$ ]]; then
            port0_domains+=("${BASH_REMATCH[1]}")
        elif [[ "$key" =~ ^${port1}:(.+)$ ]]; then
            port1_domains+=("${BASH_REMATCH[1]}")
        fi
    done
    
    info "Port $port0 available domains: ${port0_domains[*]:-<none>}"
    info "Port $port1 available domains: ${port1_domains[*]:-<none>}"
    
    # Find different root complexes to use
    local selected_domain0 selected_domain1
    local found_different_domains=false
    
    for d0 in "${port0_domains[@]}"; do
        for d1 in "${port1_domains[@]}"; do
            if [[ "$d0" != "$d1" ]]; then
                selected_domain0="$d0"
                selected_domain1="$d1"
                found_different_domains=true
                break 2
            fi
        done
    done
    
    if [[ "$found_different_domains" == "true" ]]; then
        # Select first interface from each domain
        local iface0_list=(${port_root_interfaces["${port0}:${selected_domain0}"]})
        local iface1_list=(${port_root_interfaces["${port1}:${selected_domain1}"]})
        
        local selected_iface0="${iface0_list[0]}"
        local selected_iface1="${iface1_list[0]}"
        
        cross_interfaces=("$selected_iface0" "$selected_iface1")
        cross_ports=("$port0" "$port1")
        cross_domains=("$selected_domain0" "$selected_domain1")
        primary_iface="$selected_iface0"
        
        info "✅ Cross-port bonding using DIFFERENT root complexes:"
        info "  Port $port0: $selected_iface0 (domain $selected_domain0)"
        info "  Port $port1: $selected_iface1 (domain $selected_domain1)"
    else
        # Fallback: use same root complex (old behavior)
        warn "⚠️  Cannot find interfaces from different root complexes"
        warn "⚠️  Falling back to same root complex bonding (limited bandwidth)"
        
        local interfaces0=(${PORT_INTERFACES[$port0]})
        local interfaces1=(${PORT_INTERFACES[$port1]})
        
        cross_interfaces=("${interfaces0[0]}" "${interfaces1[0]}")
        cross_ports=("$port0" "$port1")
        primary_iface="${interfaces0[0]}"
        
        info "Using interfaces from same root complex:"
        info "  Port $port0: ${interfaces0[0]}"
        info "  Port $port1: ${interfaces1[0]}"
    fi
    
    info "Creating $bond_name for single cross-port bonding (${cross_interfaces[*]})..."
    
    # Create bond interface with balance-xor and layer3+4 hash policy for cross-port bonding
    info "Creating bond interface: $bond_name"
    ip link add "$bond_name" type bond mode balance-xor miimon 100 xmit_hash_policy layer3+4 || \
        err "Failed to create $bond_name"
    
    # Verify bond was created
    if ip link show "$bond_name" >/dev/null 2>&1; then
        info "Bond interface $bond_name created successfully"
    else
        err "Bond interface $bond_name was not created properly"
    fi
    
    # Set stable MAC address (use MAC of primary interface)
    local mac_addr
    if mac_addr=$(cat "/sys/class/net/$primary_iface/address" 2>/dev/null); then
        ip link set dev "$bond_name" address "$mac_addr"
        info "Set $bond_name MAC address to: $mac_addr (from $primary_iface)"
    else
        info "Warning: Could not read MAC address for $primary_iface"
    fi
    
    # Enslave selected interfaces from different ports
    info "Adding cross-port interfaces to $bond_name..."
    for iface in "${cross_interfaces[@]}"; do
        info "  Adding interface $iface to bond $bond_name"
        ip link set dev "$iface" down
        ip link set dev "$iface" master "$bond_name" || err "Failed to add $iface to $bond_name"
        info "  Successfully added $iface to $bond_name"
    done
    
    # Verify slaves were added
    if [[ -f "/sys/class/net/$bond_name/bonding/slaves" ]]; then
        local slaves_str
        slaves_str=$(<"/sys/class/net/$bond_name/bonding/slaves")
        info "Bond $bond_name slave interfaces: $slaves_str"
    fi
    
    # Note: layer3+4 hash policy provides better load balancing across different physical ports
    info "Using balance-xor mode with layer3+4 hash - traffic distributed across ports based on IP+Port hash"
    
    # Bring everything up
    ip link set dev "$bond_name" up
    for iface in "${cross_interfaces[@]}"; do
        ip link set dev "$iface" up
    done
    
    info "$bond_name created successfully for single cross-port bonding (${cross_interfaces[*]} from ports ${cross_ports[*]})"
}

bond_cross_port_dual() {
    # Need at least 2 ports for cross-port bonding
    local available_ports=(${!PORT_INTERFACES[@]})
    if (( ${#available_ports[@]} < 2 )); then
        err "Dual cross-port bonding requires at least 2 ports. Found only: ${available_ports[*]}"
    fi
    
    # Group interfaces by port and root complex
    declare -A port_root_interfaces  # key: "port:domain", value: "interface list"
    
    for port in "${available_ports[@]}"; do
        local interfaces=(${PORT_INTERFACES[$port]})
        for iface in "${interfaces[@]}"; do
            local domain
            domain=$(get_pci_domain "$iface")
            local key="${port}:${domain}"
            if [[ -n "${port_root_interfaces[$key]:-}" ]]; then
                port_root_interfaces[$key]="${port_root_interfaces[$key]} $iface"
            else
                port_root_interfaces[$key]="$iface"
            fi
        done
    done
    
    info "Interface groups by port:domain:"
    for key in "${!port_root_interfaces[@]}"; do
        info "  $key -> ${port_root_interfaces[$key]}"
    done
    
    # Sort ports for consistent pairing
    local available_ports_sorted=($(printf '%s\n' "${available_ports[@]}" | sort))
    local port0="${available_ports_sorted[0]}"
    local port1="${available_ports_sorted[1]}"
    
    # Get available domains for each port
    local -a port0_domains=()
    local -a port1_domains=()
    
    for key in "${!port_root_interfaces[@]}"; do
        if [[ "$key" =~ ^${port0}:(.+)$ ]]; then
            port0_domains+=("${BASH_REMATCH[1]}")
        elif [[ "$key" =~ ^${port1}:(.+)$ ]]; then
            port1_domains+=("${BASH_REMATCH[1]}")
        fi
    done
    
    info "Port $port0 available domains: ${port0_domains[*]:-<none>}"
    info "Port $port1 available domains: ${port1_domains[*]:-<none>}"
    
    # Find different root complexes for cross-port bonding
    local -a domain_pairs=()
    for d0 in "${port0_domains[@]}"; do
        for d1 in "${port1_domains[@]}"; do
            if [[ "$d0" != "$d1" ]]; then
                domain_pairs+=("$d0:$d1")
            fi
        done
    done
    
    if (( ${#domain_pairs[@]} == 0 )); then
        err "Cannot create dual cross-port bonds: no interfaces from different root complexes found"
    fi
    
    # Ensure we have enough interfaces for dual bonding
    local total_cross_interfaces=0
    for pair in "${domain_pairs[@]}"; do
        IFS=':' read -ra domains <<< "$pair"
        local d0="${domains[0]}"
        local d1="${domains[1]}"
        local count0_list=(${port_root_interfaces["${port0}:${d0}"]})
        local count1_list=(${port_root_interfaces["${port1}:${d1}"]})
        total_cross_interfaces=$(( total_cross_interfaces + ${#count0_list[@]} + ${#count1_list[@]} ))
    done
    
    if (( total_cross_interfaces < 4 )); then
        err "Dual cross-port bonding requires at least 4 interfaces across different root complexes. Found: $total_cross_interfaces"
    fi
    
    # Create first cross-port bond (cx7cross0) using first available domain pair
    local bond0_name="cx7cross0"
    IFS=':' read -ra first_pair <<< "${domain_pairs[0]}"
    local domain0="${first_pair[0]}"
    local domain1="${first_pair[1]}"
    
    local iface0_list=(${port_root_interfaces["${port0}:${domain0}"]})
    local iface1_list=(${port_root_interfaces["${port1}:${domain1}"]})
    
    local bond0_iface0="${iface0_list[0]}"
    local bond0_iface1="${iface1_list[0]}"
    
    info "Creating $bond0_name with interfaces from DIFFERENT root complexes:"
    info "  $bond0_iface0 (port $port0, domain $domain0) + $bond0_iface1 (port $port1, domain $domain1)"
    
    info "Creating bond interface: $bond0_name"
    ip link add "$bond0_name" type bond mode balance-xor miimon 100 xmit_hash_policy layer3+4 || \
        err "Failed to create $bond0_name"
    
    # Verify bond was created
    if ip link show "$bond0_name" >/dev/null 2>&1; then
        info "Bond interface $bond0_name created successfully"
    else
        err "Bond interface $bond0_name was not created properly"
    fi
    
    # Set MAC address from first interface
    local mac_addr0
    if mac_addr0=$(cat "/sys/class/net/$bond0_iface0/address" 2>/dev/null); then
        ip link set dev "$bond0_name" address "$mac_addr0"
        info "Set $bond0_name MAC address to: $mac_addr0 (from $bond0_iface0)"
    fi
    
    # Add interfaces to first bond
    info "Adding interfaces to $bond0_name..."
    for iface in "$bond0_iface0" "$bond0_iface1"; do
        info "  Adding interface $iface to bond $bond0_name"
        ip link set dev "$iface" down
        ip link set dev "$iface" master "$bond0_name" || err "Failed to add $iface to $bond0_name"
        info "  Successfully added $iface to $bond0_name"
    done
    
    # Verify slaves were added
    if [[ -f "/sys/class/net/$bond0_name/bonding/slaves" ]]; then
        local slaves_str
        slaves_str=$(<"/sys/class/net/$bond0_name/bonding/slaves")
        info "Bond $bond0_name slave interfaces: $slaves_str"
    fi
    
    ip link set dev "$bond0_name" up
    for iface in "$bond0_iface0" "$bond0_iface1"; do
        ip link set dev "$iface" up
    done
    
    info "$bond0_name created successfully"
    
    # Create second cross-port bond (cx7cross1) if we have additional interfaces
    # Try to find second domain pair or use remaining interfaces from the same domains
    local bond1_created=false
    
    if (( ${#domain_pairs[@]} >= 2 )); then
        # Use second domain pair
        local bond1_name="cx7cross1"
        IFS=':' read -ra second_pair <<< "${domain_pairs[1]}"
        local domain0_2="${second_pair[0]}"
        local domain1_2="${second_pair[1]}"
        
        local iface0_2_list=(${port_root_interfaces["${port0}:${domain0_2}"]})
        local iface1_2_list=(${port_root_interfaces["${port1}:${domain1_2}"]})
        
        local bond1_iface0="${iface0_2_list[0]}"
        local bond1_iface1="${iface1_2_list[0]}"
        
        info "Creating $bond1_name with interfaces from DIFFERENT root complexes (second pair):"
        info "  $bond1_iface0 (port $port0, domain $domain0_2) + $bond1_iface1 (port $port1, domain $domain1_2)"
        
        info "Creating bond interface: $bond1_name"
        ip link add "$bond1_name" type bond mode balance-xor miimon 100 xmit_hash_policy layer3+4 || \
            err "Failed to create $bond1_name"
        
        # Verify bond was created
        if ip link show "$bond1_name" >/dev/null 2>&1; then
            info "Bond interface $bond1_name created successfully"
        else
            err "Bond interface $bond1_name was not created properly"
        fi
        
        # Set MAC address from first interface
        local mac_addr1
        if mac_addr1=$(cat "/sys/class/net/$bond1_iface0/address" 2>/dev/null); then
            ip link set dev "$bond1_name" address "$mac_addr1"
            info "Set $bond1_name MAC address to: $mac_addr1 (from $bond1_iface0)"
        fi
        
        # Add interfaces to second bond
        info "Adding interfaces to $bond1_name..."
        for iface in "$bond1_iface0" "$bond1_iface1"; do
            info "  Adding interface $iface to bond $bond1_name"
            ip link set dev "$iface" down
            ip link set dev "$iface" master "$bond1_name" || err "Failed to add $iface to $bond1_name"
            info "  Successfully added $iface to $bond1_name"
        done
        
        # Verify slaves were added
        if [[ -f "/sys/class/net/$bond1_name/bonding/slaves" ]]; then
            local slaves_str
            slaves_str=$(<"/sys/class/net/$bond1_name/bonding/slaves")
            info "Bond $bond1_name slave interfaces: $slaves_str"
        fi
        
        ip link set dev "$bond1_name" up
        for iface in "$bond1_iface0" "$bond1_iface1"; do
            ip link set dev "$iface" up
        done
        
        info "$bond1_name created successfully"
        bond1_created=true
        
    elif (( ${#iface0_list[@]} >= 2 && ${#iface1_list[@]} >= 2 )); then
        # Use remaining interfaces from the same domain pair
        local bond1_name="cx7cross1"
        local bond1_iface0="${iface0_list[1]}"
        local bond1_iface1="${iface1_list[1]}"
        
        info "Creating $bond1_name with remaining interfaces from SAME domain pair:"
        info "  $bond1_iface0 (port $port0, domain $domain0) + $bond1_iface1 (port $port1, domain $domain1)"
        
        info "Creating bond interface: $bond1_name"
        ip link add "$bond1_name" type bond mode balance-xor miimon 100 xmit_hash_policy layer3+4 || \
            err "Failed to create $bond1_name"
        
        # Verify bond was created
        if ip link show "$bond1_name" >/dev/null 2>&1; then
            info "Bond interface $bond1_name created successfully"
        else
            err "Bond interface $bond1_name was not created properly"
        fi
        
        # Set MAC address from first interface
        local mac_addr1
        if mac_addr1=$(cat "/sys/class/net/$bond1_iface0/address" 2>/dev/null); then
            ip link set dev "$bond1_name" address "$mac_addr1"
            info "Set $bond1_name MAC address to: $mac_addr1 (from $bond1_iface0)"
        fi
        
        # Add interfaces to second bond
        info "Adding interfaces to $bond1_name..."
        for iface in "$bond1_iface0" "$bond1_iface1"; do
            info "  Adding interface $iface to bond $bond1_name"
            ip link set dev "$iface" down
            ip link set dev "$iface" master "$bond1_name" || err "Failed to add $iface to $bond1_name"
            info "  Successfully added $iface to $bond1_name"
        done
        
        # Verify slaves were added
        if [[ -f "/sys/class/net/$bond1_name/bonding/slaves" ]]; then
            local slaves_str
            slaves_str=$(<"/sys/class/net/$bond1_name/bonding/slaves")
            info "Bond $bond1_name slave interfaces: $slaves_str"
        fi
        
        ip link set dev "$bond1_name" up
        for iface in "$bond1_iface0" "$bond1_iface1"; do
            ip link set dev "$iface" up
        done
        
        info "$bond1_name created successfully"
        bond1_created=true
    fi
    
    if [[ "$bond1_created" == "true" ]]; then
        info "Dual cross-port bonding completed: $bond0_name and $bond1_name"
    else
        warn "Not enough interfaces for second cross-port bond. Only $bond0_name created."
        info "Available domain pairs: ${#domain_pairs[@]}"
        info "Interfaces in first domain pair: port0=${#iface0_list[@]}, port1=${#iface1_list[@]}"
    fi
}

# Execute bonding based on bond mode
case "$BOND_MODE" in
    same-port)
        case "$PORTS" in
            all)
                bond_port 0
                bond_port 1
                ;;
            0)
                bond_port 0
                # If machine name provided, assign individual IPs to unbonded port 1 interfaces
                if [[ -n "$MACHINE_NAME" ]]; then
                    info ""
                    info "=== Configuring unbonded port 1 interfaces ==="
                    # Assign IPs to unbonded port 1 interfaces using mlx_assign_ips.sh
                    assign_port_ips_via_script "$MACHINE_NAME" "1" "$PORT0_SUBNET" "$PORT1_SUBNET" "$SPARK1_START_IP" "$SPARK2_START_IP" "$IP_INCREMENT"
                fi
                ;;
            1)
                bond_port 1
                # If machine name provided, assign individual IPs to unbonded port 0 interfaces
                if [[ -n "$MACHINE_NAME" ]]; then
                    info ""
                    info "=== Configuring unbonded port 0 interfaces ==="
                    # Assign IPs to unbonded port 0 interfaces using mlx_assign_ips.sh
                    assign_port_ips_via_script "$MACHINE_NAME" "0" "$PORT0_SUBNET" "$PORT1_SUBNET" "$SPARK1_START_IP" "$SPARK2_START_IP" "$IP_INCREMENT"
                fi
                ;;
        esac
        
        info "Same-port bonding operation completed successfully"
        info "DEBUG: About to exit same-port bonding case statement"
        info ""
        info "Same-port bonding configuration:"
        info "  - Active-active bonding of interfaces on the same physical port"
        info "  - Load balancing based on MAC address + IP address hash (layer2+3)"
        info "  - No switch configuration required"
        info "  - Physical port bandwidth is shared between bonded interfaces"
        info ""
        info "You can now assign IP addresses to the bond interface(s):"
        if [[ "$PORTS" == "all" || "$PORTS" == "0" ]]; then
            info "  Example: ip addr add <PORT0_IP>/24 dev cx7port0"
        fi
        if [[ "$PORTS" == "all" || "$PORTS" == "1" ]]; then
            info "  Example: ip addr add <PORT1_IP>/24 dev cx7port1"
        fi
        info ""
        info "To check bond status: cat /proc/net/bonding/cx7port0 (or cx7port1)"
        ;;
        
    cross-port)
        case "$CROSS_COUNT" in
            single)
                bond_cross_port_single
                
                info "Single cross-port bonding operation completed successfully"
                info ""
                info "Single cross-port bonding configuration:"
                info "  - Active-active bonding across different physical ports AND root complexes"
                info "  - Load balancing based on IP address + port hash (layer3+4)"
                info "  - Optimized for maximum PCIe bandwidth utilization"
                info "  - Uses different root complexes for true bandwidth aggregation"
                info ""
                info "You can now assign IP addresses to the cross-port bond:"
                info "  Example: ip addr add <CROSS_PORT_IP>/24 dev cx7cross"
                info ""
                info "To check bond status: cat /proc/net/bonding/cx7cross"
                ;;
            dual)
                bond_cross_port_dual
                
                info "Dual cross-port bonding operation completed successfully"
                info ""
                info "Dual cross-port bonding configuration:"
                info "  - Active-active bonding across different physical ports AND root complexes"
                info "  - Load balancing based on IP address + port hash (layer3+4)"
                info "  - Two separate bonds maximizing root complex diversity"
                info "  - Optimized for maximum aggregate PCIe bandwidth"
                info ""
                info "You can now assign IP addresses to the cross-port bonds:"
                info "  Example: ip addr add <PORT0_IP>/24 dev cx7cross0"
                info "  Example: ip addr add <PORT1_IP>/24 dev cx7cross1"
                info ""
                info "To check bond status:"
                info "  cat /proc/net/bonding/cx7cross0"
                info "  cat /proc/net/bonding/cx7cross1"
                ;;
        esac
        ;;
esac

info "All bonded interfaces should show 'MII Status: up' and 'Link Failure Count: 0'"
info ""
info "=== Bond script execution completed successfully ==="