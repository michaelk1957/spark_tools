#!/usr/bin/env bash
#
# Test server bonding by running iperf FROM server TO client
# Run this on SERVER (mk-spark1)
#

echo "=== Server Bond Traffic Test ==="
echo "Testing SERVER bonding by connecting TO client"

# Function to get interface byte counts
get_stats() {
    local iface="$1"
    local rx_bytes=$(cat /sys/class/net/$iface/statistics/rx_bytes)
    local tx_bytes=$(cat /sys/class/net/$iface/statistics/tx_bytes)
    echo "$iface: RX=$rx_bytes TX=$tx_bytes"
}

echo "Server hash policy:"
cat /sys/class/net/cx7port0/bonding/xmit_hash_policy

echo ""
echo "=== BEFORE TEST ==="
get_stats enp1s0f0np0
get_stats enP2p1s0f0np0

# Store baseline
rx1_before=$(cat /sys/class/net/enp1s0f0np0/statistics/rx_bytes)
tx1_before=$(cat /sys/class/net/enp1s0f0np0/statistics/tx_bytes)
rx2_before=$(cat /sys/class/net/enP2p1s0f0np0/statistics/rx_bytes)
tx2_before=$(cat /sys/class/net/enP2p1s0f0np0/statistics/tx_bytes)

echo ""
echo "Running server->client test (20 seconds)..."

# Test FROM server TO client (reverse direction)
taskset -c 8-15 iperf3 -c 192.168.100.11 -B 192.168.100.10 \
    -P 8 -t 20 --bidir > /tmp/server_bond_test.log 2>&1

echo ""
echo "=== AFTER TEST ==="
get_stats enp1s0f0np0
get_stats enP2p1s0f0np0

# Calculate deltas
rx1_after=$(cat /sys/class/net/enp1s0f0np0/statistics/rx_bytes)
tx1_after=$(cat /sys/class/net/enp1s0f0np0/statistics/tx_bytes)
rx2_after=$(cat /sys/class/net/enP2p1s0f0np0/statistics/rx_bytes)
tx2_after=$(cat /sys/class/net/enP2p1s0f0np0/statistics/tx_bytes)

rx1_delta=$((rx1_after - rx1_before))
tx1_delta=$((tx1_after - tx1_before))
rx2_delta=$((rx2_after - rx2_before))
tx2_delta=$((tx2_after - tx2_before))

echo ""
echo "=== SERVER TRAFFIC DISTRIBUTION ==="
echo "enp1s0f0np0 (PCI root 1): RX=${rx1_delta} bytes, TX=${tx1_delta} bytes"
echo "enP2p1s0f0np0 (PCI root 2): RX=${rx2_delta} bytes, TX=${tx2_delta} bytes"

# Calculate percentages
total_rx=$((rx1_delta + rx2_delta))
total_tx=$((tx1_delta + tx2_delta))

if [[ $total_rx -gt 0 ]]; then
    rx1_pct=$((rx1_delta * 100 / total_rx))
    rx2_pct=$((rx2_delta * 100 / total_rx))
    echo "SERVER RX Distribution: enp1s0f0np0=${rx1_pct}%, enP2p1s0f0np0=${rx2_pct}%"
fi

if [[ $total_tx -gt 0 ]]; then
    tx1_pct=$((tx1_delta * 100 / total_tx))
    tx2_pct=$((tx2_delta * 100 / total_tx))
    echo "SERVER TX Distribution: enp1s0f0np0=${tx1_pct}%, enP2p1s0f0np0=${tx2_pct}%"
fi

echo ""
echo "=== PERFORMANCE SUMMARY ==="
tail -5 /tmp/server_bond_test.log
