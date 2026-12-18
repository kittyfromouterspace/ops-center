# Host Swap High

**Symptom:** Swap on a bare-metal host is ≥90% **and host RAM is also ≥90%** (`HostSwapHigh`, B-591 + B-1044). Notify-tier warning — thin memory headroom, not an active outage.

> **If you are here because swap looks full: that is normal and is not the problem.** Skip to [What this signal is](#what-this-signal-is-and-is-not). The memory event worth acting on is `VmOomKilled`, which pages.

## Read this before concluding anything about swap

Swap on these hosts is **zram**: compressed pages held *in RAM*, sized ram/4. A full zram is RAM being **saved**, not headroom being lost. Measured on server4, 2026-08-10:

| | |
|---|---|
| swap "used" | 8.0 GiB of 8.0 GiB — **99.98%** |
| what that actually is | 7.8 GiB of pages compressed to **3.0 GiB** (2.6×) |
| net effect | **~4.8 GiB of RAM saved** |
| MemAvailable | 20 of 63 GiB |
| memory PSI (some avg60) | 0.01 |
| OOM kills in 58 days of uptime | **0** |

`free`, `SwapFree` and `/proc/meminfo` do **not** show that swap is zram, which is why this keeps being re-diagnosed as memory pressure by humans and agents alike. Confirm with:

```bash
ssh -p 22 root@<host_ip> 'swapon --show; \
  awk "{printf \"orig=%.1fG compr=%.1fG ratio=%.1fx\n\", \$1/2^30, \$2/2^30, \$1/\$2}" /sys/block/zram0/mm_stat'
```

**Do not "sweep" or reclaim zram.** `swapoff` decompresses every page back into *uncompressed* RAM — it needs the full uncompressed size free just to run, and costs you the compression saving when it finishes. It is the opposite of relief.

## What this signal is (and is not)

The `:swap` metric is swap **occupancy** (`(SwapTotal − SwapFree) / SwapTotal`), sent on the fusebox bare-metal heartbeat (`Fusebox.HostMetrics`, B-591). It is **not** swap I/O, and on zram it is not pressure either.

**One arm remains:** swap ≥90% **AND** host `host_mem_pct` ≥90% — the one combination parked zram cannot explain.

### The `:climbing` arm was removed (B-1044)

B-591 tried to rescue occupancy by gating on growth (≥10pp over 15 min). That arm fired on **deploy churn** and asserted "active memory pressure" on healthy hosts. Both 2026-08-10 firings:

| host | fired | actually happening | host RAM | outcome |
|---|---|---|---|---|
| server4 | 08:57, +10.2pp | fusebox deploy, new VMs booting | 65.0% | self-resolved in 1 min |
| server5 | 10:07, +14.0pp | ops_center deploy, new VMs booting | 64.2% | self-resolved in 2 min |

A swap starts, new VMs boot, zram absorbs their cold pages, occupancy climbs. There is no percentage-point threshold that separates "deploy" from "trouble", because the distinguishing fact is not in the swap series at all. The arm is gone rather than retuned.

### Where the real signal lives now

| rule | fires on | tier |
|---|---|---|
| **`VmOomKilled`** (B-1044) | a process was **actually** OOM-killed (delta of `cgroup_oom_kill`) | **page** |
| `VmMemoryPressure` (B-150) | PSI memory stall — "is this VM starved" | notify |
| `HostSwapHigh` | swap ≥90% **and** RAM ≥90% | notify |

## Triage — is it benign creep or real pressure?

1. **Correlate with RAM.** Swap-high alone is usually benign; swap-high **plus** high `host_mem_pct` **plus** PSI memory stall (`VmMemoryPressure`, B-150) is real pre-OOM pressure.
   ```bash
   ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> "free -m && cat /proc/pressure/memory"
   ```
   `free -m`: is RAM also near full (low `available`), or is only swap full while RAM has headroom (benign — idle pages parked)?
   `/proc/pressure/memory`: `some avg10` climbing = the host is actively stalling on memory. Near-zero = not thrashing.

2. **Is it climbing or stable?** Compare recent `:swap` metric samples — a rising trend is the concern, a flat line at 99% is usually parked idle pages.
   ```
   query_metrics(metric_type: :swap, start_time: <-1h>, end_time: <now>)   # via MCP
   ```

3. **Who is using memory?**
   ```bash
   ssh -i ~/.ssh/id_ed25519 -p 22 root@<host_ip> \
     "ps -eo pid,rss,comm --sort=-rss | head -15; echo '--- per-VM cgroup ---'; \
      for c in /sys/fs/cgroup/firecracker*/*/memory.current; do echo \"$c $(cat $c)\"; done 2>/dev/null | sort -k2 -n | tail"
   ```

## Resolution

- **Benign (RAM has headroom, PSI ~0, stable):** ack the alert. The parked-swap state is harmless; re-evaluate only if it starts climbing or RAM tightens.
- **Real pressure (RAM full + PSI stalling):** find the hungry workload (per-VM cgroup above). Cap a memory-hungry VM (`Project.memory_mb` / `MEILI_MAX_INDEXING_MEMORY` / indexing queue limit for example_app) or migrate a VM off the host. Adding physical RAM or a larger swap device is the durable fix.
- **A host that has swapped hard and is sluggish:** the pages are already out; a targeted restart of the offending VM (not the host) reclaims its swap. Do not blindly `swapoff -a && swapon -a` on a live serving host — it forces every swapped page back into RAM at once and can OOM.

## Tuning

Knobs in `lib/ops_center/monitoring/rules/host_swap_high.ex`:
- `@swap_threshold` (90.0) — occupancy floor; below it, never a concern.
- `@swap_growth_pp` (10.0) — percentage-point rise over the window that counts as "climbing". Raise it if a normal daily cycle trips it; lower it to catch slower ramps.
- `@growth_window_seconds` (900 / 15 min) — the growth measurement window. Widen it to catch slow leaks, narrow it to react faster to spikes.
- `@mem_threshold` (90.0) — host RAM level at which flat-maxed swap fires anyway (the pre-OOM arm).

The growth arm reads all `:swap` samples in the window (recorded_at-indexed); the RAM arm reads the latest **host** `:memory` row (`is_nil(vm_id)`, so per-VM guest-memory rows are excluded). If the RAM arm is too eager on a host that legitimately runs hot, raise `@mem_threshold` or drop the arm and rely on growth alone.

## Related

- `vm-capacity.md` — per-VM memory pressure (`VmMemoryPressure`, PSI-based, B-150).
- `disk-high.md` — host disk (the sibling `:disk` metric rule).
- B-591 (this signal), B-170 (host_*_pct heartbeat path), B-117 (why guest memory ≠ host cgroup memory for Firecracker).
