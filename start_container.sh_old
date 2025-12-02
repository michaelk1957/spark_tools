#!/bin/bash

# ====== Help function ======
show_help() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

Description:
    Starts a Docker container with GPU support and custom configuration.
    Mounts the current directory to /workspace inside the container.
    Configures a custom bash prompt displaying the container name.

MANDATORY PARAMETERS:
    --image IMAGE_NAME       Docker image name to use for the container
                            (will prompt interactively if not provided)
    --name CONTAINER_NAME    Name for the Docker container
                            (will prompt interactively if not provided)

OPTIONAL PARAMETERS:
    --keep                   Keep container after exit
                            (default: container will be removed on exit)
    --rdma                   Enable RDMA/InfiniBand support for NCCL
                            (default: disabled)
    --master-addr ADDR       Master node IP address for distributed training
                            (default: empty, not set)
    --node-rank RANK         Node rank (0 for master, 1+ for workers)
                            (default: empty, not set)
    --help                   Display this help message and exit

DEFAULT VALUES:
    REMOVE_CONTAINER:        --rm (container removed after exit)
    RDMA_ENABLED:            false
    MASTER_ADDR:             "" (empty)
    NODE_RANK:               "" (empty)
    NCCL_SOCKET_IFNAME:      Auto-detected from ibdev2netdev if RDMA enabled

Features:
    - GPU support (--gpus all)
    - Host IPC and network mode
    - RDMA/InfiniBand support for high-speed inter-node communication
    - Mounts current directory to /workspace
    - Custom bash prompt with container name
    - Custom terminal tab title
    - Multi-node distributed training support
    - Shared memory size: 16GB

Examples:
    # Single node with interactive prompts
    $(basename "$0")
    
    # Single node with all parameters
    $(basename "$0") --image nvidia/cuda:12.0-base --name my_container
    
    # Keep container after exit
    $(basename "$0") --image nvidia/cuda:12.0-base --name my_container --keep
    
    # Multi-node with RDMA (on master node - Computer 1)
    $(basename "$0") --image pytorch/pytorch:latest --name training_master --rdma --node-rank 0 --master-addr 192.168.1.10
    
    # Multi-node with RDMA (on worker node - Computer 2)
    $(basename "$0") --image pytorch/pytorch:latest --name training_worker --rdma --node-rank 1 --master-addr 192.168.1.10

EOF
    exit 0
}

# ====== Default values ======
REMOVE_CONTAINER="--rm"
RDMA_ENABLED=false
RDMA_DEVICES=""
NODE_RANK=""
MASTER_ADDR=""

# ====== Parse arguments ======
while [[ "$#" -gt 0 ]]; do
    case $1 in
        --help) show_help ;;
        --image) IMAGE_NAME="$2"; shift ;;
        --name) CONTAINER_NAME="$2"; shift ;;
        --keep) REMOVE_CONTAINER="" ;;
        --rdma) RDMA_ENABLED=true ;;
        --master-addr) MASTER_ADDR="$2"; shift ;;
        --node-rank) NODE_RANK="$2"; shift ;;
        *) echo "Unknown parameter: $1"; exit 1 ;;
    esac
    shift
done

# ====== Prompt if missing ======
if [ -z "$IMAGE_NAME" ]; then
    read -p "Enter Docker image name: " IMAGE_NAME
fi
if [ -z "$CONTAINER_NAME" ]; then
    read -p "Enter container name: " CONTAINER_NAME
fi

# ====== Setup RDMA devices ======
if [ "$RDMA_ENABLED" = true ]; then
    echo "Setting up RDMA devices..."
    
    # Find all InfiniBand/RDMA devices
    if [ -d /dev/infiniband ]; then
        for device in /dev/infiniband/*; do
            RDMA_DEVICES="$RDMA_DEVICES --device=$device"
        done
    fi
    
    # Auto-detect RDMA network interface
    if [ -z "$NCCL_SOCKET_IFNAME" ]; then
        # Try to find the interface with RDMA capability
        RDMA_IF=$(ibdev2netdev 2>/dev/null | head -n1 | awk '{print $5}' | sed 's/(.*//')
        if [ -n "$RDMA_IF" ]; then
            export NCCL_SOCKET_IFNAME="$RDMA_IF"
            echo "Auto-detected RDMA interface: $NCCL_SOCKET_IFNAME"
        fi
    fi
    
    if [ -z "$RDMA_DEVICES" ]; then
        echo "Warning: --rdma specified but no RDMA devices found in /dev/infiniband"
        echo "Make sure RDMA drivers are installed (rdma-core, libibverbs)"
    else
        echo "RDMA devices enabled: $RDMA_DEVICES"
    fi
fi

# ====== Run container ======
MOUNT_DIR="$(pwd)"

docker run -it \
  -u $(id -u):$(id -g) \
  $REMOVE_CONTAINER \
  --gpus all --ipc=host --network host --ulimit memlock=-1 -it --ulimit stack=67108864 \
  --cap-add=IPC_LOCK \
  --shm-size=16g \
  $RDMA_DEVICES \
  --name "$CONTAINER_NAME" \
  -v "$MOUNT_DIR":/workspace \
  -e CONTAINER_NAME="$CONTAINER_NAME" \
  -e NCCL_DEBUG=INFO \
  -e NCCL_SOCKET_IFNAME="${NCCL_SOCKET_IFNAME:-}" \
  -e NCCL_IB_DISABLE=0 \
  -e NCCL_IB_HCA="$(ibstat -l 2>/dev/null | tr '\n' ',' | sed 's/,$//')" \
  -e NCCL_NET_GDR_LEVEL=5 \
  -e MASTER_ADDR="${MASTER_ADDR}" \
  -e NODE_RANK="${NODE_RANK}" \
  --entrypoint /bin/sh \
  "$IMAGE_NAME" \
   -c "
    # Inject prompt customization
    echo 'export PS1=\"\${CONTAINER_NAME:-\\h}:\[\033[1;32m\]\\w\[\033[0;33m\]#\[\033[0m\] \"' >> /root/.bashrc
    # Inject tab title customization
    echo 'echo -ne \"\033]0;container:\${CONTAINER_NAME}\007\"' >> /root/.bashrc
    exec bash
  "

# ====== Cleanup ======
unset IMAGE_NAME CONTAINER_NAME MOUNT_DIR REMOVE_CONTAINER RDMA_ENABLED RDMA_DEVICES NODE_RANK MASTER_ADDR

