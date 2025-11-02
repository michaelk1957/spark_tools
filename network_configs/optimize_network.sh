#!/usr/bin/env bash
#
# Network optimization script for high-speed Mellanox CX7 testing
# Run with sudo before iperf testing
#

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: This script requires root privileges"
    echo "Run with: sudo $0"
    exit 1
fi

echo "🚀 Optimizing network stack for high-speed testing..."

# TCP Buffer Sizes (critical for 200 GbE)
echo "📦 Setting TCP buffer sizes for high-speed networks..."
sysctl -w net.core.rmem_max=134217728          # 128MB receive buffer
sysctl -w net.core.wmem_max=134217728          # 128MB send buffer
sysctl -w net.core.rmem_default=87380          # Default receive buffer
sysctl -w net.core.wmem_default=65536          # Default send buffer
sysctl -w net.ipv4.tcp_rmem="4096 87380 134217728"  # TCP receive buffer min/default/max
sysctl -w net.ipv4.tcp_wmem="4096 65536 134217728"  # TCP send buffer min/default/max

# TCP Congestion Control
echo "🌐 Optimizing TCP congestion control..."
sysctl -w net.ipv4.tcp_congestion_control=bbr   # Use BBR (better for high-speed)
sysctl -w net.core.default_qdisc=fq             # Fair queuing for BBR

# TCP Window Scaling and Timestamps
echo "📏 Enabling TCP window scaling and optimizations..."
sysctl -w net.ipv4.tcp_window_scaling=1         # Enable window scaling
sysctl -w net.ipv4.tcp_timestamps=1             # Enable timestamps
sysctl -w net.ipv4.tcp_sack=1                   # Enable selective ACK

# Network Interface Queue Settings
echo "⚡ Optimizing network queues..."
sysctl -w net.core.netdev_max_backlog=30000     # Increase queue size
sysctl -w net.core.netdev_budget=600            # Process more packets per NAPI cycle

# TCP Memory and Connection Limits
echo "🧠 Optimizing TCP memory management..."
sysctl -w net.ipv4.tcp_mem="7864320 10485760 15728640"  # TCP memory thresholds
sysctl -w net.ipv4.tcp_slow_start_after_idle=0  # Disable slow start after idle

# Interrupt Coalescing (reduce interrupt rate)
echo "🔧 Optimizing interrupt handling..."
for iface in enp1s0f0np0 enp1s0f1np1 enP2p1s0f0np0 enP2p1s0f1np1; do
    if [[ -e "/sys/class/net/$iface" ]]; then
        echo "  Optimizing $iface..."
        # Increase interrupt coalescing to reduce CPU overhead
        ethtool -C "$iface" rx-usecs 50 rx-frames 32 tx-usecs 50 tx-frames 32 2>/dev/null || echo "    ethtool settings not supported"
        # Increase ring buffer sizes
        ethtool -G "$iface" rx 4096 tx 4096 2>/dev/null || echo "    Ring buffer settings not supported"
    fi
done

echo "✅ Network optimization complete!"
echo ""
echo "🔄 Recommended test sequence:"
echo "1. Kill existing iperf servers: pkill iperf3"
echo "2. Start optimized servers: ./iperf_server.sh --cores 8"
echo "3. Run optimized client: ./iperf_client.sh --cores 8"
echo ""
echo "💡 If performance is still limited, consider bonding interfaces"
