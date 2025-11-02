#!/bin/bash
# Mellanox ConnectX Network Configuration Validation Script
# Part of the integrated Mellanox network configuration system
# 
# 🏗️ SYSTEM INTEGRATION:
# This script validates the configuration created by mlx_config.sh and other system scripts.
# It provides comprehensive validation of interface discovery, bonding, and IP assignments.
# System documentation: MLX_SCRIPTS_DOCUMENTATION.md
#
# Usage: ./mlx_check_interfaces.sh
# For network configuration: sudo ./mlx_config.sh <MACHINE_NAME> [OPTIONS]

set -euo pipefail

# Style functions
bold()  { printf "\033[1m%s\033[0m\n" "$*"; }
ok()    { printf "[\033[32mOK\033[0m] %s\n" "$*"; }
warn()  { printf "[\033[33mWARN\033[0m] %s\n" "$*"; }
err()   { printf "[\033[31mFAIL\033[0m] %s\n" "$*"; }

# Check required tools
for tool in ip ethtool; do
  if ! command -v "$tool" &>/dev/null; then
    err "Missing required tool: $tool"
    exit 1
  fi
done

# Discover Mellanox interfaces
discover_mellanox_interfaces() {
  local mlx_ifaces=()
  for ifc in $(ip link show | awk -F: '/^[0-9]+:/ && !/lo:/ {gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2}'); do
    if ethtool -i "$ifc" 2>/dev/null | grep -q "driver: mlx5_core"; then
      mlx_ifaces+=("$ifc")
    fi
  done
  echo "${mlx_ifaces[@]}"
}

