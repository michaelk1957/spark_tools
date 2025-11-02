#!/usr/bin/env python3
"""
iperf3 JSON Results Analyzer

Parses iperf3 JSON output files from parallel streams and generates
a comprehensive performance summary table with aggregated throughput
and CPU utilization data.
"""

import json
import glob
import os
import sys
from typing import Dict, List, Tuple


def parse_iperf_json(filepath: str) -> Dict:
    """Parse a single iperf3 JSON file and extract key metrics."""
    try:
        with open(filepath, 'r') as f:
            data = json.load(f)
        
        # Extract basic info
        stream_info = {
            'file': os.path.basename(filepath),
            'local_host': data['start']['connected'][0]['local_host'],
            'remote_host': data['start']['connected'][0]['remote_host'],
            'remote_port': data['start']['connected'][0]['remote_port'],
            'duration': data['start']['test_start']['duration'],
            'tcp_mss': data['start']['tcp_mss_default'],
            'bidir': data['start']['test_start']['bidir'] == 1
        }
        
        # Extract throughput data
        end_data = data['end']
        
        # Upload (sent) throughput in bits/sec
        upload_bps = end_data['sum_sent']['bits_per_second']
        upload_gbps = upload_bps / 1e9
        
        # Download (received reverse) throughput in bits/sec (if bidirectional)
        download_bps = 0
        download_gbps = 0
        if stream_info['bidir'] and 'sum_sent_bidir_reverse' in end_data:
            download_bps = end_data['sum_sent_bidir_reverse']['bits_per_second']
            download_gbps = download_bps / 1e9
        
        # Total throughput
        total_gbps = upload_gbps + download_gbps
        
        # CPU utilization
        cpu_data = end_data.get('cpu_utilization_percent', {})
        host_cpu = cpu_data.get('host_total', 0)
        remote_cpu = cpu_data.get('remote_total', 0)
        
        # Retransmissions
        upload_retrans = end_data['sum_sent'].get('retransmits', 0)
        download_retrans = 0
        if 'sum_sent_bidir_reverse' in end_data:
            download_retrans = end_data['sum_sent_bidir_reverse'].get('retransmits', 0)
        
        return {
            **stream_info,
            'upload_gbps': upload_gbps,
            'download_gbps': download_gbps,
            'total_gbps': total_gbps,
            'host_cpu_percent': host_cpu,
            'remote_cpu_percent': remote_cpu,
            'upload_retrans': upload_retrans,
            'download_retrans': download_retrans,
            'total_retrans': upload_retrans + download_retrans
        }
        
    except Exception as e:
        print(f"Error parsing {filepath}: {e}", file=sys.stderr)
        return None


def format_number(value: float, decimals: int = 2) -> str:
    """Format number with specified decimal places."""
    return f"{value:.{decimals}f}"


