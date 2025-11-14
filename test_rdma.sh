#!/bin/bash
# Test RDMA connectivity between two Spark computers

echo "========================================"
echo "RDMA Connectivity Test"
echo "========================================"

# Parse arguments
MODE=""
REMOTE_IP=""

show_help() {
    cat << EOF
Usage: $0 [server|client] [REMOTE_IP]

Test RDMA connectivity between two Spark computers.

Modes:
    server              Run as server (on Computer 1)
    client REMOTE_IP    Run as client, connect to server (on Computer 2)

Example:
    # On Computer 1 (Master):
    $0 server

    # On Computer 2 (Worker):
    $0 client 192.168.1.10

EOF
    exit 0
}

if [ "$1" == "--help" ] || [ "$1" == "-h" ]; then
    show_help
fi

MODE=$1
REMOTE_IP=$2

if [ -z "$MODE" ]; then
    echo "Error: Mode not specified"
    show_help
fi

echo ""
echo "Step 1: Checking RDMA devices..."
ibv_devices
if [ $? -ne 0 ]; then
    echo "Error: No RDMA devices found. Run setup_rdma.sh first."
    exit 1
fi

echo ""
echo "Step 2: Checking RDMA device status..."
ibstat
if [ $? -ne 0 ]; then
    echo "Error: Cannot query RDMA device status."
    exit 1
fi

echo ""
echo "Step 3: Checking network interface mapping..."
ibdev2netdev
if [ $? -ne 0 ]; then
    echo "Warning: Cannot map RDMA devices to network interfaces."
fi

echo ""
echo "========================================"

if [ "$MODE" == "server" ]; then
    echo "Running RDMA WRITE Bandwidth Test (Server Mode)"
    echo "========================================"
    echo ""
    echo "Waiting for client to connect..."
    echo "On the other Spark computer, run:"
    echo "  $0 client $(hostname -I | awk '{print $1}')"
    echo ""
    
    # Run bandwidth test
    ib_write_bw -d mlx5_0 -F --report_gbits
    
elif [ "$MODE" == "client" ]; then
    if [ -z "$REMOTE_IP" ]; then
        echo "Error: Remote IP not specified for client mode"
        show_help
    fi
    
    echo "Running RDMA WRITE Bandwidth Test (Client Mode)"
    echo "========================================"
    echo "Connecting to server at: $REMOTE_IP"
    echo ""
    
    sleep 2  # Give server time to start
    
    # Run bandwidth test
    ib_write_bw -d mlx5_0 -F --report_gbits "$REMOTE_IP"
    
    echo ""
    echo "========================================"
    echo "Test completed!"
    echo ""
    echo "Expected results for 100Gbit Ethernet:"
    echo "  - Bandwidth: ~90-100 Gbits/sec"
    echo "  - Latency: <5 microseconds"
    echo ""
    echo "If results are significantly lower:"
    echo "  1. Check your network cables"
    echo "  2. Verify MTU settings: ip link show"
    echo "  3. Check for network errors: ethtool -S <interface>"
    echo ""
else
    echo "Error: Invalid mode '$MODE'"
    show_help
fi

