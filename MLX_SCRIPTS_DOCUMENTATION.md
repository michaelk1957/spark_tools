# Mellanox ConnectX-7 Network Configuration Scripts

This document describes the integrated network configuration system for Mellanox ConnectX-7 dual-port network interfaces on `spark1` and `spark2` machines.

## 📋 **Script Overview**

The system consists of 6 modular scripts that work together to provide comprehensive network configuration:

| Script | Purpose | Dependencies | User Facing |
|--------|---------|--------------|-------------|
| `mlx_config.sh` | **Main orchestrator** - Complete network setup | Calls all others | ✅ **PRIMARY** |
| `mlx_bond_interfaces.sh` | Bond creation and management | `mlx_assign_ips.sh` | ⚠️ Advanced |
| `mlx_assign_ips.sh` | IP address assignment to interfaces | None | ⚠️ Advanced |
| `mlx_unbond_interfaces.sh` | Remove existing bonds (cleanup) | None | ⚠️ Utility |
| `mlx_flush.sh` | Remove IP addresses (cleanup) | None | ⚠️ Utility |
| `mlx_check_interfaces.sh` | Validate configuration and status | None | ✅ **VALIDATION** |

## 🏗️ **Architecture & Dependencies**

```
mlx_config.sh (MAIN ORCHESTRATOR)
├── mlx_unbond_interfaces.sh          # Step 1: Cleanup existing bonds
├── mlx_flush.sh                      # Step 1: Cleanup existing IPs  
├── mlx_bond_interfaces.sh            # Step 2: Create bonds (if requested)
│   └── mlx_assign_ips.sh            #   └── Assign IPs to unbonded ports
└── mlx_assign_ips.sh                # Step 3: Individual IPs (no bonding mode)

mlx_check_interfaces.sh               # Independent validation tool
```

## 🎯 **Centralized IP Configuration**

All IP addresses are defined centrally in `mlx_config.sh` and passed as parameters to other scripts:

```bash
# IP Configuration Variables (mlx_config.sh)
PORT0_SUBNET="192.168.100"      # Port 0 subnet: 192.168.100.x
PORT1_SUBNET="192.168.200"      # Port 1 subnet: 192.168.200.x
SPARK1_START_IP=10              # spark1 starts at .10
SPARK2_START_IP=11              # spark2 starts at .11  
IP_INCREMENT=10                 # Increment by 10 for additional interfaces
```

**Design Principle**: No hardcoded IPs in any script except `mlx_config.sh`

## 🔄 **Execution Flows**

### **Individual Interface Configuration**
```bash
$ sudo ./mlx_config.sh spark1
```

**Flow:**
1. `mlx_config.sh` → Parameter validation & IP calculation
2. `mlx_config.sh` → `mlx_unbond_interfaces.sh` (cleanup existing bonds)
3. `mlx_config.sh` → `mlx_flush.sh` (cleanup existing IPs)
4. `mlx_config.sh` → `mlx_assign_ips.sh` (assign individual IPs)

**Result:** 4 individual interfaces with IP addresses

### **Same-Port Bonding (All Ports)**
```bash
$ sudo ./mlx_config.sh spark1 --bond-same-port all
```

**Flow:**
1. `mlx_config.sh` → Parameter validation & IP calculation
2. `mlx_config.sh` → `mlx_unbond_interfaces.sh` (cleanup)
3. `mlx_config.sh` → `mlx_flush.sh` (cleanup)
4. `mlx_config.sh` → `mlx_bond_interfaces.sh same-port all ...`
5. `mlx_config.sh` → Assign IPs to bond interfaces (`cx7port0`, `cx7port1`)

**Result:** 2 bonded interfaces (`cx7port0`, `cx7port1`) with IP addresses

### **Same-Port Bonding (Partial)**
```bash
$ sudo ./mlx_config.sh spark1 --bond-same-port 0
```

**Flow:**
1. `mlx_config.sh` → Parameter validation & IP calculation
2. `mlx_config.sh` → `mlx_unbond_interfaces.sh` (cleanup)
3. `mlx_config.sh` → `mlx_flush.sh` (cleanup)
4. `mlx_config.sh` → `mlx_bond_interfaces.sh same-port 0 spark1 ...`
5. `mlx_bond_interfaces.sh` → Create `cx7port0` bond
6. `mlx_bond_interfaces.sh` → `mlx_assign_ips.sh` (assign IPs to unbonded port 1)
7. `mlx_config.sh` → Assign IP to bond interface (`cx7port0`)

**Result:** 1 bonded interface (`cx7port0`) + 2 individual interfaces (port 1)

