# Weft Performance & Memory Analysis

This document records empirical measurements, architectural memory budgets, request latencies, and scaling behavior for Weft (`v0.4.0`, multiplexed `Warp` transport over `Crypt.Reader`/`Crypt.Writer`). It is intended as an engineering reference for capacity planning, diagnosing regressions, and prioritizing future optimizations.

---

## 1. Executive Synthesis

Weft's architecture is designed to run comfortably on constrained Linux hosts (down to **128 MiB / 1 vCPU** micro-VPSs) while scaling cleanly to multi-core build servers:

- **Flagship (`ReleaseSafe` + `smp_allocator`) stays at 10.6–12.0 MiB RSS** under real multi-project deployments on 1–2 vCPU profiles (`atomic`, `tiny`, `small`) and **19.3 MiB RSS** under 6 simultaneous clients / 24 threads (`large`), with zero timeouts or protocol errors.
- **`ReleaseSmall` (`-small`, 1.8 MB static binary) hits 7.1–8.1 MiB RSS** under load on 1-vCPU profiles (`atomic`, `tiny`) and **2.8 MiB idle**, making a `< 10 MiB` daemon budget comfortably achievable on 128 MiB hosts.
- **Memory automatically scales with CPU count**: Zig's `std.heap.smp_allocator` maintains per-CPU 64 KiB slab pools (`index = tid % cpu_count`) that never `munmap` small slabs back to the OS. On a 16-core workstation, slabs warm up across all cores (~15–17 MiB RSS); on a 1-core VPS, `SmpAllocator` allocates only **1** slab set (~7–10 MiB RSS).
- **Supervisors share executable code with the daemon**: Every supervisor executes the same world binary inode (`/var/lib/weft/worlds/weft.<uuid>`). Linux shares all clean `.text` and `.rodata` pages in the page cache across the daemon and every running supervisor, so additional tasks only add private dirty pages (~1–3 MiB PSS in release builds).
- **Cold Nix provisioning is globally serialized during unpacking**: `src/nix/nix.zig` downloads up to `max_nix_downloads` packages in parallel (~100 KiB each), and acquires an exclusive host-wide lock (`/var/lib/weft/nix/nar/.lock`) around NAR decompression. That guarantees **at most one** `xz`/`zstd` unpack (8–24 MiB transient, immediately `munmap`ped afterward) runs across the entire machine at any time — safe even on 128 MiB VPSs. Once cached in `/var/lib/weft/nix/store/`, provisioning uses ~0 extra RAM.

---

## 2. Build Mode Tradeoffs (`ReleaseSafe` vs `ReleaseSmall` vs `Debug`)

| Dimension | `ReleaseSafe` *(Flagship)* | `ReleaseSmall` (`-small`) | `Debug` |
| :--- | :--- | :--- | :--- |
| **Compiler / Allocator** | LLVM `-O2` + `smp_allocator` | LLVM `-Oz` + `smp_allocator` | Self-hosted + `SafeAllocator` |
| **Runtime safety checks** | **Full** (bounds, overflow, alignment, `unreachable`, null/error unwrap) | Stripped (UB on violation) | **Full** + UAF `0x55` poison + 11-frame alloc traces |
| **Crash diagnostics** | Clear panic messages & stack traces | Minimal / stripped | Full traces + immediate UAF detection |
| **Binary / `.text` size** | 22 MB unstripped / **3.86 MiB** `.text` | **1.8 MB** / **1.85 MiB** `.text` | 81 MB / 17.48 MiB `.text` |
| **Daemon RSS (1 vCPU load)** | 10.6 – 11.4 MiB | **7.1 – 8.1 MiB** | 21.8 – 70.9 MiB |
| **Daemon RSS (all cores, 6 clients)** | 19.3 MiB | **18.6 MiB** | 78.8 MiB |
| **Compressed push speed (7.7 MB Rust src)** | **4.8 – 6.4 MB/s** | 1.7 – 2.7 MB/s | 3.8 MB/s |

### Which build to choose
- **Default / Production (`ReleaseSafe`)**: Best overall choice. For a root daemon parsing network frames and managing namespaces/filesystems, keeping Zig's runtime safety checks prevents silent memory corruption and gives actionable crash logs — while running **2–3× faster** on encrypted/compressed transfers than `ReleaseSmall` (LLVM `-O2` vectorizes `XChaCha20` and `zstd`, whereas `-Oz` does not). At high concurrency (`large`), `ReleaseSafe` and `ReleaseSmall` converge around ~18.6–19.3 MiB RSS because `SmpAllocator` slabs outweigh `.text` size.
- **128–256 MiB Micro-VPS (`ReleaseSmall` / `-small`)**: Worth using when every megabyte matters. Saves ~3.3–3.5 MiB of RSS on 1-vCPU hosts (`7.1 MiB` vs `10.6 MiB` on `atomic`) and shrinks disk footprint to 1.8 MB. Tradeoff: ~2–3× slower compressed transfers and no runtime safety checks.
- **Local Development / Bug Hunting (`Debug`)**: **Do not use in production.** `SafeAllocator` retains metadata and 11-frame stack traces, pushing RSS to **22–79 MiB** under load. Use `Debug` specifically to catch use-after-free bugs (poisoned with `0x55` / `UUUU`) and fast non-LLVM rebuilds (~10s vs ~3m).

