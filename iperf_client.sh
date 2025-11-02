#!/usr/bin/env bash

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

DESCRIPTION:
    Runs multiple parallel iperf3 client connections to test network performance.
    Each client runs on a dedicated CPU core connecting to corresponding server port.

OPTIONS:
    --help              Show this help message
    --server IP         Server IP address (required, no default)
    --source IP         Source/bind IP address (required, no default)
    --base PORT         Starting port number (default: 5201)
    --cores N           Number of parallel streams (default: 12, cores 8-19)
    --duration SECS     Test duration in seconds (default: 60)

EXAMPLES:
    $0 --server 192.168.100.10 --source 192.168.100.11   # Standard port0 test
    $0 --server 192.168.200.10 --source 192.168.200.11   # Test port1 IPs
    $0 --server 192.168.100.10 --source 192.168.100.11 --duration 30  # 30 second test
    $0 --server 192.168.100.10 --source 192.168.100.11 --cores 4      # 4 streams

OUTPUT:
    - Automatically cleans up previous iperf3_stream_*.json files
    - Each stream writes results to iperf3_stream_N.json
    - Bidirectional test (--bidir) measures both upload and download
    - All streams run in parallel on dedicated CPU cores (8-19)
    - Uses optimized 1MB block size and 128MB TCP window
    - Automatically analyzes results and displays performance summary

NOTES:
    - Server must be running with matching IP and port range
    - Cores 8-19 used to avoid interrupt conflicts with cores 0-7
    - Run 'sudo ./optimize_network.sh' first for best performance
    - Results analyzed automatically if iperf_analyzer.py is present
EOF
    exit 0
}

# Default configuration
SRVIP=""                    # Must be specified via --server parameter
SRCIP=""                    # Must be specified via --source parameter  
BASE=5201
# Optimized core selection: avoid cores 0-7 which handle network interrupts
# Use cores 8-19 for better performance and reduced interrupt conflicts
CORES=(8 9 10 11 12 13 14 15 16 17 18 19)     # 12 streams for 200 GbE optimization
DUR=60

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --help)
            usage
            ;;
        --server)
            SRVIP="$2"
            shift 2
            ;;
        --source)
            SRCIP="$2"
            shift 2
            ;;
        --base)
            BASE="$2"
            shift 2
            ;;
        --cores)
            num_cores="$2"
            CORES=()
            # Start from core 8 to avoid interrupt conflicts on cores 0-7
            for ((i=0; i<num_cores; i++)); do
                CORES+=($((8+i)))
            done
            shift 2
            ;;
        --duration)
            DUR="$2"
            shift 2
            ;;
        *)
            echo "ERROR: Unknown argument: $1"
            echo "Use $0 --help for usage information."
            exit 1
            ;;
    esac
done

# Validate required parameters
if [[ -z "$SRVIP" ]]; then
    echo "ERROR: --server parameter is required"
    echo "Use $0 --help for usage information."
    exit 1
fi

if [[ -z "$SRCIP" ]]; then
    echo "ERROR: --source parameter is required"
    echo "Use $0 --help for usage information."
    exit 1
fi

# Clean up any existing result files
echo "Cleaning up previous test results..."
rm -f iperf3_stream_*.json

echo "Starting iperf3 clients: $SRCIP -> $SRVIP, ports $BASE-$((BASE+${#CORES[@]}-1)), ${DUR}s"
echo "Using cores: ${CORES[*]}"

pids=()
echo "$(date): Starting parallel iperf3 clients..."
for i in "${!CORES[@]}"; do
  port=$((BASE+i))
  core=${CORES[$i]}
  echo "$(date): Starting client $i: core $core -> $SRVIP:$port"
  timeout $((DUR + 30)) taskset -c "$core" iperf3 -c "$SRVIP" -B "$SRCIP" -p "$port" --bidir -t "$DUR" -J \
    -l 1M -w 128M \
    > "iperf3_stream_${i}.json" 2>&1 &
  pids+=($!)
done
echo "$(date): All clients started, waiting for completion..."
wait "${pids[@]}"
echo "$(date): All streams completed."

# Check for any failed connections
echo "$(date): Checking results..."
failed_count=0
for i in "${!CORES[@]}"; do
    if ! grep -q "end" "iperf3_stream_${i}.json" 2>/dev/null; then
        echo "WARNING: Stream $i may have failed - checking iperf3_stream_${i}.json"
        ((failed_count++))
    fi
done

if (( failed_count > 0 )); then
    echo "ERROR: $failed_count streams failed. Check server connectivity and try again."
fi

# Run automatic analysis if analyzer is available
if command -v python3 >/dev/null 2>&1 && [ -f "iperf_analyzer.py" ]; then
    echo ""
    echo "$(date): 🔍 Analyzing results..."
    python3 iperf_analyzer.py
    echo "$(date): Analysis complete."
else
    echo ""
    echo "📊 Manual analysis: run 'python3 iperf_analyzer.py' to see performance summary"
    echo "📁 Result files: $(ls iperf3_stream_*.json 2>/dev/null | wc -l) JSON files created"
fi

