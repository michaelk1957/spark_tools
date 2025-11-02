#!/usr/bin/env bash
#
# Test individual interface connectivity
# Run this to verify both physical interfaces are connected
#

echo "=== Testing Individual Interface Connectivity ==="

# Temporarily break the bond to test individual interfaces
echo "Temporarily removing bond to test individual interfaces..."
sudo ip link set cx7port0 down

# Remove slaves from bond
sudo bash -c 'echo "-enp1s0f0np0" > /sys/class/net/cx7port0/bonding/slaves'
sudo bash -c 'echo "-enP2p1s0f0np0" > /sys/class/net/cx7port0/bonding/slaves'

echo "Testing Interface 1 (enp1s0f0np0)..."
sudo ip addr add 192.168.100.11/24 dev enp1s0f0np0
sudo ip link set enp1s0f0np0 up
sleep 2

# Test connectivity
if ping -c 3 -W 2 192.168.100.10 >/dev/null 2>&1; then
    echo "✅ Interface 1 (enp1s0f0np0): CONNECTED"
    interface1_ok=true
else
    echo "❌ Interface 1 (enp1s0f0np0): NO CONNECTIVITY"
    interface1_ok=false
fi

# Clean up interface 1
sudo ip addr flush dev enp1s0f0np0
sudo ip link set enp1s0f0np0 down

echo ""
echo "Testing Interface 2 (enP2p1s0f0np0)..."
sudo ip addr add 192.168.100.11/24 dev enP2p1s0f0np0  
sudo ip link set enP2p1s0f0np0 up
sleep 2

# Test connectivity
if ping -c 3 -W 2 192.168.100.10 >/dev/null 2>&1; then
    echo "✅ Interface 2 (enP2p1s0f0np0): CONNECTED"
    interface2_ok=true
else
    echo "❌ Interface 2 (enP2p1s0f0np0): NO CONNECTIVITY"
    interface2_ok=false
fi

# Clean up interface 2
sudo ip addr flush dev enP2p1s0f0np0
sudo ip link set enP2p1s0f0np0 down

echo ""
echo "=== CONNECTIVITY SUMMARY ==="
if [[ "$interface1_ok" == true && "$interface2_ok" == true ]]; then
    echo "✅ Both interfaces have connectivity - bonding should work"
elif [[ "$interface1_ok" == true ]]; then
    echo "❌ Only Interface 1 connected - check Interface 2 cabling"
elif [[ "$interface2_ok" == true ]]; then
    echo "❌ Only Interface 2 connected - check Interface 1 cabling"  
else
    echo "❌ No interfaces connected - check all cabling"
fi

echo ""
echo "Restoring bond configuration..."
# Restore bond
sudo bash -c 'echo "+enp1s0f0np0" > /sys/class/net/cx7port0/bonding/slaves'
sudo bash -c 'echo "+enP2p1s0f0np0" > /sys/class/net/cx7port0/bonding/slaves'
sudo ip addr add 192.168.100.11/24 dev cx7port0
sudo ip link set cx7port0 up

echo "Bond restored. Check with: cat /proc/net/bonding/cx7port0"
