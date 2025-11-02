#!/usr/bin/env bash
SRVIP=192.168.100.10
SRCIP=192.168.100.11
BASE=5201
CORES=(0 1 2 3 4 5 6 7)     # 8 streams; expand for 16
DUR=60

pids=()
for i in "${!CORES[@]}"; do
  port=$((BASE+i))
  core=${CORES[$i]}
  echo "Client: core $core -> $SRVIP:$port"
  taskset -c "$core" iperf3 -c "$SRVIP" -B "$SRCIP" -p "$port" --bidir -t "$DUR" -J \
    > "iperf3_stream_${i}.json" 2>&1 &
  pids+=($!)
done
wait "${pids[@]}"
echo "All streams done."