---

## 3. Scaling Across Host Tiers (`Scale` Profiles)

| Profile | Target Host | `max_workers` | `max_clients` | `queue_size` | `max_nix_downloads` | `compress` | `decompress` |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `atomic` | 128 MiB RAM, 1 vCPU (micro VPS / Pi) | `2` | `2` | `2` | `1` | `false` | `false` |
| `tiny` | 256–512 MiB RAM, 1 vCPU (budget VPS) | `4` | `4` | `4` | `2` | `false` | `true` |
| `small` *(default)* | 1–4 GiB RAM, 2–4 vCPU (standard VPS) | `8` | `8` | `4` | `4` | `false` | `true` |
| `large` | 8+ GiB RAM, 4+ vCPU (build / dedicated) | `32` | `32` | `8` | `6` | `true` | `true` |

### How each knob scales RAM & performance
- **`max_clients` (= max `Warp` sessions)**: Each persistent client connection costs **~65–85 KiB idle** (2 × 4 KiB raw I/O buffers + 2 × 16 KiB `Crypt` chunk buffers + `Warp` port table + 1 reader thread). Excess clients block cleanly in the TCP accept queue until a slot frees.
- **`max_workers` (global concurrent RPC handlers + per-client `Warp` zocket limit)**:
  - Small RPCs (`artifact_has`, `task_spawn`, `task_poll`, `task_kill`): ~25–45 KiB transient.
  - Live `weft remote monitor` (`system_stats`): ~85 KiB (64 KiB serialize buffer + 1 sleeping thread).
  - Active bulk transfers (`artifact`/`cache` push/pull): **128–256 KiB** (`Pressor` + transfer buffers) + up to `queue_size × 64 KiB` in-flight in `Warp`.
  - Internally, the daemon allocates `max(4, max_workers * 2)` `Warp` port slots (~240 B each) so rapid client `.close` → `.open` reuse never races with handler teardown.
- **`queue_size` (per-zocket credit window)**:
  - Costs **0 bytes of payload RAM** when idle and for small RPCs; only active bulk transfers fill it (up to `queue_size × 64 KiB` transiently).
  - Directly controls WAN throughput: `max_throughput ≈ (queue_size × 64 KiB) / RTT`. Dropping `queue_size` to `1` caps a 50 ms WAN link at ~1.28 MB/s; `4` pipelines smoothly (~5+ MB/s at 50 ms RTT); `8` suits high-bandwidth/high-latency build links.
- **`max_nix_downloads`**: Bounds concurrent Nix package fetches per supervisor (~100 KiB per download); NAR decompression itself is globally serialized via `/var/lib/weft/nix/nar/.lock`.
- **`compress` / `decompress`**: Adds ~64–128 KiB per active transfer plus CPU time; disabled on `atomic` to protect 128 MiB / 1 vCPU hosts, enabled for inbound (`decompress`) on `tiny`/`small`, and bidirectional on `large`.

---

## 4. Component-by-Component Memory Breakdown

### Daemon Baseline
- Executable `.text` + `.data`: demand-paged on first use (3.86 MiB max in `ReleaseSafe`, 1.85 MiB max in `ReleaseSmall`).
- `StatsServer` 1,000-sample ring buffer (`history_capacity = 1000`): ~250–500 KiB once full (~33 min uptime).
- Base threads (main, `runClientServer`, `runSystemServer`, `StatsServer.run`): 4 threads, ~200 KiB touched stack (`2 MiB` virtual stack cap per thread in `std.Io.Threaded`).
- **`SmpAllocator` warm slabs**: ~0.5–1 MiB on 1 vCPU; ~6–10 MiB on 16-core hosts under heavy multi-thread load (reused across requests, plateaus without leaking).

### Supervisors (`supervise` → `init` → `spawn`)
- Measured live supervisor RSS:
  - `ReleaseSmall`: **1.1 – 6.6 MiB RSS** (1.1–2.6 MiB for lightweight services like PostgreSQL and frontend builds; 5.6–6.6 MiB for Rust builds with larger specs/logs).
  - `ReleaseSafe`: **2.5 – 7.0 MiB RSS**.
  - `Debug`: **9.5 – 13.2 MiB RSS**.