# Get port key from interface
port_key() {
  local ifc="$1"
  # Try devlink first
  local port
  port=$(devlink port show 2>/dev/null | awk -v ifc="$ifc" '$0 ~ ifc {match($0, /flavour [a-z]+ pfnum [0-9]+ port ([0-9]+)/, arr); print arr[1]}' | head -1)
  if [[ -n "$port" ]]; then
    echo "p$port"
    return
  fi
  
  # Fallback to sysfs
  local pci_path="/sys/class/net/$ifc/device"
  if [[ -L "$pci_path" ]]; then
    local pci_bdf
    pci_bdf=$(basename "$(readlink -f "$pci_path")")
    local func=${pci_bdf##*.}
    echo "p$func"
  else
    echo "p?"
  fi
}

# Get master interface (if bonded)
master_of() {
  local iface="$1"
  local master_path="/sys/class/net/$iface/master"
  if [[ -L "$master_path" ]]; then
    local m
    m=$(basename "$(readlink "$master_path" 2>/dev/null)" 2>/dev/null || true)
    [[ -n "$m" && "$m" != "$iface" ]] && echo "$m" || echo ""
  else
    echo ""
  fi
}

# Get IPv4 addresses for interface
get_ipv4() {
  ip -4 addr show "$1" 2>/dev/null | awk '/inet / {print $2}' | tr '\n' ' ' | sed 's/ *$//'
}

# Get /24 subnet from CIDR
net24_of() {
  local cidr="$1"
  local ip="${cidr%/*}"
  local pfx="${cidr#*/}"
  [[ "$pfx" = "24" ]] || return 1
  IFS=. read -r a b c d <<<"$ip"
  echo "${a}.${b}.${c}.0/24"
}

# Check if interface is a bond
is_bond() {
  [[ -f "/proc/net/bonding/$1" ]]
}

# Main script
mlx_ifaces=($(discover_mellanox_interfaces))
if [[ ${#mlx_ifaces[@]} -eq 0 ]]; then
  warn "No ConnectX-7/MLX5 interfaces found"
  exit 0
fi

echo "ConnectX-7/MLX5 interfaces found: ${#mlx_ifaces[@]}"
echo

bold "Interface Configuration"
printf "%-4s | %-15s | %-12s | %-20s | %s\n" "Port" "Interface" "Bond" "IPv4 Address" "Status"
echo "-----+-----------------+--------------+----------------------+--------"

# Build port mapping
declare -A port_to_ifaces
declare -A iface_to_port
for ifc in "${mlx_ifaces[@]}"; do
  port=$(port_key "$ifc")
  port_to_ifaces["$port"]+="${port_to_ifaces[$port]:+ }$ifc"
  iface_to_port["$ifc"]="$port"
done

# Build bond mapping
declare -A bond_to_ports
declare -A bond_ips
for ifc in "${mlx_ifaces[@]}"; do
  master=$(master_of "$ifc")
  if [[ -n "$master" ]]; then
    port=${iface_to_port[$ifc]}
    # Use a simple delimiter to avoid space issues
    if [[ -z "${bond_to_ports[$master]:-}" ]]; then
      bond_to_ports["$master"]="$port"
    else
      bond_to_ports["$master"]+=",$port"
    fi
    if [[ -z "${bond_ips[$master]:-}" ]]; then
      bond_ips["$master"]=$(get_ipv4 "$master")
    fi
  fi
done

# Display configuration
error_count=0
declare -A same_port_bonds
declare -A cross_port_bonds
declare -A port_subnets
declare -A bonds_displayed  # Track which bonds we've already shown

for port in $(printf "%s\n" "${!port_to_ifaces[@]}" | sort); do
  ifaces=(${port_to_ifaces[$port]})
  
  # Check if port is bonded
  masters=()
  for ifc in "${ifaces[@]}"; do
    master=$(master_of "$ifc")
    masters+=("$master")  # Store actual master (empty string or bond name)
  done
  
  # Check bonding patterns - can have mixed bonding for cross-port bonds
  bonded_ifaces=()
  unbonded_ifaces=()
  bonds_involved=()
  
  for i in "${!ifaces[@]}"; do
    ifc="${ifaces[i]}"
    master="${masters[i]}"
    if [[ -n "$master" ]]; then
      bonded_ifaces+=("$ifc")
      if [[ ! " ${bonds_involved[*]} " =~ " $master " ]]; then
        bonds_involved+=("$master")
      fi
    else
      unbonded_ifaces+=("$ifc")
    fi
  done
  
  # Display each interface with its actual status
  for ifc in "${ifaces[@]}"; do
    master=$(master_of "$ifc")
    ifc_ip=$(get_ipv4 "$ifc")
    status="OK"
    
    if [[ -n "$master" ]]; then
      # Interface is bonded
      bond_col="$master"
      display_ip="${ifc_ip:-<slave>}"
      if [[ -n "$ifc_ip" ]]; then
        status="ERROR"  # Slaves shouldn't have IPs
        ((error_count++))
      fi
    else
      # Interface is not bonded
      bond_col="individual"
      display_ip="${ifc_ip:-<no IP>}"
    fi
    
    # Display the interface
    printf "%-4s | %-15s | %-12s | %-20s | %s\n" "$port" "$ifc" "$bond_col" "$display_ip" "$status"
  done
  
  # Show bond information if any interfaces are bonded
  for bond in "${bonds_involved[@]}"; do
    bond_ip="${bond_ips[$bond]:-<no IP>}"
    
    # Classify bond type for this port's involvement
    IFS=',' read -ra ports_in_bond <<< "${bond_to_ports[$bond]}"
    unique_ports=($(printf "%s\n" "${ports_in_bond[@]}" | sort -u))
    if [[ ${#unique_ports[@]} -eq 1 ]]; then
      same_port_bonds["$bond"]="$port"
    else
      cross_port_bonds["$bond"]="cross"
    fi
    
    # Extract subnet for validation (only if bond has IP)
    if [[ "$bond_ip" != "<no IP>" ]]; then
      for ip_cidr in $bond_ip; do
        subnet=$(net24_of "$ip_cidr" 2>/dev/null || true)
        if [[ -n "$subnet" ]]; then
          port_subnets["$port"]="$subnet"
          break
        fi
      done
    fi
    
    # Display bond (only once per bond)
    if [[ -z "${bonds_displayed[$bond]:-}" ]]; then
      printf "%-4s | %-15s | %-12s | %-20s | %s\n" "" "($bond)" "$bond" "$bond_ip" "OK"
      bonds_displayed["$bond"]="shown"
    fi
  done
done

echo
bold "Configuration Summary"

# Discover actual bonds and classify them
actual_bonds=($(find /proc/net/bonding -name '*' -type f 2>/dev/null | sed 's|.*/||' | sort))
same_port_list=""
cross_port_list=""

for bond in "${actual_bonds[@]}"; do
  if [[ -n "${same_port_bonds[$bond]:-}" ]]; then
    same_port_list="${same_port_list:+$same_port_list }$bond"
  elif [[ -n "${cross_port_bonds[$bond]:-}" ]]; then
    cross_port_list="${cross_port_list:+$cross_port_list }$bond"
  fi
done

if [[ -n "$same_port_list" ]]; then
  echo "Same-port bonds: $same_port_list"
  
  # Check subnet separation for same-port bonds
  conflict_found=false
  for portA in p0 p1; do
    for portB in p0 p1; do
      if [[ "$portA" != "$portB" ]]; then
        subnetA="${port_subnets[$portA]:-}"
        subnetB="${port_subnets[$portB]:-}"
        
        if [[ -n "$subnetA" && -n "$subnetB" && "$subnetA" == "$subnetB" ]]; then
          err "Subnet conflict: Ports $portA and $portB both use $subnetA"
          conflict_found=true
          ((error_count++))
          break 2
        fi
      fi
    done
  done
  
  if ! $conflict_found; then
    ok "Subnet separation: All bonded ports use different subnets"
  fi
fi

if [[ -n "$cross_port_list" ]]; then
  echo "Cross-port bonds: $cross_port_list"
  ok "Cross-port bonding detected - no subnet separation validation needed"
fi

if [[ -z "$same_port_list" && -z "$cross_port_list" ]]; then
  echo "No bonds detected - individual interface configuration"
fi

# Final status
echo
if (( error_count == 0 )); then
  ok "All configuration checks passed"
else
  err "Found $error_count configuration error(s)"
  exit 1
fi