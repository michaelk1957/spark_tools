#!/usr/bin/env bash

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

DESCRIPTION:
    Starts multiple iperf3 servers, each bound to a specific CPU core and port.
    Used for high-performance network testing with parallel streams.

OPTIONS:
    --help      Show this help message
    --ip IP     Bind servers to specific IP (required, no default)
    --base PORT Starting port number (default: 5201)
    --cores N   Number of CPU cores/servers to start (default: 12, cores 8-19)

EXAMPLES:
    $0 --ip 192.168.100.10          # Start 12 servers on port0 IP
    $0 --ip 192.168.200.10          # Start on port1 IP 
    $0 --ip 192.168.100.10 --base 6000  # Start on ports 6000-6011
    $0 --ip 192.168.100.10 --cores 4    # Start only 4 servers (cores 8-11)

OUTPUT:
    - Each server runs as daemon on a dedicated CPU core
    - Server ports: BASE, BASE+1, BASE+2, ... BASE+CORES-1
    - Default: cores 8-19, ports 5201-5212, IP must be specified

NOTES:
    - Servers run in background (daemonized with -D flag)
    - Use 'pkill iperf3' to stop all servers
    - Client should connect to same IP and port range
EOF
    exit 0
}

# Default configuration
IP=""                      # Must be specified via --ip parameter
BASE=5201                  # starting port
# Optimized core selection: avoid cores 0-7 which handle network interrupts
# Use cores 8-19 for better performance and reduced interrupt conflicts
CORES=(8 9 10 11 12 13 14 15 16 17 18 19)    # 12 streams for 200 GbE optimization

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --help)
            usage
            ;;
        --ip)
            IP="$2"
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
        *)
            echo "ERROR: Unknown argument: $1"
            echo "Use $0 --help for usage information."
            exit 1
            ;;
    esac
done

# Validate required parameters
if [[ -z "$IP" ]]; then
    echo "ERROR: --ip parameter is required"
    echo "Use $0 --help for usage information."
    exit 1
fi

echo "Starting iperf3 servers on $IP, ports $BASE-$((BASE+${#CORES[@]}-1))"

for i in "${!CORES[@]}"; do
  port=$((BASE+i))
  core=${CORES[$i]}
  echo "Server: core $core, port $port"
  # -D to daemonize; drop -D if you want to see output in the foreground
  taskset -c "$core" iperf3 -s -B "$IP" -p "$port" -D
done

echo "Servers up on ports $BASE..$((BASE+${#CORES[@]}-1))"