def analyze_iperf_results(pattern: str = "iperf3_stream_*.json") -> None:
    """Analyze all iperf3 JSON files and generate summary report."""
    
    # Find all matching files
    files = sorted(glob.glob(pattern))
    if not files:
        print(f"No files found matching pattern: {pattern}")
        return
    
    print(f"Found {len(files)} iperf3 result files")
    print("=" * 80)
    
    # Parse all files
    results = []
    for filepath in files:
        result = parse_iperf_json(filepath)
        if result:
            results.append(result)
    
    if not results:
        print("No valid results found!")
        return
    
    # Sort by stream number (extract from filename)
    results.sort(key=lambda x: int(x['file'].split('_')[-1].split('.')[0]))
    
    # Generate per-stream table
    print("\n📊 PER-STREAM PERFORMANCE")
    print("=" * 120)
    
    headers = ["Stream", "Port", "Upload", "Download", "Total", "Host CPU", "Remote CPU", "Retrans"]
    units =   ["#",      "",     "Gbps",   "Gbps",     "Gbps",  "%",        "%",          "#"]
    
    # Print headers
    print(f"{'Stream':<8} {'Port':<6} {'Upload':<8} {'Download':<10} {'Total':<8} {'Host CPU':<10} {'Remote CPU':<12} {'Retrans':<8}")
    print(f"{'#':<8} {'':<6} {'Gbps':<8} {'Gbps':<10} {'Gbps':<8} {'%':<10} {'%':<12} {'#':<8}")
    print("-" * 120)
    
    # Print per-stream results
    for i, result in enumerate(results):
        stream_num = result['file'].split('_')[-1].split('.')[0]
        print(f"{stream_num:<8} "
              f"{result['remote_port']:<6} "
              f"{format_number(result['upload_gbps']):<8} "
              f"{format_number(result['download_gbps']):<10} "
              f"{format_number(result['total_gbps']):<8} "
              f"{format_number(result['host_cpu_percent']):<10} "
              f"{format_number(result['remote_cpu_percent']):<12} "
              f"{result['total_retrans']:<8}")
    
    # Calculate aggregated statistics
    total_upload = sum(r['upload_gbps'] for r in results)
    total_download = sum(r['download_gbps'] for r in results)
    total_combined = total_upload + total_download
    
    avg_host_cpu = sum(r['host_cpu_percent'] for r in results) / len(results)
    avg_remote_cpu = sum(r['remote_cpu_percent'] for r in results) / len(results)
    
    total_retrans = sum(r['total_retrans'] for r in results)
    
    # Print separator and totals
    print("-" * 120)
    print(f"{'TOTAL':<8} "
          f"{'':<6} "
          f"{format_number(total_upload):<8} "
          f"{format_number(total_download):<10} "
          f"{format_number(total_combined):<8} "
          f"{format_number(avg_host_cpu):<10} "
          f"{format_number(avg_remote_cpu):<12} "
          f"{total_retrans:<8}")
    
    # Summary section
    print("\n🚀 PERFORMANCE SUMMARY")
    print("=" * 60)
    
    sample = results[0]  # Use first result for connection info
    print(f"Connection:     {sample['local_host']} → {sample['remote_host']}")
    print(f"Test Duration:  {sample['duration']} seconds")
    print(f"Stream Count:   {len(results)} parallel streams")
    print(f"Bidirectional:  {'Yes' if sample['bidir'] else 'No'}")
    print(f"TCP MSS:        {sample['tcp_mss']} bytes")
    print()
    
    print(f"📈 THROUGHPUT RESULTS:")
    print(f"  • Upload Total:     {format_number(total_upload, 1)} Gbps")
    print(f"  • Download Total:   {format_number(total_download, 1)} Gbps")
    print(f"  • Combined Total:   {format_number(total_combined, 1)} Gbps")
    print(f"  • Per-Stream Avg:   {format_number(total_combined/len(results), 1)} Gbps")
    print()
    
    print(f"💻 CPU UTILIZATION:")
    print(f"  • Host Average:     {format_number(avg_host_cpu, 1)}%")
    print(f"  • Remote Average:   {format_number(avg_remote_cpu, 1)}%")
    print()
    
    print(f"🔄 RELIABILITY:")
    print(f"  • Total Retransmits: {total_retrans:,}")
    print(f"  • Retrans Rate:      {format_number(total_retrans/len(results), 1)} per stream")
    
    # Efficiency metrics
    if avg_host_cpu > 0:
        host_efficiency = total_combined / avg_host_cpu
        print(f"  • Host Efficiency:   {format_number(host_efficiency, 1)} Gbps per 1% CPU")
    
    if avg_remote_cpu > 0:
        remote_efficiency = total_combined / avg_remote_cpu
        print(f"  • Remote Efficiency: {format_number(remote_efficiency, 1)} Gbps per 1% CPU")


if __name__ == "__main__":
    if len(sys.argv) > 1:
        pattern = sys.argv[1]
    else:
        pattern = "iperf3_stream_*.json"
    
    analyze_iperf_results(pattern)
