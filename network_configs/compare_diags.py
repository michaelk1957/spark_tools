#!/usr/bin/env python3
"""
compare_diags.py — Compare two diagnostic bundles produced by tailscale_diag.sh
and emit a concise side-by-side report + findings.

USAGE:
  python3 compare_diags.py <diag_dir_A> <diag_dir_B>
  python3 compare_diags.py --help

Expected layout inside each diag dir (subset is fine):
  perf/loadavg.txt
  system/mem.txt
  system/swap.txt
  perf/iostat.txt
  perf/vmstat.txt
  net/ping_peer_*.txt
  net/ping_public_*.txt
  tailscale/status.txt
  tailscale/netcheck.txt
  net/iperf3_*.txt   (optional; created by enhanced auto script)

Output:
  - Prints a human-friendly comparison to stdout
  - Saves the same content to COMPARE_<UTC-ISO>.txt in CWD
"""

import os
import re
import sys
import argparse
from datetime import datetime, timezone

# ------------------ helpers ------------------

def read(path: str) -> str:
    try:
        with open(path, "r", errors="ignore") as f:
            return f.read()
    except Exception:
        return ""

def first_existing(base: str, rels) -> str:
    for r in rels:
        p = os.path.join(base, r)
        if os.path.exists(p):
            return p
    return ""

def find_first(glob_root: str, prefix: str) -> str:
    """Return first file in glob_root whose name starts with prefix."""
    try:
        for name in sorted(os.listdir(glob_root)):
            if name.startswith(prefix):
                return os.path.join(glob_root, name)
    except Exception:
        pass
    return ""

def safe_basename(root: str) -> str:
    b = os.path.basename(os.path.normpath(root))
    # Heuristic: diag_hostname_timestamp
    parts = b.split("_")
    return parts[1] if len(parts) >= 2 else b

def fmt(v, unit=""):
    return "n/a" if v is None else f"{v}{unit}"

def to_float(s: str):
    try:
        return float(s)
    except Exception:
        return None

# ------------------ parsers ------------------

def parse_loadavg(txt: str):
    m = re.search(r"(\d+\.\d+)\s+(\d+\.\d+)\s+(\d+\.\d+)", txt)
    return tuple(float(x) for x in m.groups()) if m else (None, None, None)

def parse_free_h(txt: str):
    mem = {"total": None, "free": None}
    swap = {"total": None, "used": None}
    for line in txt.splitlines():
        low = line.strip().lower()
        if low.startswith("mem:"):
            parts = line.split()
            if len(parts) >= 4:
                mem["total"], mem["free"] = parts[1], parts[3]
        elif low.startswith("swap:"):
            parts = line.split()
            if len(parts) >= 3:
                swap["total"], swap["used"] = parts[1], parts[2]
    return mem, swap

def parse_iostat(txt: str):
    """
    Returns: (max_util_percent, r_await_avg_ms, w_await_avg_ms)
    Works with 'iostat -xm' output; tolerates missing headers.
    """
    max_util = None

    # Try header-based extraction for r_await/w_await averages
    r_vals, w_vals = [], []
    header_cols = None
    for line in txt.splitlines():
        line = line.strip()
        if not line:
            continue
        if "r_await" in line and "w_await" in line and "Device" in line:
            header_cols = re.split(r"\s+", line)
            continue
        if header_cols:
            parts = re.split(r"\s+", line)
            if len(parts) == len(header_cols):
                try:
                    ridx = header_cols.index("r_await")
                    widx = header_cols.index("w_await")
                    r_vals.append(float(parts[ridx]))
                    w_vals.append(float(parts[widx]))
                except Exception:
                    pass

        # %util is usually the last column of device rows; skip headers/summaries
        if line.startswith(("avg-cpu", "Device", "Linux")):
            continue
        cols = re.split(r"\s+", line)
        try:
            util = float(cols[-1])
            max_util = util if max_util is None or util > max_util else max_util
        except Exception:
            continue

    r_avg = round(sum(r_vals) / len(r_vals), 2) if r_vals else None
    w_avg = round(sum(w_vals) / len(w_vals), 2) if w_vals else None
    return max_util, r_avg, w_avg

