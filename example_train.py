#!/usr/bin/env python3
"""
Example distributed training script using PyTorch DDP with NCCL/RDMA.

This example demonstrates how to set up distributed training across two Spark computers.
"""

import os
import argparse
import torch
import torch.nn as nn
import torch.distributed as dist
from torch.nn.parallel import DistributedDataParallel as DDP
from torch.utils.data import DataLoader, Dataset, DistributedSampler
import torch.optim as optim


class DummyDataset(Dataset):
    """Example dataset for demonstration"""
    def __init__(self, size=1000):
        self.size = size
        
    def __len__(self):
        return self.size
    
    def __getitem__(self, idx):
        # Generate dummy data: 10 features -> 1 output
        x = torch.randn(10)
        y = torch.sum(x) + torch.randn(1) * 0.1
        return x, y


class SimpleModel(nn.Module):
    """Example model for demonstration"""
    def __init__(self, input_size=10, hidden_size=64, output_size=1):
        super(SimpleModel, self).__init__()
        self.fc1 = nn.Linear(input_size, hidden_size)
        self.relu = nn.ReLU()
        self.fc2 = nn.Linear(hidden_size, hidden_size)
        self.fc3 = nn.Linear(hidden_size, output_size)
        
    def forward(self, x):
        x = self.fc1(x)
        x = self.relu(x)
        x = self.fc2(x)
        x = self.relu(x)
        x = self.fc3(x)
        return x


def setup_distributed():
    """Initialize the distributed environment"""
    # These environment variables are set by torchrun/distributed.launch
    # or by our distributed_train.sh script
    
    if 'RANK' in os.environ and 'WORLD_SIZE' in os.environ:
        # torchrun sets these
        rank = int(os.environ['RANK'])
        world_size = int(os.environ['WORLD_SIZE'])
        local_rank = int(os.environ['LOCAL_RANK'])
    else:
        # Fallback: try to infer from other variables
        rank = int(os.environ.get('NODE_RANK', 0)) * torch.cuda.device_count() + int(os.environ.get('LOCAL_RANK', 0))
        world_size = int(os.environ.get('WORLD_SIZE', 1))
        local_rank = int(os.environ.get('LOCAL_RANK', 0))
    
    # Initialize process group with NCCL backend for GPU training
    dist.init_process_group(
        backend='nccl',
        init_method='env://',
        world_size=world_size,
        rank=rank
    )
    
    # Set the GPU for this process
    torch.cuda.set_device(local_rank)
    
    return rank, world_size, local_rank


def cleanup_distributed():
    """Clean up the distributed environment"""
    dist.destroy_process_group()


def print_rank0(*args, **kwargs):
    """Print only from rank 0 (master process)"""
    if dist.get_rank() == 0:
        print(*args, **kwargs)


def train_epoch(model, dataloader, criterion, optimizer, epoch, local_rank):
    """Train for one epoch"""
    model.train()
    total_loss = 0.0
    
    for batch_idx, (data, target) in enumerate(dataloader):
        # Move data to the correct GPU
        data = data.to(local_rank)
        target = target.to(local_rank)
        
        # Forward pass
        optimizer.zero_grad()
        output = model(data)
        loss = criterion(output, target)
        
        # Backward pass
        loss.backward()
        optimizer.step()
        
        total_loss += loss.item()
        
        if batch_idx % 10 == 0:
            print_rank0(f"Epoch {epoch} Batch {batch_idx}/{len(dataloader)} "
                       f"Loss: {loss.item():.6f}")
    
    avg_loss = total_loss / len(dataloader)
    
    # Reduce loss across all processes
    avg_loss_tensor = torch.tensor([avg_loss]).to(local_rank)
    dist.all_reduce(avg_loss_tensor, op=dist.ReduceOp.SUM)
    avg_loss = avg_loss_tensor.item() / dist.get_world_size()
    
    return avg_loss


def main():
    parser = argparse.ArgumentParser(description='Distributed Training Example')
    parser.add_argument('--batch-size', type=int, default=32,
                       help='batch size per GPU (default: 32)')
    parser.add_argument('--epochs', type=int, default=10,
                       help='number of epochs (default: 10)')
    parser.add_argument('--lr', type=float, default=0.01,
                       help='learning rate (default: 0.01)')
    args = parser.parse_args()
    
    # Setup distributed training
    rank, world_size, local_rank = setup_distributed()
    
    print_rank0("=" * 60)
    print_rank0("Distributed Training Started")
    print_rank0("=" * 60)
    print_rank0(f"World Size: {world_size}")
    print_rank0(f"Rank: {rank}")
    print_rank0(f"Local Rank (GPU): {local_rank}")
    print_rank0(f"Master Addr: {os.environ.get('MASTER_ADDR', 'N/A')}")
    print_rank0(f"NCCL IB Disabled: {os.environ.get('NCCL_IB_DISABLE', 'N/A')}")
    print_rank0(f"NCCL Socket Interface: {os.environ.get('NCCL_SOCKET_IFNAME', 'N/A')}")
    print_rank0("=" * 60)
    print_rank0()
    
    # Create model and move to GPU
    model = SimpleModel().to(local_rank)
    
    # Wrap model with DDP
    model = DDP(model, device_ids=[local_rank])
    
    # Create dataset and distributed sampler
    dataset = DummyDataset(size=1000)
    sampler = DistributedSampler(
        dataset,
        num_replicas=world_size,
        rank=rank,
        shuffle=True
    )
    dataloader = DataLoader(
        dataset,
        batch_size=args.batch_size,
        sampler=sampler,
        num_workers=4,
        pin_memory=True
    )
    
    # Loss and optimizer
    criterion = nn.MSELoss()
    optimizer = optim.Adam(model.parameters(), lr=args.lr)
    
    print_rank0(f"Training for {args.epochs} epochs...")
    print_rank0(f"Batch size per GPU: {args.batch_size}")
    print_rank0(f"Effective batch size: {args.batch_size * world_size}")
    print_rank0()
    
    # Training loop
    for epoch in range(1, args.epochs + 1):
        # Set epoch for distributed sampler (for proper shuffling)
        sampler.set_epoch(epoch)
        
        # Train for one epoch
        avg_loss = train_epoch(model, dataloader, criterion, optimizer, epoch, local_rank)
        
        print_rank0(f"Epoch {epoch}/{args.epochs} - Average Loss: {avg_loss:.6f}")
        print_rank0()
        
        # Save checkpoint (only on rank 0)
        if rank == 0 and epoch % 5 == 0:
            checkpoint = {
                'epoch': epoch,
                'model_state_dict': model.module.state_dict(),
                'optimizer_state_dict': optimizer.state_dict(),
                'loss': avg_loss,
            }
            torch.save(checkpoint, f'checkpoint_epoch_{epoch}.pt')
            print_rank0(f"Saved checkpoint: checkpoint_epoch_{epoch}.pt")
            print_rank0()
    
    print_rank0("=" * 60)
    print_rank0("Training Completed Successfully!")
    print_rank0("=" * 60)
    
    # Cleanup
    cleanup_distributed()


if __name__ == '__main__':
    main()