- Because every supervisor executes the same world binary inode as the daemon, **1.8–3.8 MiB of that RSS is shared read-only `.text`** counted in every process's RSS but stored only **once** in physical RAM. Actual incremental RAM (PSS) per idle/running supervisor is roughly **~0.5–3 MiB**.

### Nix Provisioning & NAR Unpacking (Code Audit)
Audited from `src/nix/nix.zig`, `src/nix/NarUnpacker.zig`, and `src/supervisor/supervise/pkgs.zig`:
- **Warm store** (packages already in `/var/lib/weft/nix/store/`): ~0 extra RAM (fast directory existence check).
- **Cold download phase** (per concurrent package, up to `scale.max_nix_downloads`):
  - HTTP `redirect_buf` (8 KiB) + `transfer_buf` (4 KiB) + file write buffer (16 KiB) + `std.http.Client` TLS buffers (~32–64 KiB) ≈ **~80–100 KiB** per download.
- **Cold NAR unpack phase** (`src/nix/nix.zig:412-451` + `NarUnpacker.zig:40-44`):
  - Guarded by an **exclusive host-wide lock** (`/var/lib/weft/nix/nar/.lock`), so at most **1** NAR unpack runs across all supervisors and download workers simultaneously.
  - `NarUnpacker`: `tok_buf` (4 KiB) + `copy_buf` (64 KiB) + `path_buf` (4 KiB) = **72 KiB**.
  - `zstd` NAR: `default_window_len + block_size_max` = **~8.13 MiB** transient.
  - `xz` NAR (most of `cache.nixos.org`): `xz_buf` (**8 MiB**) + LZMA2 dictionary (**8–16 MiB**) = **~16–24 MiB** transient.
- **Peak transient RAM**: **~16–24 MiB** (1 active unpack) + `max_nix_downloads × ~100 KiB` (parallel downloads), freed immediately via `page_allocator` `munmap` once unpacked. Configurable via `scale.max_nix_downloads` (`1` on `atomic`, `2` on `tiny`, `4` on `small`, `6` on `large`).

### Weft CLI Client (`weft do`, `weft remote monitor`)
- `weft remote monitor`: **2.5 – 4.7 MiB RSS** (2 threads, single persistent `Warp` + 64 KiB receive buffer).
- `weft do` (active deployment): **3.3 – 8.9 MiB RSS** (3–6 threads, single persistent `Warp` per remote + 64 KiB poll/transfer buffers).

---

## 5. Request Latency & Optimization Opportunities

### Observed Request Latencies (localhost, `Crypt.stream_chunk_size = 16 KiB`, 50 ms `task_spawn` poll)
- **`artifact_has`**: **0.2 – 0.7 ms** warm (tens of ms on cold first request when `.text` pages fault in).
- **`artifact_push`**:
  - Small (`94 KB`, static site): **~260 ms** (down from ~430 ms at 4 KiB chunks)
  - Medium (`1.0 MB`, web app, compressed): **~1.0 s** (`1.0 MB/s`, up from `889 KB/s`)
  - Large / many small files (`5.1 MB`, JS/TS frontend, compressed): **~4.4 s** (`1.2 MB/s`)
  - Large / fewer files (`7.7 MB`, Rust backend, compressed): **1.2 – 1.6 s** (`4.8 – 6.4 MB/s`)
- **`artifact_pull`**: `381 KB` (static site build): **~305 ms** compressed; **635 KB/s** uncompressed on `atomic` (up from `543 KB/s`).
- **`task_spawn`**: **140 – 250 ms** end-to-end (down ~5–8× from 1.0–1.28 s after switching `src/daemon/handler/task.zig` from 1 s to 50 ms polling).

### Highest-Leverage Next Optimizations
1. **`Packer` small-file throughput**: Moving `Crypt.stream_chunk_size` from 4 KiB to 16 KiB sped up small/medium transfers (+12–17%) and cut AEAD framing overhead 4×, while the 5.1 MB many-small-file JS/TS frontend stayed at `1.2 MB/s`. That confirms small-file trees are bottlenecked by per-file `open`/`stat`/`read`/`close` syscalls and `zstd` compression in `Packer`, not `Crypt` framing.
2. **Daemon RSS on large multi-core hosts**: `SmpAllocator` is fast and leaks nothing, but keeps per-CPU 64 KiB slabs warm permanently (including the 16 KiB size class for `Crypt` buffers, pushing `large` post-load RSS from 17.2 MiB to 19.3 MiB). If lower post-burst idle RSS is ever desired on multi-core hosts, allocating transient 16–64 KiB buffers (`StatsServer.send_buffer`, `transfer` buffers) from `std.heap.page_allocator` ensures immediate `munmap` back to the OS.

---

## 6. Empirical Benchmark Data (12-Case Matrix)