def parse_vmstat(txt: str):
    """
    Returns last-sample %wa (I/O wait) from 'vmstat 5 5' style output.
    """
    lines = [l for l in txt.splitlines() if l.strip()]
    hdr_i = None
    for i, l in enumerate(lines):
        if re.search(r"\bwa\b", l):
            hdr_i = i
            break
    if hdr_i is None or hdr_i + 1 >= len(lines):
        return None
    hdr = re.split(r"\s+", lines[hdr_i].strip())
    last = re.split(r"\s+", lines[-1].strip())
    try:
        wa_idx = hdr.index("wa")
        return float(last[wa_idx])
    except Exception:
        return None

def parse_ping(txt: str):
    """
    Returns: (loss_percent, avg_ms)
    """
    loss = None
    avg = None
    m1 = re.search(r"(\d+(?:\.\d+)?)%\s*packet loss", txt)
    if m1:
        loss = float(m1.group(1))
    m2 = re.search(r"=\s*([\d\.]+)/([\d\.]+)/([\d\.]+)", txt)
    if m2:
        avg = float(m2.group(2))
    return loss, avg

def parse_ts_status(txt: str):
    """
    Heuristic counts of 'direct' and 'derp' occurrences.
    """
    return (
        len(re.findall(r"\bdirect\b", txt, re.I)),
        len(re.findall(r"\bderp\b", txt, re.I)),
    )

def parse_netcheck(txt: str):
    """
    Extract 'Control: <ms>' and best DERP latency if present.
    """
    control = None
    derp_best = None
    for line in txt.splitlines():
        m = re.search(r"Control:\s*(\d+)\s*ms", line)
        if m:
            control = int(m.group(1))
        m2 = re.search(r"^\s*DERP-[\w-]+:\s*(\d+)\s*ms", line)
        if m2:
            v = int(m2.group(1))
            derp_best = v if derp_best is None or v < derp_best else derp_best
    return control, derp_best

def parse_iperf_file(txt: str):
    """
    Finds the best (max) throughput in Mbits/sec from iperf3 output.
    """
    best = 0.0
    for line in txt.splitlines():
        m = re.search(r"(\d+(?:\.\d+)?)\s*Gbits/sec", line)
        if m:
            best = max(best, float(m.group(1)) * 1000.0)
        m = re.search(r"(\d+(?:\.\d+)?)\s*Mbits/sec", line)
        if m:
            best = max(best, float(m.group(1)))
    return best if best > 0 else None

def load_bundle(root: str):
    out = {}
    out["root"] = root
    out["host"] = safe_basename(root)

    out["load"] = parse_loadavg(read(first_existing(root, ["perf/loadavg.txt"])))
    memtxt = read(first_existing(root, ["system/mem.txt"]))
    out["mem"], out["swap"] = parse_free_h(memtxt)

    out["iostat"] = parse_iostat(read(first_existing(root, ["perf/iostat.txt"])))
    out["vm_wa"] = parse_vmstat(read(first_existing(root, ["perf/vmstat.txt"])))

    # Pings (peer preferred)
    netdir = os.path.join(root, "net")
    peer_ping_file = find_first(netdir, "ping_peer_") if os.path.isdir(netdir) else ""
    out["ping_peer_target"] = os.path.basename(peer_ping_file).replace("ping_peer_", "").replace(".txt", "") if peer_ping_file else None
    out["ping_peer"] = parse_ping(read(peer_ping_file)) if peer_ping_file else (None, None)

    pub_ping = first_existing(root, ["net/ping_public_1.1.1.1.txt", "net/ping_public_8.8.8.8.txt"])
    out["ping_public"] = parse_ping(read(pub_ping)) if pub_ping else (None, None)

    ts_status_txt = read(first_existing(root, ["tailscale/status.txt"]))
    out["ts_routes"] = parse_ts_status(ts_status_txt)

    out["netcheck"] = parse_netcheck(read(first_existing(root, ["tailscale/netcheck.txt"])))

    # iperf (from enhanced auto script)
    out["iperf"] = {
        "local_to_remote": parse_iperf_file(read(os.path.join(netdir, "iperf3_local_to_remote.txt"))) if netdir and os.path.isdir(netdir) else None,
        "local_reverse_from_remote": parse_iperf_file(read(os.path.join(netdir, "iperf3_local_reverse_from_remote.txt"))) if netdir and os.path.isdir(netdir) else None,
        "remote_to_local": parse_iperf_file(read(os.path.join(netdir, "iperf3_remote_to_local.txt"))) if netdir and os.path.isdir(netdir) else None,
        "remote_reverse_from_local": parse_iperf_file(read(os.path.join(netdir, "iperf3_remote_reverse_from_local.txt"))) if netdir and os.path.isdir(netdir) else None,
    }

    return out

