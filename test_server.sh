#!/bin/bash

# Array to store PIDs
pids=()

# Launch curl commands
# Get connection count from command line, default to 15 if not provided
count=${1:-15}

for i in $(seq 1 $count); do
    curl --http1.1 -H "Connection: close" http://localhost:3005 &
    pids+=($!)
done

# Wait for all processes to complete
for pid in ${pids[@]}; do
    wait $pid
done

echo "All requests completed"