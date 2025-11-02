#!/usr/bin/env bash
IP=192.168.100.10
BASE=5201                  # starting port
CORES=(0 1 2 3 4 5 6 7)    # adjust for 16 streams if needed

for i in "${!CORES[@]}"; do
  port=$((BASE+i))
  core=${CORES[$i]}
  echo "Server: core $core, port $port"
  # -D to daemonize; drop -D if you want to see output in the foreground
  taskset -c "$core" iperf3 -s -B "$IP" -p "$port" -D
done

echo "Servers up on ports $BASE..$((BASE+${#CORES[@]}-1))"

