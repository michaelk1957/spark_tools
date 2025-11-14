#!/bin/bash
# Setup script for RDMA/InfiniBand on both Spark computers

echo "========================================"
echo "RDMA/InfiniBand Setup Script"
echo "========================================"

# Check if running as root
if [ "$EUID" -ne 0 ]; then 
    echo "Please run as root (sudo $0)"
    exit 1
fi

echo ""
echo "Step 1: Installing RDMA packages..."
apt-get update
apt-get install -y \
    rdma-core \
    libibverbs1 \
    ibverbs-utils \
    librdmacm1 \
    libibumad3 \
    ibverbs-providers \
    perftest \
    infiniband-diags \
    opensm

echo ""
echo "Step 2: Loading RDMA kernel modules..."
modprobe rdma_cm
modprobe ib_uverbs
modprobe rdma_ucm
modprobe ib_core
modprobe ib_umad

# Make modules load on boot
cat > /etc/modules-load.d/rdma.conf <<EOF
rdma_cm
ib_uverbs
rdma_ucm
ib_core
ib_umad
EOF

echo ""
echo "Step 3: Optimizing network settings for 100Gbit..."
cat >> /etc/sysctl.conf <<EOF

# RDMA/100Gbit Ethernet Optimizations
net.core.rmem_max = 268435456
net.core.wmem_max = 268435456
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
net.core.netdev_max_backlog = 250000
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_mtu_probing = 1
EOF

sysctl -p

echo ""
echo "Step 4: Configuring memory locking limits..."
cat >> /etc/security/limits.conf <<EOF

# Allow unlimited memory locking for RDMA
* soft memlock unlimited
* hard memlock unlimited
EOF

echo ""
echo "Step 5: Checking RDMA devices..."
echo ""
ibv_devices
echo ""

if [ $? -eq 0 ]; then
    echo "✓ RDMA devices found!"
    ibstat
else
    echo "⚠ Warning: No RDMA devices found. Check your hardware."
fi

echo ""
echo "========================================"
echo "Setup complete!"
echo "========================================"
echo ""
echo "Next steps:"
echo "1. Run this script on both Spark computers"
echo "2. Reboot both machines: sudo reboot"
echo "3. After reboot, verify with: ibv_devices"
echo "4. Test connectivity with test_rdma.sh"
echo ""

