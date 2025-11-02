#!/usr/bin/env bash
#
# Test if bonding is actually distributing traffic across both interfaces
#

echo "=== Testing Bond Traffic Distribution ==="

# Get baseline stats
echo "Baseline interface stats:"
echo "enp1s0f0np0 (PCI root 1):"
ip -s link show enp1s0f0np0 | grep "RX\|TX"

echo "enP2p1s0f0np0 (PCI root 2):"  
ip -s link show enP2p1s0f0np0 | grep "RX\|TX"

echo ""
echo "Bond status:"
cat /proc/net/bonding/cx7port0

echo ""
echo "Starting 30-second test with many streams..."

# Run high-stream test
timeout 35 taskset -c 8-19 iperf3 -c 192.168.100.10 -B 192.168.100.11 \
    -P 16 -t 30 -i 5 > /tmp/bond_test.log 2>&1 &

sleep 35

echo ""
echo "Final interface stats:"
echo "enp1s0f0np0 (PCI root 1):"
ip -s link show enp1s0f0np0 | grep "RX\|TX"

echo "enP2p1s0f0np0 (PCI root 2):"
ip -s link show enP2p1s0f0np0 | grep "RX\|TX"

echo ""
echo "Test results:"
cat /tmp/bond_test.log | tail -10
