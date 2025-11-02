#!/usr/bin/env bash
# Mellanox-only reachability matrix (LOCAL mlx5 -> REMOTE mlx5)
# Rows:  local iface/ip
# Cols:  remote iface (header row 1) & remote ip (header row 2)
# Cells: centered OK/X from 'ping -I <local_iface> <remote_ip>'
#
# Usage:
#   ./mlx_remote_reach.sh [OPTIONS] <remote_host>
#
# Options:
#   -h, --help        Show this help and exit
#
# Env:
#   COUNT=1           ICMP echo count per probe
#   TIMEOUT=1         Per-ping timeout seconds
#   SSH_OPTS          Extra ssh options (defaults to key-only, batch mode)

# ---- config (no set -e/-u to avoid mid-row exits) ----
COUNT="${COUNT:-1}"
TIMEOUT="${TIMEOUT:-1}"
SSH_OPTS_DEFAULT='-o BatchMode=yes -o PreferredAuthentications=publickey -o PasswordAuthentication=no -o StrictHostKeyChecking=accept-new -T'
SSH_OPTS="${SSH_OPTS:-$SSH_OPTS_DEFAULT}"

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing '$1'"; exit 1; }; }
need ip; need awk; need grep; need ping; need ssh
command -v ethtool >/dev/null 2>&1 || true

show_help() {
  cat <<'EOF'
Mellanox-only reachability matrix (LOCAL mlx5 -> REMOTE mlx5)

Usage:
  ./mlx_remote_reach.sh [OPTIONS] <remote_host>

Options:
  -h, --help        Show this help and exit

Environment:
  COUNT             ICMP echo count per probe (default: 1)
  TIMEOUT           Per-ping timeout seconds   (default: 1)
  SSH_OPTS          Extra ssh options. Default enforces key-only, batch mode:
                    -o BatchMode=yes -o PreferredAuthentications=publickey -o PasswordAuthentication=no -o StrictHostKeyChecking=accept-new -T
EOF
}

