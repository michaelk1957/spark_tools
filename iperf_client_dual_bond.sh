#!/usr/bin/env bash
#
# Dual-Bond iperf3 Client Script
# Tests both bonded interfaces simultaneously for maximum throughput
#

set -euo pipefail

# Configuration
CORES_PER_BOND=4                    # 4 cores per bond (8 total)
DURATION=60

# IP Configuration - can be overridden by environment variables or parameters
# Note: These defaults assume spark2 as client (spark1 would use .10/.10)
BOND0_SRC="${BOND0_SRC:-}"         # cx7port0 client IP (required)
BOND0_DST="${BOND0_DST:-}"         # cx7port0 server IP (required)
BOND1_SRC="${BOND1_SRC:-}"         # cx7port1 client IP (required)
BOND1_DST="${BOND1_DST:-}"         # cx7port1 server IP (required)
BASE_PORT=5201

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --bond0-src)
            BOND0_SRC="$2"
            shift 2
            ;;
        --bond0-dst)
            BOND0_DST="$2"
            shift 2
            ;;
        --bond1-src)
            BOND1_SRC="$2"
            shift 2
            ;;
        --bond1-dst)
            BOND1_DST="$2"
            shift 2
            ;;
        --duration)
            DURATION="$2"
            shift 2
            ;;
        --help)
            echo "Usage: $0 [OPTIONS]"
            echo "Options:"
            echo "  --bond0-src IP    Bond 0 source IP (env: BOND0_SRC, default: port0 client IP)"
            echo "  --bond0-dst IP    Bond 0 destination IP (env: BOND0_DST, default: port0 server IP)"
            echo "  --bond1-src IP    Bond 1 source IP (env: BOND1_SRC, default: port1 client IP)"
            echo "  --bond1-dst IP    Bond 1 destination IP (env: BOND1_DST, default: port1 server IP)"
            echo "  --duration SECS   Test duration (default: 60)"
            echo "  --help           Show this help"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

# Validate required IP parameters
missing_params=()
[[ -z "$BOND0_SRC" ]] && missing_params+=("--bond0-src or BOND0_SRC")
[[ -z "$BOND0_DST" ]] && missing_params+=("--bond0-dst or BOND0_DST")
[[ -z "$BOND1_SRC" ]] && missing_params+=("--bond1-src or BOND1_SRC")
[[ -z "$BOND1_DST" ]] && missing_params+=("--bond1-dst or BOND1_DST")

if (( ${#missing_params[@]} > 0 )); then
    echo "ERROR: Missing required parameters: ${missing_params[*]}"
    echo "Use $0 --help for usage information."
    exit 1
fi

echo "=== Dual-Bond iperf3 Performance Test ==="
echo "Testing both cx7port0 and cx7port1 simultaneously"
echo "Bond 0: $BOND0_SRC -> $BOND0_DST (cores 8-11)"
echo "Bond 1: $BOND1_SRC -> $BOND1_DST (cores 12-15)"
echo "Duration: ${DURATION}s"
echo ""

# Clean up previous results
rm -f iperf3_bond0_stream_*.json iperf3_bond1_stream_*.json

echo "$(date): Starting dual-bond test..."

# Start Bond 0 tests (cores 8-11)
pids=()
for i in $(seq 0 $((CORES_PER_BOND-1))); do
    core=$((8 + i))
    port=$((BASE_PORT + i))
    echo "Bond0 Stream $i: core $core -> $BOND0_DST:$port"
    timeout $((DURATION + 30)) taskset -c "$core" iperf3 \
        -c "$BOND0_DST" -B "$BOND0_SRC" -p "$port" --bidir -t "$DURATION" -J \
        -l 1M -w 128M \
        > "iperf3_bond0_stream_${i}.json" 2>&1 &
    pids+=($!)
done

# Start Bond 1 tests (cores 12-15)  
for i in $(seq 0 $((CORES_PER_BOND-1))); do
    core=$((12 + i))
    port=$((BASE_PORT + CORES_PER_BOND + i))
    echo "Bond1 Stream $i: core $core -> $BOND1_DST:$port"
    timeout $((DURATION + 30)) taskset -c "$core" iperf3 \
        -c "$BOND1_DST" -B "$BOND1_SRC" -p "$port" --bidir -t "$DURATION" -J \
        -l 1M -w 128M \
        > "iperf3_bond1_stream_${i}.json" 2>&1 &
    pids+=($!)
done

echo "$(date): All clients started, waiting for completion..."
wait "${pids[@]}"
echo "$(date): All tests completed."

# Analyze results
echo ""
echo "=== Bond 0 Results (cx7port0) ==="
python3 iperf_analyzer.py "iperf3_bond0_stream_*.json"

echo ""
echo "=== Bond 1 Results (cx7port1) ==="  
python3 iperf_analyzer.py "iperf3_bond1_stream_*.json"

echo ""
echo "=== Combined Results ==="
python3 iperf_analyzer.py "iperf3_bond*_stream_*.json"