Measured on an `x86_64` Linux workstation using representative multi-project workloads (static site build, PostgreSQL service, Rust backend, JS/TS frontends, Flutter web app, plus concurrent `weft remote monitor` clients). All 12 cases passed with **0 `SpawnTimedout`**, **0 `Out of order packet`**, and **0 `EndOfStream`** errors.

### `ReleaseSafe` (Flagship — 3.86 MiB `.text`, `smp_allocator`, 16 KiB `Crypt` chunks, 50 ms `task_spawn` poll)

| Profile | CPU Pin | Idle RSS (threads) | After Monitor | Post-Load + 10 Reconn RSS (threads) | Live Supervisor RSS | Observed Transfer Speeds |
| :--- | :--- | :---: | :---: | :---: | :--- | :--- |
| `atomic` | `0` (1 vCPU) | 5.3 MiB (4) | 6.6 MiB (7) | **10.6 MiB** (11) | 2.5 MiB | 94 KB push 142 KB/s (uncomp); 381 KB pull **635 KB/s** |
| `tiny` | `0` (1 vCPU) | 5.4 MiB (4) | 6.7 MiB (7) | **11.4 MiB** (14) | 2.6, 3.0 MiB | 5.1 MB frontend 1.2 MB/s; 55 KB proto 138 KB/s |
| `small` | `0,1` (2 vCPU) | 3.4 MiB (4) | 6.6 MiB (7) | **12.0 MiB** (16) | 3.0, 3.9, 4.3 MiB | 7.7 MB backend **4.8 MB/s**; 5.1 MB frontend 1.2 MB/s |
| `large` | all cores | 3.4 MiB (4) | 6.8 MiB (7) | **19.3 MiB** (24) | 2.5, 2.6, 2.8, 3.1, 7.1 MiB | 7.7 MB backend 3.8 MB/s (under 4× load); 5.1 MB frontend 1.2 MB/s; 1.0 MB web **1.0 MB/s**; 2.3 MB app 588 KB/s |

### `ReleaseSmall` (`-small` — 1.85 MiB `.text`, `smp_allocator`)

| Profile | CPU Pin | Idle RSS (threads) | After Monitor | Post-Load + 10 Reconn RSS (threads) | Live Supervisor RSS | Observed Transfer Speeds |
| :--- | :--- | :---: | :---: | :---: | :--- | :--- |
| `atomic` | `0` (1 vCPU) | **2.8 MiB** (4) | 3.9 MiB (7) | **7.1 MiB** (11) | 1.1 – 5.6 MiB | 94 KB push 230 KB/s; 381 KB pull 476 KB/s |
| `tiny` | `0` (1 vCPU) | **2.8 MiB** (4) | 5.7 MiB (7) | **8.1 MiB** (14) | 1.4 – 5.6 MiB | 5.1 MB frontend 769 KB/s |
| `small` | `0,1` (2 vCPU) | **2.8 MiB** (4) | 5.9 MiB (7) | **10.9 MiB** (16) | 1.4, 2.6, 4.0, 6.6 MiB | 7.7 MB backend 2.7 MB/s; 5.1 MB frontend 748 KB/s |
| `large` | all cores | 4.8 MiB (4) | 5.9 MiB (7) | **18.6 MiB** (26) | 2.1, 2.1, 2.4, 2.6, 6.5 MiB | 7.7 MB backend 1.7 MB/s; 5.1 MB frontend 686 KB/s; 1.0 MB web 533 KB/s; 2.3 MB app 406 KB/s |

### `Debug` (Self-hosted — 17.48 MiB `.text`, `SafeAllocator`)

| Profile | CPU Pin | Idle RSS (threads) | After Monitor | Post-Load + 10 Reconn RSS (threads) | Live Supervisor RSS | Observed Transfer Speeds |
| :--- | :--- | :---: | :---: | :---: | :--- | :--- |
| `atomic` | `0` (1 vCPU) | 11.1 MiB (4) | 13.8 MiB (7) | **70.9 MiB** (11) | 9.5, 9.8 MiB | 94 KB push (1.2s) |
| `tiny` | `0` (1 vCPU) | 12.7 MiB (4) | 15.4 MiB (7) | **21.8 MiB** (14) | 9.9, 10.0 MiB | 5.1 MB frontend 704 KB/s; 55 KB proto 138 KB/s |
| `small` | `0,1` (2 vCPU) | 11.3 MiB (4) | 15.9 MiB (7) | **22.4 MiB** (15) | 9.8, 10.3, 13.2 MiB | 7.7 MB backend (2.8s) |
| `large` | all cores | 11.1 MiB (4) | 13.8 MiB (7) | **78.8 MiB** (24) | 9.5, 9.9, 10.0, 11.9, 12.7 MiB | 7.7 MB backend 3.8 MB/s; 5.1 MB frontend 1.0 MB/s; 2.3 MB app 619 KB/s |