# ---- args ----
if (( $# == 0 )); then
  echo "Usage: $0 [OPTIONS] <remote_host>"
  echo "Try '$0 --help' for more information."
  exit 2
fi
case "$1" in
  -h|--help) show_help; exit 0;;
esac
REMOTE="$1"

# ---- helpers ----
is_mlx5() {
  local ifc="$1"
  [[ -e "/sys/class/net/${ifc}/device/driver/module/drivers/pci:mlx5_core" ]] && return 0
  if command -v ethtool >/dev/null 2>&1; then
    ethtool -i "$ifc" 2>/dev/null | grep -q '^driver: mlx5_core' && return 0
  fi
  return 1
}

valid_ipv4() {
  local ip="$1" IFS=.
  read -r a b c d <<<"$ip" || return 1
  for o in "$a" "$b" "$c" "$d"; do
    [[ "$o" =~ ^[0-9]+$ ]] || return 1
    (( o>=0 && o<=255 ))   || return 1
  done
  return 0
}

repeat_dashes() { printf '%*s' "$1" '' | tr ' ' '-'; }

center_in_width() {  # center_in_width <width> <text>
  local w="$1" t="$2" len=${#2}
  (( w<=len )) && { printf "%s" "$t"; return; }
  local left=$(( (w - len) / 2 ))
  local right=$(( w - len - left ))
  printf "%*s%s%*s" "$left" "" "$t" "$right" ""
}

# ---- LOCAL Mellanox IPv4s ----
mapfile -t RAW_LOCAL < <(ip -4 -o addr show scope global | awk '{print $2" "$4}')
L_IFACES=(); L_IPS=()
for L in "${RAW_LOCAL[@]}"; do
  [[ -n "$L" ]] || continue
  IF="${L%% *}"; CIDR="${L#* }"; IP="${CIDR%/*}"
  is_mlx5 "$IF" || continue
  valid_ipv4 "$IP" || continue
  L_IFACES+=("$IF"); L_IPS+=("$IP")
done
(( ${#L_IPS[@]} )) || { echo "No LOCAL IPv4 addresses on Mellanox (mlx5) interfaces."; exit 1; }

# ---- REMOTE Mellanox IPv4s ----
read -r -d '' REMOTE_SCRIPT <<'EOS'
#!/usr/bin/env bash
has_ethtool=0; command -v ethtool >/dev/null 2>&1 && has_ethtool=1
for IF in $(ls -1 /sys/class/net); do
  [[ "$IF" == "lo" ]] && continue
  if [[ -e "/sys/class/net/${IF}/device/driver/module/drivers/pci:mlx5_core" ]]; then
    :
  elif (( has_ethtool )) && ethtool -i "$IF" 2>/dev/null | grep -q '^driver: mlx5_core'; then
    :
  else
    continue
  fi
  ip -4 -o addr show dev "$IF" scope global | awk '{print $2" "$4}' | while read -r IFX CIDR; do
    IP="${CIDR%/*}"
    echo "$IFX $IP"
  done
done
EOS

set +e
REMOTE_OUT=$(ssh $SSH_OPTS "$REMOTE" "bash -s" <<<"$REMOTE_SCRIPT")
ssh_rc=$?
set +o errexit 2>/dev/null || true
if (( ssh_rc != 0 )); then
  echo "ERROR: SSH to '$REMOTE' failed (rc=$ssh_rc)."
  echo "Tip: ensure key auth works: ssh $SSH_OPTS \"$REMOTE\" 'echo OK'"
  exit 1
fi

R_IFACES=(); R_IPS=()
while IFS= read -r line; do
  [[ -z "$line" ]] && continue
  r_if="${line%% *}"; r_ip="${line#* }"
  valid_ipv4 "$r_ip" || continue
  R_IFACES+=("$r_if"); R_IPS+=("$r_ip")
done <<< "$REMOTE_OUT"
(( ${#R_IPS[@]} )) || { echo "No REMOTE IPv4 addresses on Mellanox (mlx5) interfaces."; exit 1; }

# ---- layout widths ----
LEFT_HDR="LOCAL(IFACE/IP)"
left_w=${#LEFT_HDR}
for i in "${!L_IPS[@]}"; do
  lbl="${L_IFACES[$i]}/${L_IPS[$i]}"
  (( ${#lbl} > left_w )) && left_w=${#lbl}
done

# per-column width = max(len(remote iface), len(remote ip), 3)
COL_W=()
for j in "${!R_IPS[@]}"; do
  wi=${#R_IFACES[$j]}
  wp=${#R_IPS[$j]}
  w=$(( wi>wp ? wi : wp ))
  (( w<3 )) && w=3
  COL_W+=("$w")
done

# ---- 2-row header ----
# Row 1: "REMOTE(IFACE)" + remote interface names
hdr1="REMOTE(IFACE)"
(( ${#hdr1} > left_w )) && left_w=${#hdr1}
printf "%-*s" "$left_w" "$hdr1"
for j in "${!R_IFACES[@]}"; do
  printf " | %-*s" "${COL_W[$j]}" "${R_IFACES[$j]}"
done
printf "\n"

# Row 2: "REMOTE(IP)" + remote IPs
hdr2="REMOTE(IP)"
printf "%-*s" "$left_w" "$hdr2"
for j in "${!R_IPS[@]}"; do
  printf " | %-*s" "${COL_W[$j]}" "${R_IPS[$j]}"
done
printf "\n"

# Separator
printf "%s" "$(repeat_dashes "$left_w")"
for j in "${!COL_W[@]}"; do
  printf " | %s" "$(repeat_dashes "${COL_W[$j]}")"
done
printf "\n"

# ---- probe helper ----
probe_cell() {  # <local_iface> <remote_ip> <width>
  local ifc="$1" dst="$2" width="$3" rc=0 mark
  ping -c "$COUNT" -W "$TIMEOUT" -I "$ifc" "$dst" >/dev/null 2>&1 || rc=$?
  mark=$([[ $rc -eq 0 ]] && echo "OK" || echo "X")
  center_in_width "$width" "$mark"
  return "$rc"
}

# ---- matrix ----
fails=0; total=0
for i in "${!L_IPS[@]}"; do
  row="${L_IFACES[$i]}/${L_IPS[$i]}"
  printf "%-*s" "$left_w" "$row"
  for j in "${!R_IPS[@]}"; do
    printf " | "
    probe_cell "${L_IFACES[$i]}" "${R_IPS[$j]}" "${COL_W[$j]}"; rc=$?
    total=$((total+1))
    (( rc != 0 )) && fails=$((fails+1))
  done
  printf "\n"
done

echo
if (( fails==0 )); then
  echo "All ${total} probes succeeded."
else
  echo "${fails} failure(s) out of ${total} probes."
fi

exit "$fails"

