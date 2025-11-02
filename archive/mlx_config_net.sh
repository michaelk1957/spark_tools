#!/usr/bin/env bash
# Configure network IPs for Mellanox devices on local and remote nodes
# This script discovers Mellanox interfaces on both hosts and plans coordinated IP assignments
# Usage: ./mlx_config_net.sh <remote_host>

set -euo pipefail

err() { echo "ERROR: $*" >&2; exit 1; }

usage() {
  cat >&2 <<EOF
Usage: sudo $0 <remote_host>

Arguments:
  remote_host    Hostname or IP of the remote machine with connected Mellanox NICs

Requirements:
  - Root privileges (sudo) on local host for network interface configuration
  - SSH access to remote host with sudo privileges for network commands
  - Mellanox (mlx5) network interfaces on both hosts

This script will:
1. Discover Mellanox interfaces on both local and remote hosts
2. Test actual connectivity by assigning temporary test IPs
3. Determine real connection topology based on ping tests
4. Plan coordinated IP assignments for physically connected interface pairs
5. Print planned assignments without applying final configuration

Examples:
  sudo $0 server2.example.com
  sudo $0 192.168.1.100

Note: Ensure SSH passwordless access or be prepared to enter passwords for remote sudo operations.
EOF
  exit 2
}

[[ $# -eq 1 ]] || usage
REMOTE_HOST="$1"

# Determine which user to use for SSH connections
if [[ -n "${SUDO_USER:-}" ]]; then
    SSH_USER="$SUDO_USER"
    echo "Running under sudo as $EUID, will SSH as user: $SSH_USER"
else
    SSH_USER="$(whoami)"
fi

# Check for root privileges and SSH environment
if [[ $EUID -ne 0 ]]; then
    err "This script requires root privileges to configure network interfaces.
Please run with sudo:
    sudo $0 $REMOTE_HOST

Note: Remote host configuration options:
  1. Configure passwordless sudo for 'ip' commands on remote host
  2. Or run this script as a user that has sudo access on remote host
  3. Or set up SSH key authentication for root user"
fi

# Check remote sudo access
echo "Checking remote sudo access..."
check_remote_sudo() {
    local remote_host="$1"
    
    # Test if we can run sudo commands on remote host
    if ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes "$SSH_USER@$remote_host" 'sudo -n ip link show lo' >/dev/null 2>&1; then
        echo "✓ Passwordless sudo access confirmed on $remote_host as $SSH_USER"
        return 0
    elif ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$SSH_USER@$remote_host" 'sudo ip link show lo' >/dev/null 2>&1; then
        echo "✓ Sudo access confirmed on $remote_host as $SSH_USER (may prompt for password)"
        return 0
    else
        echo "✗ No sudo access detected on $remote_host"
        echo ""
        echo "To fix this, on $remote_host run:"
        echo "  sudo visudo -f /etc/sudoers.d/\$USER-network"
        echo "  # Add this line:"
        echo "  \$USER ALL=(ALL) NOPASSWD: /usr/bin/ip, /usr/sbin/ip, /bin/ip"
        echo ""
        echo "Or for full access (less secure):"
        echo "  \$USER ALL=(ALL) NOPASSWD: ALL"
        echo ""
        read -p "Continue anyway? Script may fail at network configuration (y/N): " -r
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            exit 1
        fi
        return 1
    fi
}

# Check if SSH agent is available when running under sudo
if [[ -n "${SUDO_USER:-}" ]] && [[ -z "${SSH_AUTH_SOCK:-}" ]]; then
    echo "WARNING: Running under sudo without SSH agent access."
    echo "If SSH connection fails, try one of these alternatives:"
    echo "  1. sudo -E $0 $REMOTE_HOST    (preserve environment)" 
    echo "  2. Run script as regular user and manually sudo network commands"
    echo ""
fi

# Check remote sudo access before proceeding
check_remote_sudo "$REMOTE_HOST"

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
  # devlink port show lines look like:
  # pci/0000:af:00.1/1: type eth netdev eth0
  # We match the netdev, then extract the last path component, convert to 0-based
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

discover_remote_interfaces() {
  local remote_host="$1"
  
  echo "Testing SSH connectivity to $remote_host..."
  
  # Test basic SSH connectivity first
  echo "Attempting SSH connection (this may prompt for password)..."
  echo "Note: Bypassing host key verification to avoid sudo/root known_hosts conflicts"
  
  # Try passwordless first, then allow interactive if needed
  # Add UserKnownHostsFile=/dev/null to bypass host key verification issues under sudo
  if ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes "$SSH_USER@$remote_host" 'echo "SSH connection successful"' 2>/dev/null; then
    echo "Passwordless SSH connection successful as $SSH_USER"
  elif ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=no "$SSH_USER@$remote_host" 'echo "SSH connection successful"'; then
    echo "SSH connection successful (with authentication) as $SSH_USER"
  else
    echo "ERROR: Cannot establish SSH connection to $remote_host"
    echo ""
    echo "Please ensure:"
    echo "  1. Host $remote_host is reachable: ping $remote_host"
    echo "  2. SSH access works: ssh $SSH_USER@$remote_host"
    echo "  3. For automated operation, set up SSH key authentication:"
    echo "     ssh-copy-id $SSH_USER@$remote_host"
    echo "  4. If getting host key errors under sudo, the script should handle them automatically"
    echo "  5. Alternative: remove conflicting host key with:"
    echo "     sudo ssh-keygen -f '/root/.ssh/known_hosts' -R '$remote_host'"
    echo ""
    echo "Manual test: ssh $SSH_USER@$remote_host 'echo test'"
    return 1
  fi
  
  echo "SSH connection successful, discovering remote interfaces..."
  
  # Create remote discovery script
  read -r -d '' remote_script <<'EOS' || true
#!/usr/bin/env bash
# Remote interface discovery script
set -euo pipefail

is_mlx5() {
  local ifc="$1"
  [[ -e "/sys/class/net/${ifc}/device/driver/module/drivers/pci:mlx5_core" ]] && return 0
  if command -v ethtool >/dev/null 2>&1; then
    ethtool -i "$ifc" 2>/dev/null | grep -q '^driver: mlx5_core' && return 0
  fi
  return 1
}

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

get_port_from_devlink() {
  local ifc="$1"
  command -v devlink >/dev/null 2>&1 || { echo ""; return 1; }
  local line port
  line=$(devlink port show 2>/dev/null | awk -v IF="$ifc" '$0 ~ "netdev "IF"$" {print $1; exit}')
  [[ -n "$line" ]] || { echo ""; return 1; }
  port="${line##*/}"
  port="${port%:}"
  if [[ "$port" =~ ^[0-9]+$ ]]; then
    echo $(( port - 1 ))
    return 0
  fi
  echo ""
  return 1
}

get_pci_bdf() {
  local ifc="$1"
  local devpath
  devpath=$(readlink -f "/sys/class/net/${ifc}/device" || true)
  [[ -n "$devpath" ]] || { echo "zzzz:zz:zz.z"; return 0; }
  basename "$devpath"
}

# Output format: interface:port:pci_bdf
for ifc in /sys/class/net/*; do
  ifc="${ifc##*/}"
  [[ "$ifc" == "lo" ]] && continue
  if is_mlx5 "$ifc"; then
  port="$(get_port_from_sysfs "$ifc")"
  if [[ -z "$port" ]]; then
    port="$(get_port_from_devlink "$ifc")"
  fi
    if [[ -n "$port" ]]; then
      pci_bdf="$(get_pci_bdf "$ifc")"
      echo "${ifc}:${port}:${pci_bdf}"
    fi
  fi
done
EOS

  # Execute remote discovery with better error handling
  echo "Running interface discovery on remote host..."
  local remote_output
  
  # Try the same SSH approach as connectivity test
  if remote_output=$(ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes "$SSH_USER@$remote_host" 'bash -s' <<< "$remote_script" 2>/dev/null); then
    echo "Remote discovery completed (passwordless) as $SSH_USER"
  elif remote_output=$(ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=no "$SSH_USER@$remote_host" 'bash -s' <<< "$remote_script" 2>&1); then
    echo "Remote discovery completed (with authentication) as $SSH_USER"
  else
    local ssh_error=$?
    echo "ERROR: Remote interface discovery failed"
    echo "SSH error code: $ssh_error"
    echo "Output: $remote_output"
    echo ""
    echo "This usually means either:"
    echo "  1. SSH authentication failed"
    echo "  2. Remote host doesn't have required commands (ip, ethtool, etc.)"
    echo "  3. Permission issues on remote host"
    echo ""
    echo "Try manually: ssh $SSH_USER@$remote_host 'ls /sys/class/net/'"
    return 1
  fi
  
  if [[ -z "$remote_output" ]]; then
    echo "WARNING: No output from remote interface discovery"
    echo "This could mean no Mellanox interfaces found on remote host"
    return 1
  fi
  
  echo "$remote_output"
}

cleanup_temp_ips() {
  echo "Cleaning up temporary IP addresses..."
  
  # Clean up local interfaces
  for ifc in "${LOCAL_IFACES[@]}"; do
    ip -4 addr flush dev "$ifc" 2>/dev/null || true
    ip link set dev "$ifc" down 2>/dev/null || true
  done
  
  # Clean up remote interfaces  
  ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes "$SSH_USER@$REMOTE_HOST" '
    for ifc in '"$(printf "%s " "${REMOTE_IFACES[@]}")"'; do
      [[ -n "$ifc" ]] || continue
      sudo -n ip -4 addr flush dev "$ifc" 2>/dev/null || true  
      sudo -n ip link set dev "$ifc" down 2>/dev/null || true
    done
  ' 2>/dev/null || ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$SSH_USER@$REMOTE_HOST" '
    for ifc in '"$(printf "%s " "${REMOTE_IFACES[@]}")"'; do
      [[ -n "$ifc" ]] || continue
      sudo -n ip -4 addr flush dev "$ifc" 2>/dev/null || true  
      sudo -n ip link set dev "$ifc" down 2>/dev/null || true
    done
  ' 2>/dev/null || true
}

test_actual_connectivity() {
  echo "=== Testing Actual Connectivity ==="
  echo "Using robust one-by-one connectivity testing approach..."
  echo "Each local interface gets unique subnet, test remote interfaces one at a time."
  
  # Assign unique subnets to local interfaces (169.254.10.1/24, 169.254.11.1/24, etc.)
  local -A LOCAL_TEST_IPS=()
  local -A LOCAL_SUBNETS=()
  local subnet_counter=10
  
  echo "Setting up local interfaces with unique subnets..."
  for local_ifc in "${LOCAL_IFACES[@]}"; do
    local subnet="169.254.${subnet_counter}"
    local test_ip="${subnet}.1"
    LOCAL_TEST_IPS["$local_ifc"]="$test_ip"
    LOCAL_SUBNETS["$local_ifc"]="$subnet"
    
    echo "  LOCAL $local_ifc -> $test_ip/24 (subnet $subnet.0/24)"
    ip link set dev "$local_ifc" up
    ip addr add "${test_ip}/24" dev "$local_ifc" 2>/dev/null || {
      echo "WARN: Failed to assign test IP to $local_ifc"
      continue
    }
    ((subnet_counter++))
  done
  
  echo
  echo "Testing connectivity (one remote interface at a time)..."
  
  # Build connectivity matrix (declare globally)
  declare -gA CONNECTIVITY_MATRIX=()  # "local_ifc:remote_ifc" -> "connected|disconnected"
  local connected_pairs=0
  
  # Test each remote interface against each local interface
  for remote_ifc in "${REMOTE_IFACES[@]}"; do
    echo "Testing remote interface: $remote_ifc"
    
    for local_ifc in "${LOCAL_IFACES[@]}"; do
      local local_subnet="${LOCAL_SUBNETS[$local_ifc]}"
      local local_ip="${LOCAL_TEST_IPS[$local_ifc]}"
      local remote_test_ip="${local_subnet}.2"  # Put remote in same subnet as local
      
      echo -n "  $local_ifc ($local_ip) <-> $remote_ifc ($remote_test_ip) ... "
      
      # Assign IP to remote interface in same subnet as current local interface
      ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes "$SSH_USER@$REMOTE_HOST" "
        sudo -n ip addr flush dev $remote_ifc 2>/dev/null || true
        sudo -n ip link set dev $remote_ifc up 2>/dev/null
        sudo -n ip addr add ${remote_test_ip}/24 dev $remote_ifc 2>/dev/null
      " 2>/dev/null || ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$SSH_USER@$REMOTE_HOST" "
        sudo ip addr flush dev $remote_ifc 2>/dev/null || true  
        sudo ip link set dev $remote_ifc up 2>/dev/null
        sudo ip addr add ${remote_test_ip}/24 dev $remote_ifc 2>/dev/null
      " 2>/dev/null
      
      # Wait for interface to come up
      sleep 1
      
      # Test connectivity with ping
      if ping -I "$local_ifc" -c 2 -W 3 "$remote_test_ip" >/dev/null 2>&1; then
        echo "CONNECTED"
        CONNECTIVITY_MATRIX["$local_ifc:$remote_ifc"]="connected"
        ((connected_pairs++))
      else
        echo "no connection"
        CONNECTIVITY_MATRIX["$local_ifc:$remote_ifc"]="disconnected"
      fi
      
      # Clean up remote interface for next test
      ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes "$SSH_USER@$REMOTE_HOST" "
        sudo -n ip addr flush dev $remote_ifc 2>/dev/null || true
      " 2>/dev/null || ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$SSH_USER@$REMOTE_HOST" "
        sudo ip addr flush dev $remote_ifc 2>/dev/null || true
      " 2>/dev/null
    done
    echo
  done
  
  echo "Connectivity test results:"
  echo "  Total connected pairs: $connected_pairs"
  
  # Clean up all temporary IPs
  cleanup_temp_ips
  
  # Analyze connectivity pattern
  analyze_connectivity_pattern
}

analyze_connectivity_pattern() {
  echo
  echo "=== Connectivity Analysis ==="
  
  # Build lists of connected pairs
  local -a CONNECTED_PAIRS=()
  for key in "${!CONNECTIVITY_MATRIX[@]}"; do
    if [[ "${CONNECTIVITY_MATRIX[$key]}" == "connected" ]]; then
      CONNECTED_PAIRS+=("$key")
    fi
  done
  
  if (( ${#CONNECTED_PAIRS[@]} == 0 )); then
    err "No connectivity detected between any interface pairs"
  fi
  
  echo "Connected interface pairs:"
  for pair in "${CONNECTED_PAIRS[@]}"; do
    local local_ifc="${pair%:*}"
    local remote_ifc="${pair#*:}"
    local local_port="${LOCAL_PORT_MAP[$local_ifc]}"
    local remote_port="${REMOTE_PORT_MAP[$remote_ifc]}"
    echo "  $local_ifc (port $local_port) <-> $remote_ifc (port $remote_port)"
  done
  
  # Determine actual topology
  TOPOLOGY="unknown"
  
  # Check for direct topology (port N <-> port N)
  local direct_connections=0
  local cross_connections=0
  local mixed_connections=0
  
  for pair in "${CONNECTED_PAIRS[@]}"; do
    local local_ifc="${pair%:*}"
    local remote_ifc="${pair#*:}"
    local local_port="${LOCAL_PORT_MAP[$local_ifc]}"
    local remote_port="${REMOTE_PORT_MAP[$remote_ifc]}"
    
    if [[ "$local_port" == "$remote_port" ]]; then
      ((direct_connections++))
    elif (( (local_port + remote_port) == 1 )); then  # 0+1=1 or 1+0=1 (cross)
      ((cross_connections++))
    else
      ((mixed_connections++))
    fi
  done
  
  if (( direct_connections > 0 && cross_connections == 0 && mixed_connections == 0 )); then
    TOPOLOGY="direct"
    echo "DETECTED: Direct topology (port-to-port matching)"
  elif (( cross_connections > 0 && direct_connections == 0 && mixed_connections == 0 )); then
    TOPOLOGY="cross"  
    echo "DETECTED: Cross topology (port 0<->port 1)"
  elif (( ${#CONNECTED_PAIRS[@]} == 1 )); then
    TOPOLOGY="single"
    echo "DETECTED: Single connection topology"
  else
    TOPOLOGY="mixed"
    echo "DETECTED: Mixed/partial topology"
    echo "  Direct connections: $direct_connections"
    echo "  Cross connections: $cross_connections" 
    echo "  Other connections: $mixed_connections"
  fi
  
  echo
}

echo "=== Discovering Local Interfaces ==="
# Find all local Mellanox interfaces  
declare -a LOCAL_IFACES=()
declare -A LOCAL_PORT_MAP=()  # iface -> port
declare -A LOCAL_PCI_MAP=()   # iface -> pci_bdf

for ifc in /sys/class/net/*; do
  ifc="${ifc##*/}"
  [[ "$ifc" == "lo" ]] && continue
  if is_mlx5 "$ifc"; then
    port="$(get_port_from_sysfs "$ifc")"
    if [[ -z "$port" ]]; then
      port="$(get_port_from_devlink "$ifc")"
    fi
    if [[ -n "$port" ]]; then
      LOCAL_IFACES+=("$ifc")
      LOCAL_PORT_MAP["$ifc"]="$port"
      LOCAL_PCI_MAP["$ifc"]="$(get_pci_bdf "$ifc")"
      echo "Found: $ifc (port $port, PCI $(get_pci_bdf "$ifc"))"
    else
      echo "WARN: Could not determine port for $ifc; skipping." >&2
    fi
  fi
done

(( ${#LOCAL_IFACES[@]} > 0 )) || err "No local Mellanox (mlx5) Ethernet interfaces found."
echo

echo "=== Discovering Remote Interfaces ==="
echo "Connecting to remote host: $REMOTE_HOST"

# Get remote interface information
REMOTE_DATA=$(discover_remote_interfaces "$REMOTE_HOST")
[[ -n "$REMOTE_DATA" ]] || err "No Mellanox interfaces found on remote host"

declare -a REMOTE_IFACES=()
declare -A REMOTE_PORT_MAP=()  # iface -> port
declare -A REMOTE_PCI_MAP=()   # iface -> pci_bdf

while IFS=':' read -r ifc port pci_bdf; do
  [[ -n "$ifc" && -n "$port" && -n "$pci_bdf" ]] || continue
  REMOTE_IFACES+=("$ifc")
  REMOTE_PORT_MAP["$ifc"]="$port"
  REMOTE_PCI_MAP["$ifc"]="$pci_bdf"
  echo "Found: $ifc (port $port, PCI $pci_bdf)"
done <<< "$REMOTE_DATA"

(( ${#REMOTE_IFACES[@]} > 0 )) || err "No remote Mellanox interfaces found"
echo

# Test actual connectivity instead of making assumptions
echo "======================================="
echo "CONNECTIVITY TESTING PHASE"
echo "======================================="
echo "This phase will:"
echo "  1. Assign unique subnets to each local interface (169.254.10.0/24, 169.254.11.0/24, etc.)"
echo "  2. Test each remote interface one-by-one against all local interfaces"
echo "  3. For each test: put remote interface in same subnet as current local interface"
echo "  4. Use ping to test connectivity between specific interface pairs"
echo "  5. Determine actual physical connection topology from test results"
echo "  6. Clean up all temporary IPs when complete"
echo ""
echo "This robust approach ensures we test specific interface-to-interface connections."
echo ""
echo "Requirements: SSH access to remote host with sudo privileges"
echo ""
read -p "Continue with connectivity testing? (y/N): " -r
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Aborted by user."
    exit 0
fi

# Set up cleanup trap
trap cleanup_temp_ips EXIT INT TERM

# Test actual connectivity  
test_actual_connectivity

# Group interfaces by port for IP planning (after knowing actual topology)
declare -A LOCAL_BY_PORT=()   # port -> "iface1 iface2 ..."
declare -A REMOTE_BY_PORT=()  # port -> "iface1 iface2 ..."

for ifc in "${LOCAL_IFACES[@]}"; do
  port="${LOCAL_PORT_MAP[$ifc]}"
  if [[ -n "${LOCAL_BY_PORT[$port]:-}" ]]; then
    LOCAL_BY_PORT[$port]="${LOCAL_BY_PORT[$port]} $ifc"
  else
    LOCAL_BY_PORT[$port]="$ifc"
  fi
done

for ifc in "${REMOTE_IFACES[@]}"; do
  port="${REMOTE_PORT_MAP[$ifc]}"
  if [[ -n "${REMOTE_BY_PORT[$port]:-}" ]]; then
    REMOTE_BY_PORT[$port]="${REMOTE_BY_PORT[$port]} $ifc"
  else
    REMOTE_BY_PORT[$port]="$ifc"
  fi
done

plan_ip_assignments() {
  echo "=== Planned IP Assignments (Based on Actual Connectivity) ==="
  
  # Check if connectivity matrix exists
  if [[ ${#CONNECTIVITY_MATRIX[@]} -eq 0 ]]; then
    echo "ERROR: No connectivity matrix available. Connectivity testing may have failed."
    return 1
  fi
  
  # Build lists of connected pairs from connectivity matrix  
  local -a CONNECTED_PAIRS=()
  for key in "${!CONNECTIVITY_MATRIX[@]}"; do
    if [[ "${CONNECTIVITY_MATRIX[$key]}" == "connected" ]]; then
      CONNECTED_PAIRS+=("$key")
    fi
  done
  
  if (( ${#CONNECTED_PAIRS[@]} == 0 )); then
    echo "No connected pairs found - cannot plan IP assignments"
    return 1
  fi
  
  # Group connected pairs by network segments
  # Each physically connected network segment gets its own subnet
  local -A NETWORK_SEGMENTS=()  # segment_id -> "local_ifc1:remote_ifc1 local_ifc2:remote_ifc2 ..."
  local segment_counter=0
  
  case "$TOPOLOGY" in
    "direct"|"cross")
      # Group by port relationships for dual-port configurations
      declare -A PORT_SEGMENTS=()
      
      for pair in "${CONNECTED_PAIRS[@]}"; do
        local local_ifc="${pair%:*}"
        local remote_ifc="${pair#*:}"
        local local_port="${LOCAL_PORT_MAP[$local_ifc]}"
        local remote_port="${REMOTE_PORT_MAP[$remote_ifc]}"
        
        # Create segment key based on port relationship
        local segment_key
        if [[ "$TOPOLOGY" == "direct" ]]; then
          segment_key="port_${local_port}_to_${remote_port}"
        else  # cross
          segment_key="cross_${local_port}_to_${remote_port}"
        fi
        
        if [[ -n "${PORT_SEGMENTS[$segment_key]:-}" ]]; then
          PORT_SEGMENTS[$segment_key]+=" $pair"
        else
          PORT_SEGMENTS[$segment_key]="$pair"
        fi
      done
      
      # Convert to network segments
      for seg_key in "${!PORT_SEGMENTS[@]}"; do
        NETWORK_SEGMENTS[$segment_counter]="${PORT_SEGMENTS[$seg_key]}"
        ((segment_counter++))
      done
      ;;
      
    "single"|"mixed")
      # Put all connections in one segment
      NETWORK_SEGMENTS[0]="${CONNECTED_PAIRS[*]}"
      ;;
  esac
  
  # Assign IP subnets to each network segment
subnet_base=10  # Start from 192.168.10.x
  
  echo "Network topology: $TOPOLOGY"
  echo
  
  for segment_id in "${!NETWORK_SEGMENTS[@]}"; do
    local pairs_in_segment="${NETWORK_SEGMENTS[$segment_id]}"
    IFS=' ' read -ra segment_pairs <<< "$pairs_in_segment"
    
    if (( ${#segment_pairs[@]} == 0 )); then
    continue
  fi
  
    subnet_id=$((subnet_base + segment_id))
  subnet="192.168.$subnet_id"
  
    echo "Network Segment $segment_id (Subnet: $subnet.0/24):"
    
    # Collect all interfaces in this segment
    local -a segment_local_ifaces=()
    local -a segment_remote_ifaces=()
    
    for pair in "${segment_pairs[@]}"; do
      local local_ifc="${pair%:*}"
      local remote_ifc="${pair#*:}"
      
      # Add to segment if not already present
      if [[ ! " ${segment_local_ifaces[*]:-} " =~ " $local_ifc " ]]; then
        segment_local_ifaces+=("$local_ifc")
      fi
      if [[ ! " ${segment_remote_ifaces[*]:-} " =~ " $remote_ifc " ]]; then
        segment_remote_ifaces+=("$remote_ifc")
      fi
    done
    
    # Assign IPs within segment
  host_ip=1
    
    # Local interfaces first
    for ifc in "${segment_local_ifaces[@]}"; do
      local port="${LOCAL_PORT_MAP[$ifc]}"
      echo "  LOCAL  $ifc (port $port) -> $subnet.$host_ip/24"
      ((host_ip++))
    done
    
    # Remote interfaces
    for ifc in "${segment_remote_ifaces[@]}"; do
      local port="${REMOTE_PORT_MAP[$ifc]}"
      echo "  REMOTE $ifc (port $port) -> $subnet.$host_ip/24"  
    ((host_ip++))
  done
    
    # Show connectivity within this segment
    echo "  Connected pairs in this segment:"
    for pair in "${segment_pairs[@]}"; do
      local local_ifc="${pair%:*}"
      local remote_ifc="${pair#*:}"
      echo "    $local_ifc <-> $remote_ifc"
  done
  echo
done
}

# Plan IP assignments based on actual connectivity
plan_ip_assignments

echo "======================================="
echo
echo "NOTE: This is a preview of planned IP assignments based on ACTUAL connectivity testing."
echo "      No actual network configuration has been performed."
echo "      IP assignments are based on physically tested connections between interfaces."
echo "      Topology detected through connectivity testing: $TOPOLOGY"
echo "      Connected interface pairs are grouped in appropriate subnets."
echo "      Make sure SSH access to '$REMOTE_HOST' works before applying configuration."
