# Distributed Training with NCCL/RDMA on Two Spark Computers

This guide will help you set up distributed training across your two Spark computers using NCCL with RDMA over 100Gbit Ethernet.

## Architecture Overview

```
Computer 1 (Master)                Computer 2 (Worker)
┌─────────────────┐               ┌─────────────────┐
│  GPUs (NVIDIA)  │               │  GPUs (NVIDIA)  │
│        ↕        │               │        ↕        │
│   NCCL Layer    │               │   NCCL Layer    │
│        ↕        │               │        ↕        │
│ RDMA/InfiniBand │◄─100Gbit─────►│ RDMA/InfiniBand │
└─────────────────┘   Ethernet    └─────────────────┘
```

## Prerequisites

- Two Spark computers with:
  - NVIDIA GPUs with CUDA support
  - RDMA-capable 100Gbit Ethernet NICs (e.g., Mellanox ConnectX series)
  - Direct connection via 100Gbit Ethernet cable or switch
  - Ubuntu/Debian Linux (tested on Ubuntu 20.04+)

## Step-by-Step Setup

### Phase 1: Install RDMA Drivers (Run on BOTH computers)

1. **Install RDMA packages:**
   ```bash
   sudo ./setup_rdma.sh
   ```

2. **Reboot both computers:**
   ```bash
   sudo reboot
   ```

3. **Verify RDMA devices after reboot:**
   ```bash
   ibv_devices
   ibstat
   ```
   
   You should see your RDMA-capable network adapters listed.

### Phase 2: Configure Network (Run on BOTH computers)

1. **Find your RDMA interface name:**
   ```bash
   ibdev2netdev
   ```
   
   Example output:
   ```
   mlx5_0 port 1 ==> eth0 (Up)
   ```

2. **Assign static IP addresses:**
   
   On Computer 1 (Master):
   ```bash
   sudo ip addr add 192.168.1.10/24 dev eth0
   ```
   
   On Computer 2 (Worker):
   ```bash
   sudo ip addr add 192.168.1.11/24 dev eth0
   ```

3. **Set MTU to 9000 (Jumbo Frames):**
   ```bash
   sudo ip link set eth0 mtu 9000
   ```

4. **Test basic connectivity:**
   ```bash
   ping 192.168.1.11  # From Computer 1
   ping 192.168.1.10  # From Computer 2
   ```

### Phase 3: Test RDMA Connectivity

1. **On Computer 1 (Master):**
   ```bash
   ./test_rdma.sh server
   ```

2. **On Computer 2 (Worker):**
   ```bash
   ./test_rdma.sh client 192.168.1.10
   ```

3. **Expected results:**
   - Bandwidth: ~90-100 Gbits/sec
   - Latency: <5 microseconds

   If you see lower performance, check cables and network configuration.

### Phase 4: Set Up Docker Containers with RDMA

1. **Pull a PyTorch Docker image (on BOTH computers):**
   ```bash
   docker pull nvcr.io/nvidia/pytorch:24.01-py3
   ```

2. **Start container on Computer 1 (Master):**
   ```bash
   ./start_container.sh \
       --image nvcr.io/nvidia/pytorch:24.01-py3 \
       --name training_master \
       --rdma \
       --master-addr 192.168.1.10 \
       --node-rank 0 \
       --keep
   ```

3. **Start container on Computer 2 (Worker):**
   ```bash
   ./start_container.sh \
       --image nvcr.io/nvidia/pytorch:24.01-py3 \
       --name training_worker \
       --rdma \
       --master-addr 192.168.1.10 \
       --node-rank 1 \
       --keep
   ```

4. **Verify RDMA inside containers:**
   Inside each container, run:
   ```bash
   ibv_devices
   ls -la /dev/infiniband/
   ```

### Phase 5: Run Distributed Training

#### Option A: Using the Provided Example Script

1. **Inside each container, navigate to workspace:**
   ```bash
   cd /workspace
   ```

2. **On Computer 1 (Master):**
   ```bash
   ./distributed_train.sh \
       --master-addr 192.168.1.10 \
       --node-rank 0 \
       --nnodes 2 \
       --nproc-per-node 8 \
       -- example_train.py --batch-size 64 --epochs 10
   ```

3. **On Computer 2 (Worker):**
   ```bash
   ./distributed_train.sh \
       --master-addr 192.168.1.10 \
       --node-rank 1 \
       --nnodes 2 \
       --nproc-per-node 8 \
       -- example_train.py --batch-size 64 --epochs 10
   ```

#### Option B: Using Your Own Training Script

1. **Modify your training script to use PyTorch DDP:**

   ```python
   import torch.distributed as dist
   from torch.nn.parallel import DistributedDataParallel as DDP
   from torch.utils.data.distributed import DistributedSampler

   # Initialize distributed training
   dist.init_process_group(backend='nccl')
   local_rank = int(os.environ['LOCAL_RANK'])
   torch.cuda.set_device(local_rank)

   # Wrap your model with DDP
   model = YourModel().to(local_rank)
   model = DDP(model, device_ids=[local_rank])

   # Use DistributedSampler
   sampler = DistributedSampler(dataset)
   dataloader = DataLoader(dataset, sampler=sampler, batch_size=batch_size)
   ```

