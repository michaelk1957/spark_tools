#!/usr/bin/env bash
set -euo pipefail

# -------- helpers --------
bold()  { printf "\033[1m%s\033[0m\n" "$*"; }
ok()    { printf "[OK] %s\n" "$*"; }
warn()  { printf "[WARN] %s\n" "$*"; }
err()   { printf "[FAIL] %s\n" "$*"; }

have() { command -v "$1" >/dev/null 2>&1; }

need_tools=(ip ethtool)
for t in "${need_tools[@]}"; do
  if ! have "$t"; then
    err "Missing required tool: $t"
    exit 2
  fi
done

# Return 0 if iface is Mellanox/NVIDIA mlx5 (covers ConnectX family including CX-7)
is_mlx5_iface() {
  local ifc=$1
  [[ -e /sys/class/net/$ifc/device/vendor ]] || return 1
  [[ "$(cat /sys/class/net/$ifc/device/vendor 2>/dev/null)" = "0x15b3" ]] || return 1
  local drv
  drv=$(basename "$(readlink -f /sys/class/net/$ifc/device/driver 2>/dev/null)" 2>/dev/null || true)
  [[ "$drv" = "mlx5_core" ]]
}

# Derive a "port key" to group the two PFs of the same physical port
# Priority: phys_port_name (p0/p1) -> name pattern fXnpY -> fall back to PCI + func
port_key() {
  local ifc=$1
  local p="/sys/class/net/$ifc/phys_port_name"
  if [[ -r "$p" ]]; then
    local v; v=$(cat "$p" 2>/dev/null)
    [[ -n "$v" ]] && { echo "$v"; return; }
  fi
  if [[ "$ifc" =~ f([0-9]+)np([0-9]+) ]]; then
    echo "f${BASH_REMATCH[1]}np${BASH_REMATCH[2]}"
    return
  fi
  # Fallback: PCI BDF + phys_port_id if present
  local bdf=$(basename "$(readlink -f /sys/class/net/$ifc/device)" 2>/dev/null || true)
  local pid=""
  [[ -r /sys/class/net/$ifc/phys_port_id ]] && pid=$(cat /sys/class/net/$ifc/phys_port_id 2>/dev/null || true)
  echo "${bdf}:${pid}"
}

# Return all IPv4 CIDRs on an interface (space-separated: 192.168.1.10/24 ...)
ipv4_cidrs() {
  ip -4 -o addr show dev "$1" | awk '{print $4}'
}

# Extract /24 network (first 3 octets) from CIDR, only if prefix is /24
net24_of() {
  local cidr=$1
  local ip=${cidr%/*}
  local pfx=${cidr#*/}
  [[ "$pfx" = "24" ]] || { echo ""; return; }
  IFS=. read -r a b c d <<<"$ip"
  echo "${a}.${b}.${c}.0/24"
}

# Is interface a bond?
is_bond() {
  [[ -d "/proc/net/bonding/$1" ]]
}

# Get bond slaves
bond_slaves() {
  awk '/Slave Interface:/ {print $3}' "/proc/net/bonding/$1" 2>/dev/null
}

# If iface is enslaved, return master (bond name), else empty
master_of() {
  local m
  m=$(basename "$(readlink -f /sys/class/net/$1/master 2>/dev/null)" 2>/dev/null || true)
  [[ "$m" = "$1" || -z "$m" ]] && echo "" || echo "$m"
}

# -------- collect ConnectX-7 (mlx5) interfaces --------
mlx_ifaces=()
for i in $(ls /sys/class/net); do
  [[ "$i" = "lo" ]] && continue
  if is_mlx5_iface "$i"; then
    mlx_ifaces+=("$i")
  fi
done

