#!/bin/bash
# Launch distributed training across two Spark computers with NCCL/RDMA

show_help() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS] -- TRAINING_SCRIPT [SCRIPT_ARGS...]

Launch distributed PyTorch training across multiple Spark computers with NCCL/RDMA.

Required Options:
    --master-addr ADDR       IP address of master node
    --node-rank RANK         Node rank (0 for master, 1 for worker)
    --nnodes NUM             Total number of nodes (default: 2)
    --nproc-per-node NUM     Number of GPUs per node (default: auto-detect)

Optional:
    --master-port PORT       Master port (default: 29500)
    --help                   Display this help message

Environment Variables (automatically set):
    MASTER_ADDR             Master node IP
    MASTER_PORT             Master node port
    WORLD_SIZE              Total number of processes
    RANK                    Global rank of this process
    LOCAL_RANK              Local rank (GPU ID)
    NODE_RANK               Node rank
    NCCL_DEBUG              NCCL debug level (INFO)
    NCCL_IB_DISABLE         Disable InfiniBand (0 = enabled)
    NCCL_SOCKET_IFNAME      Network interface for NCCL

Example:
    # On Master Node (Computer 1 - 192.168.1.10):
    $(basename "$0") --master-addr 192.168.1.10 --node-rank 0 --nnodes 2 -- train.py --batch-size 64

    # On Worker Node (Computer 2):
    $(basename "$0") --master-addr 192.168.1.10 --node-rank 1 --nnodes 2 -- train.py --batch-size 64

Training Script Requirements:
    Your training script should use torch.distributed:
    
    import torch.distributed as dist
    dist.init_process_group(backend='nccl')
    
    Or use torch.distributed.launch API.

EOF
    exit 0
}

# Default values
MASTER_PORT=29500
NNODES=2
NPROC_PER_NODE=""
MASTER_ADDR=""
NODE_RANK=""

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --help) show_help ;;
        --master-addr) MASTER_ADDR="$2"; shift 2 ;;
        --node-rank) NODE_RANK="$2"; shift 2 ;;
        --nnodes) NNODES="$2"; shift 2 ;;
        --nproc-per-node) NPROC_PER_NODE="$2"; shift 2 ;;
        --master-port) MASTER_PORT="$2"; shift 2 ;;
        --) shift; break ;;
        *) echo "Unknown option: $1"; show_help ;;
    esac
done

# Validation
if [ -z "$MASTER_ADDR" ]; then
    echo "Error: --master-addr is required"
    show_help
fi

if [ -z "$NODE_RANK" ]; then
    echo "Error: --node-rank is required"
    show_help
fi

if [ $# -eq 0 ]; then
    echo "Error: No training script specified"
    show_help
fi

TRAINING_SCRIPT="$@"

# Auto-detect GPUs if not specified
if [ -z "$NPROC_PER_NODE" ]; then
    NPROC_PER_NODE=$(nvidia-smi --query-gpu=name --format=csv,noheader | wc -l)
    echo "Auto-detected $NPROC_PER_NODE GPUs"
fi

# Setup NCCL environment variables
export MASTER_ADDR="$MASTER_ADDR"
export MASTER_PORT="$MASTER_PORT"
export WORLD_SIZE=$((NNODES * NPROC_PER_NODE))
export NODE_RANK="$NODE_RANK"

# NCCL settings for RDMA
export NCCL_DEBUG=INFO
export NCCL_IB_DISABLE=0
export NCCL_IB_HCA=$(ibstat -l 2>/dev/null | tr '\n' ',' | sed 's/,$//')
export NCCL_NET_GDR_LEVEL=5
export NCCL_IB_GID_INDEX=3

# Auto-detect RDMA network interface
RDMA_IF=$(ibdev2netdev 2>/dev/null | head -n1 | awk '{print $5}' | sed 's/(.*//')
if [ -n "$RDMA_IF" ]; then
    export NCCL_SOCKET_IFNAME="$RDMA_IF"
    echo "Using RDMA interface: $NCCL_SOCKET_IFNAME"
fi

# Display configuration
echo "========================================"
echo "Distributed Training Configuration"
echo "========================================"
echo "Master Address:       $MASTER_ADDR:$MASTER_PORT"
echo "Node Rank:           $NODE_RANK"
echo "Total Nodes:         $NNODES"
echo "GPUs per Node:       $NPROC_PER_NODE"
echo "World Size:          $WORLD_SIZE"
echo "NCCL RDMA:           Enabled"
echo "NCCL IB HCA:         $NCCL_IB_HCA"
echo "Training Script:     $TRAINING_SCRIPT"
echo "========================================"
echo ""

# Launch training with torchrun (PyTorch 1.10+)
if command -v torchrun &> /dev/null; then
    echo "Using torchrun..."
    torchrun \
        --nproc_per_node="$NPROC_PER_NODE" \
        --nnodes="$NNODES" \
        --node_rank="$NODE_RANK" \
        --master_addr="$MASTER_ADDR" \
        --master_port="$MASTER_PORT" \
        $TRAINING_SCRIPT
else
    # Fallback to torch.distributed.launch (older PyTorch)
    echo "Using python -m torch.distributed.launch..."
    python -m torch.distributed.launch \
        --nproc_per_node="$NPROC_PER_NODE" \
        --nnodes="$NNODES" \
        --node_rank="$NODE_RANK" \
        --master_addr="$MASTER_ADDR" \
        --master_port="$MASTER_PORT" \
        $TRAINING_SCRIPT
fi

echo ""
echo "Training completed!"