2. **Launch your training:**
   ```bash
   ./distributed_train.sh \
       --master-addr 192.168.1.10 \
       --node-rank <0 or 1> \
       --nnodes 2 \
       -- your_train.py --your-args
   ```

## Monitoring and Debugging

### Check NCCL is Using RDMA

Look for these messages in the output:
```
NCCL INFO NET/IB : Using [0]mlx5_0:1/RoCE
NCCL INFO Using network IB
```

### Monitor Bandwidth

On each computer, run:
```bash
watch -n1 'cat /sys/class/net/eth0/statistics/rx_bytes'
```

During training, you should see high data transfer rates.

### Common Issues

1. **"No RDMA devices found"**
   - Run: `sudo modprobe rdma_cm ib_uverbs`
   - Verify: `ibv_devices`

2. **Low bandwidth (<50 Gbits/sec)**
   - Check MTU: `ip link show eth0`
   - Should be 9000 (jumbo frames)
   - Set: `sudo ip link set eth0 mtu 9000`

3. **NCCL falling back to TCP/IP**
   - Check RDMA devices in container: `docker exec <container> ibv_devices`
   - Verify NCCL_IB_DISABLE=0 is set
   - Check logs for "NET/Socket" instead of "NET/IB"

4. **Containers can't see RDMA devices**
   - Container must be started with `--rdma` flag
   - Check: `ls /dev/infiniband/` inside container

## Performance Tuning

### Optimal NCCL Settings

These are already set in the scripts, but for reference:

```bash
export NCCL_DEBUG=INFO                    # Enable debugging
export NCCL_IB_DISABLE=0                  # Enable InfiniBand/RDMA
export NCCL_IB_HCA=mlx5_0                # Specify RDMA device
export NCCL_SOCKET_IFNAME=eth0            # Network interface
export NCCL_NET_GDR_LEVEL=5              # GPU Direct RDMA
export NCCL_IB_GID_INDEX=3               # RoCE v2
```

### Batch Size Scaling

When using 2 nodes:
- Effective batch size = batch_size_per_gpu × num_gpus × num_nodes
- Example: 64 × 8 GPUs × 2 nodes = 1024 effective batch size
- Consider scaling learning rate linearly with batch size

### Network Optimization

Already applied by `setup_rdma.sh`:
```bash
# Large TCP buffers for high-bandwidth networks
net.core.rmem_max = 268435456
net.core.wmem_max = 268435456

# BBR congestion control
net.ipv4.tcp_congestion_control = bbr
```

## Expected Performance

With proper setup:

- **Communication Bandwidth**: 90-100 Gbits/sec
- **Latency**: <5 microseconds
- **Training Speedup**: 1.8-1.95x (with 2 nodes)
- **Scaling Efficiency**: 90-97%

The speedup is not exactly 2x due to:
- Communication overhead
- Gradient synchronization time
- Load balancing

## Benchmarking

Run the included example to benchmark:

```bash
# Single node (baseline)
python example_train.py --batch-size 64 --epochs 10

# Two nodes (distributed)
./distributed_train.sh --master-addr 192.168.1.10 --node-rank <0/1> --nnodes 2 -- example_train.py --batch-size 64 --epochs 10
```

Compare training time per epoch.

## Troubleshooting Checklist

- [ ] RDMA drivers installed on both computers
- [ ] `ibv_devices` shows devices on both computers
- [ ] Static IPs configured (e.g., 192.168.1.10 and .11)
- [ ] Can ping between computers
- [ ] MTU set to 9000 on both computers
- [ ] RDMA bandwidth test shows >90 Gbits/sec
- [ ] Docker containers started with `--rdma` flag
- [ ] `ibv_devices` works inside containers
- [ ] NCCL_DEBUG=INFO shows "NET/IB" in logs
- [ ] Same PyTorch/CUDA versions on both computers
- [ ] Firewall allows port 29500 (or your MASTER_PORT)

## Additional Resources

- [PyTorch Distributed Training](https://pytorch.org/tutorials/beginner/dist_overview.html)
- [NCCL Documentation](https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/)
- [Mellanox RDMA Setup](https://docs.mellanox.com/)

## Files Reference

- `start_container.sh` - Launch containers with RDMA support
- `setup_rdma.sh` - Install RDMA drivers and configure system
- `test_rdma.sh` - Test RDMA connectivity between computers
- `distributed_train.sh` - Launch distributed training
- `example_train.py` - Example PyTorch training script

## Support

If you encounter issues:
1. Check NCCL debug output (NCCL_DEBUG=INFO)
2. Verify RDMA connectivity with `test_rdma.sh`
3. Check Docker container has RDMA devices
4. Ensure network configuration is correct