bold "ConnectX-7/MLX5 interfaces found: ${#mlx_ifaces[@]}"
((${#mlx_ifaces[@]}==0)) && { warn "No mlx5 (Mellanox/NVIDIA) interfaces detected."; exit 0; }

# Group by port
declare -A port_to_ifaces
declare -A iface_to_port
for ifc in "${mlx_ifaces[@]}"; do
  key=$(port_key "$ifc")
  port_to_ifaces["$key"]+="${port_to_ifaces[$key]:+ }$ifc"
  iface_to_port["$ifc"]="$key"
done

echo
bold "Per-interface IPv4 assignment and /24 mask check"
fail=0
declare -A iface_ipv4s
declare -A iface_has_non24

for ifc in "${mlx_ifaces[@]}"; do
  cidrs=($(ipv4_cidrs "$ifc"))
  iface_ipv4s["$ifc"]="${cidrs[*]:-}"
  if [[ ${#cidrs[@]} -eq 0 ]]; then
    ok "$ifc: No IPv4 assigned"
  else
    echo "$ifc: IPv4 -> ${cidrs[*]}"
    # Check masks are /24
    bad=0
    for c in "${cidrs[@]}"; do
      pfx=${c#*/}
      if [[ "$pfx" != "24" ]]; then
        err "  mask check: $c is not /24 (255.255.255.0)"
        bad=1; fail=1
      fi
    done
    if [[ $bad -eq 0 ]]; then
      ok "  mask check: all assigned IPv4 are /24"
    else
      iface_has_non24["$ifc"]=1
    fi
  fi
done

echo
bold "Bonding topology (bonds and slaves)"
bonds=()
for b in $(ls /proc/net/bonding 2>/dev/null || true); do
  bonds+=("$b")
done

if ((${#bonds[@]}==0)); then
  warn "No Linux bonding devices found."
else
  for b in "${bonds[@]}"; do
    sls=($(bond_slaves "$b"))
    echo "$b: slaves -> ${sls[*]:-(none)}"
  done
fi

echo
bold "Per-port validation"
# For each port: determine its two PFs (if present), whether they are bonded together,
# and pick the logical interface to evaluate IP/subnet:
#  - If bonded: use the bond (must have both PFs as slaves; slaves must have no IP)
#  - Else: expect at most ONE PF to carry IP; slaves must not both have IP

declare -A port_logic_dev        # port -> logical dev (bond or chosen PF)
declare -A port_logic_cidrs      # port -> cidrs on logical dev
declare -A port_subnet24         # port -> /24 network (first 3 octets)
declare -A port_bond             # port -> bond name (if bonded)
declare -A port_pf_list          # port -> list of PFs

for port in "${!port_to_ifaces[@]}"; do
  pfs=(${port_to_ifaces[$port]})
  port_pf_list["$port"]="${pfs[*]}"
  # Check bonding: if both PFs enslaved to the same bond, use that bond
  m1=$(master_of "${pfs[0]}")
  m2=""
  [[ ${#pfs[@]} -ge 2 ]] && m2=$(master_of "${pfs[1]}")
  logical=""
  used_bond=""

  if [[ -n "$m1" && "$m1" = "$m2" && -n "$m1" ]]; then
    logical="$m1"
    used_bond="$m1"
    port_bond["$port"]="$m1"
    ok "Port ${port}: PFs ${pfs[*]} bonded under ${m1}"
    # Check slaves have no IP
    for s in "${pfs[@]}"; do
      if [[ -n "${iface_ipv4s[$s]:-}" ]]; then
        err "  Slave $s has IPv4 assigned: ${iface_ipv4s[$s]}"
        fail=1
      else
        ok "  Slave $s has no IPv4 (good)"
      fi
    done
    # Check bond has IPs and they are /24 (already checked above in per-interface loop)
    if is_bond "$logical"; then
      bcidrs=($(ipv4_cidrs "$logical"))
      if [[ ${#bcidrs[@]} -eq 0 ]]; then
        warn "  Bond $logical has no IPv4 (if desired, assign here)"
      else
        ok "  Bond $logical IPv4: ${bcidrs[*]}"
      fi
      port_logic_cidrs["$port"]="${bcidrs[*]}"
      port_logic_dev["$port"]="$logical"
      # Derive /24 subnet (if /24)
      for c in "${bcidrs[@]}"; do
        n=$(net24_of "$c")
        if [[ -n "$n" ]]; then port_subnet24["$port"]="$n"; break; fi
      done
    fi
  else
    # Not bonded: choose a PF that has IPv4 (ensure only one PF per port has IPv4)
    with_ip=()
    for s in "${pfs[@]}"; do
      [[ -n "${iface_ipv4s[$s]:-}" ]] && with_ip+=("$s")
    done
    if [[ ${#with_ip[@]} -gt 1 ]]; then
      err "Port ${port}: multiple PFs carry IPv4 (${with_ip[*]}). Use ONE PF or bond."
      fail=1
      logical="${with_ip[0]}"
    elif [[ ${#with_ip[@]} -eq 1 ]]; then
      logical="${with_ip[0]}"
      ok "Port ${port}: using PF $logical as logical device"
    else
      warn "Port ${port}: no IPv4 on any PF"
      logical=""
    fi
    if [[ -n "$logical" ]]; then
      cidrs=($(ipv4_cidrs "$logical"))
      port_logic_cidrs["$port"]="${cidrs[*]}"
      port_logic_dev["$port"]="$logical"
      for c in "${cidrs[@]}"; do
        n=$(net24_of "$c")
        if [[ -n "$n" ]]; then port_subnet24["$port"]="$n"; break; fi
      done
    fi
  fi
done

echo
bold "Cross-port subnet check (/24 required)"
# Collect up to two ports’ /24 networks and ensure they differ
ports=("${!port_to_ifaces[@]}")
if ((${#ports[@]}>=2)); then
  # pick two deterministic ports (sort by name)
  IFS=$'\n' ports_sorted=($(printf "%s\n" "${ports[@]}" | sort))
  pA=${ports_sorted[0]}
  pB=${ports_sorted[1]}
  nA=${port_subnet24[$pA]:-}
  nB=${port_subnet24[$pB]:-}
  devA=${port_logic_dev[$pA]:-${port_pf_list[$pA]}}
  devB=${port_logic_dev[$pB]:-${port_pf_list[$pB]}}
  echo "Port $pA (dev: $devA) subnet: ${nA:-<none or not /24>}"
  echo "Port $pB (dev: $devB) subnet: ${nB:-<none or not /24>}"

  if [[ -z "$nA" || -z "$nB" ]]; then
    warn "One or both ports lack a /24 IPv4; cannot enforce 'different /24' rule."
  elif [[ "$nA" = "$nB" ]]; then
    err "Ports $pA and $pB are in the SAME /24 ($nA). They must be different."
    fail=1
  else
    ok "Ports $pA and $pB are on different /24 subnets."
  fi
else
  warn "Only one ConnectX port group detected; skipping cross-port check."
fi

echo
bold "Summary"
if ((fail==0)); then
  ok "Validation passed."
else
  err "Validation failed. See messages above."
fi

exit $fail