### **Cross-Port Bonding**
```bash
$ sudo ./mlx_config.sh spark1 --bond-cross-port single
```

**Flow:**
1. `mlx_config.sh` → Parameter validation & IP calculation
2. `mlx_config.sh` → `mlx_unbond_interfaces.sh` (cleanup)
3. `mlx_config.sh` → `mlx_flush.sh` (cleanup)
4. `mlx_config.sh` → `mlx_bond_interfaces.sh cross-port single ...`
5. `mlx_config.sh` → Assign IP to cross-port bond interface (`cx7cross`)

**Result:** 1 cross-port bonded interface (`cx7cross`) using different root complexes

## 📊 **Configuration Validation**
```bash
$ ./mlx_check_interfaces.sh
```

**Independent validation tool that checks:**
- Interface discovery and port association
- Bond configuration and slave relationships  
- IP address assignments
- Subnet separation (for same-port bonds)
- PCI root complex distribution (for cross-port bonds)

## 🛠️ **Advanced Usage**

### **Direct Script Calls (Not Recommended)**

While possible, direct script calls require manual parameter management:

```bash
# Manual bonding (requires all IP parameters)
$ sudo ./mlx_bond_interfaces.sh same-port 0 spark1 192.168.100 192.168.200 10 11 10

# Manual IP assignment
$ sudo ./mlx_assign_ips.sh 192.168.100 192.168.200 10 10

# Manual cleanup
$ sudo ./mlx_unbond_interfaces.sh
$ sudo ./mlx_flush.sh
```

**⚠️ Recommendation**: Always use `mlx_config.sh` for complete, consistent configuration.

## 📝 **Bonding Modes**

### **Same-Port Bonding**
- **Mode**: `balance-xor` with `layer2+3` hash policy
- **Purpose**: Redundancy within same physical port
- **Use Case**: Interface-level failover
- **Bonds**: `cx7port0` (port 0), `cx7port1` (port 1)

### **Cross-Port Bonding**  
- **Mode**: `balance-xor` with `layer3+4` hash policy
- **Purpose**: Load balancing across different physical ports AND root complexes
- **Use Case**: Maximum bandwidth aggregation
- **Bonds**: `cx7cross` (single), `cx7cross0`+`cx7cross1` (dual)

## 🔧 **IP Address Scheme**

| Machine | Port 0 Base | Port 1 Base | Individual IFs | Bonds |
|---------|-------------|-------------|----------------|--------|
| spark1  | 192.168.100.10 | 192.168.200.10 | .10, .20 | .10 |
| spark2  | 192.168.100.11 | 192.168.200.11 | .11, .21 | .11 |

**Cross-Port Bond IPs:**
- Single: Uses port 0 subnet (192.168.100.10/.11)
- Dual: Bond0 uses port 0 subnet, Bond1 uses port 1 subnet

## 🚀 **Getting Started**

### **Quick Start - Individual Interfaces**
```bash
sudo ./mlx_config.sh spark1
./mlx_check_interfaces.sh
```

### **Quick Start - Same-Port Bonding**  
```bash
sudo ./mlx_config.sh spark1 --bond-same-port all
./mlx_check_interfaces.sh
```

### **Quick Start - Cross-Port Bonding**
```bash  
sudo ./mlx_config.sh spark1 --bond-cross-port single
./mlx_check_interfaces.sh
```

## 📚 **Help & Examples**

Each script provides detailed help:
```bash
./mlx_config.sh --help           # Main configuration options
./mlx_bond_interfaces.sh --help  # Bonding details
./mlx_assign_ips.sh --help       # IP assignment details
./mlx_check_interfaces.sh --help # Validation details
```

## 🔍 **Troubleshooting**

1. **Configuration Issues**: Use `./mlx_check_interfaces.sh` for detailed validation
2. **IP Conflicts**: All IPs centrally defined in `mlx_config.sh` 
3. **Bond Problems**: Check `/proc/net/bonding/` for bond status
4. **Permission Issues**: All configuration scripts require `sudo`

## 📂 **File Locations**

All scripts should be in the same directory for proper cross-script calls:
```
/home/michael/spark1/tooling/
├── mlx_config.sh              # Main orchestrator
├── mlx_bond_interfaces.sh     # Bonding logic  
├── mlx_assign_ips.sh         # IP assignment
├── mlx_unbond_interfaces.sh  # Bond cleanup
├── mlx_flush.sh              # IP cleanup
├── mlx_check_interfaces.sh   # Validation
└── MLX_SCRIPTS_DOCUMENTATION.md  # This file
```

---
**Note**: This is an integrated system. Prefer `mlx_config.sh` for all configuration tasks to ensure consistency and proper parameter management.