# ------------------ report ------------------

def row(buf, label, a, b, w1=28, w2=24, w3=24):
    buf.append(f"{label:<{w1}} {a:<{w2}} {b:<{w3}}")

def load_str(la):
    return " / ".join([fmt(round(x, 2)) for x in la]) if la and la[0] is not None else "n/a"

def compare(a, b) -> str:
    now_utc = datetime.now(timezone.utc)
    buf = []
    hdr = f"=== Diagnostic Comparison ({a['host']}  vs  {b['host']}) @ {now_utc.isoformat(timespec='seconds')} ==="
    buf.append(hdr)

    # CPU Load
    row(buf, "\n[CPU Load avg 1/5/15]", "", "")
    row(buf, "loadavg", load_str(a["load"]), load_str(b["load"]))

    # Memory / Swap
    row(buf, "\n[Memory & Swap]", "", "")
    row(buf, "Mem total", a["mem"]["total"], b["mem"]["total"])
    row(buf, "Mem free", a["mem"]["free"], b["mem"]["free"])
    row(buf, "Swap used (free -h)", a["swap"]["used"] or "n/a", b["swap"]["used"] or "n/a")

    # Disk I/O
    a_mu, a_ra, a_wa = a["iostat"]
    b_mu, b_ra, b_wa = b["iostat"]
    row(buf, "\n[Disk I/O (iostat)]", "", "")
    row(buf, "Max %util (peak)", fmt(a_mu, " %"), fmt(b_mu, " %"))
    row(buf, "r_await avg", fmt(a_ra, " ms"), fmt(b_ra, " ms"))
    row(buf, "w_await avg", fmt(a_wa, " ms"), fmt(b_wa, " ms"))

    # VMSTAT
    row(buf, "\n[CPU I/O wait (vmstat)]", "", "")
    row(buf, "%wa (last sample)", fmt(a["vm_wa"], " %"), fmt(b["vm_wa"], " %"))

    # Network Pings
    row(buf, "\n[Peer Ping (if captured)]", "", "")
    (a_loss, a_avg) = a["ping_peer"]; (b_loss, b_avg) = b["ping_peer"]
    row(buf, "Peer target", a["ping_peer_target"] or "n/a", b["ping_peer_target"] or "n/a")
    row(buf, "Peer loss", fmt(a_loss, " %"), fmt(b_loss, " %"))
    row(buf, "Peer avg RTT", fmt(a_avg, " ms"), fmt(b_avg, " ms"))

    row(buf, "\n[Public Ping (fallback)]", "", "")
    (pa_loss, pa_avg) = a["ping_public"]; (pb_loss, pb_avg) = b["ping_public"]
    row(buf, "Public loss", fmt(pa_loss, " %"), fmt(pb_loss, " %"))
    row(buf, "Public avg RTT", fmt(pa_avg, " ms"), fmt(pb_avg, " ms"))

    # Tailscale
    row(buf, "\n[Tailscale Routing]", "", "")
    row(buf, "status: direct hits", str(a["ts_routes"][0]), str(b["ts_routes"][0]))
    row(buf, "status: DERP hits", str(a["ts_routes"][1]), str(b["ts_routes"][1]))
    (nc_a, derp_a) = a["netcheck"]; (nc_b, derp_b) = b["netcheck"]
    row(buf, "netcheck Control", fmt(nc_a, " ms"), fmt(nc_b, " ms"))
    row(buf, "netcheck best DERP", fmt(derp_a, " ms"), fmt(derp_b, " ms"))

    # iperf summary
    row(buf, "\n[iperf3 Throughput (best observed)]", "", "")
    def best_iperf(d):
        vals = [v for v in d["iperf"].values() if v is not None]
        return max(vals) if vals else None
    row(buf, "Best throughput", fmt(best_iperf(a), " Mbit/s"), fmt(best_iperf(b), " Mbit/s"))

    # Findings
    buf.append("\n=== Findings / Flags ===")
    def flag(label, cond, detail):
        buf.append(f"{'❌' if cond else '✅'} {label}: {detail}")

    # I/O wait
    flag(f"{a['host']} high I/O wait", (a["vm_wa"] or 0) > 10, f"%wa={fmt(a['vm_wa'],' %')}")
    flag(f"{b['host']} high I/O wait", (b["vm_wa"] or 0) > 10, f"%wa={fmt(b['vm_wa'],' %')}")
    # Disk busy
    flag(f"{a['host']} disk busy", (a_mu or 0) > 80, f"max %util={fmt(a_mu,' %')}")
    flag(f"{b['host']} disk busy", (b_mu or 0) > 80, f"max %util={fmt(b_mu,' %')}")
    # Peer ping health
    if a_loss is not None or a_avg is not None:
        flag(f"{a['host']} → peer ping", (a_loss or 0) > 0 or (a_avg or 0) > 50, f"loss={fmt(a_loss,' %')}, avg={fmt(a_avg,' ms')}")
    if b_loss is not None or b_avg is not None:
        flag(f"{b['host']} → peer ping", (b_loss or 0) > 0 or (b_avg or 0) > 50, f"loss={fmt(b_loss,' %')}, avg={fmt(b_avg,' ms')}")
    # DERP usage
    flag(f"{a['host']} uses DERP (check direct path)", a["ts_routes"][1] > 0, f"DERP hits={a['ts_routes'][1]}")
    flag(f"{b['host']} uses DERP (check direct path)", b["ts_routes"][1] > 0, f"DERP hits={b['ts_routes'][1]}")
    # iperf low
    ai = best_iperf(a); bi = best_iperf(b)
    if ai is not None:
        flag(f"{a['host']} iperf throughput", ai < 100, f"{fmt(round(ai,1),' Mbit/s')}")
    if bi is not None:
        flag(f"{b['host']} iperf throughput", bi < 100, f"{fmt(round(bi,1),' Mbit/s')}")

    return "\n".join(buf)

# ------------------ CLI ------------------

def main():
    ap = argparse.ArgumentParser(
        description="Compare two tailscale_diag.sh result folders and print a summary.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    ap.add_argument("diag_a", help="Path to diagnostic folder A")
    ap.add_argument("diag_b", help="Path to diagnostic folder B")
    args = ap.parse_args()

    for p in (args.diag_a, args.diag_b):
        if not os.path.isdir(p):
            print(f"Not a directory: {p}", file=sys.stderr)
            sys.exit(2)

    a = load_bundle(args.diag_a)
    b = load_bundle(args.diag_b)

    report = compare(a, b)
    print(report)

    now_utc = datetime.now(timezone.utc)
    outname = f"COMPARE_{now_utc.strftime('%Y-%m-%dT%H-%M-%SZ')}.txt"
    try:
        with open(outname, "w") as f:
            f.write(report + "\n")
        print(f"\nSaved: {outname}")
    except Exception as e:
        print(f"\nCould not save report: {e}", file=sys.stderr)

if __name__ == "__main__":
    main()

