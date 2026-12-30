# Changelog

## v0.4.0

- Load the default mode from the project's configuration first mode.
- **Built-in Cache Plugin (`builtin.cache`)**:
  - Added `src/plugins/Cache.zig` (registered in `src/plugins.zig`) with comma-composable presets (`cargo`, `sccache`, `rustup`, `bun`, `npm`, `pub`, `gradle`, `zig`, `go`, `uv`, `pip`, and `dir:<name>`).
  - Supports shared `MOUNT_ATTR_IDMAP` pools (`@shared` default or named `@<pool>`, stored `0700 root:root` under `/var/lib/weft/plugin/builtin.cache/state/<pool>/<bucket>` and gated by `config.allow`) and `@private` per-workspace `.read_write` caches, plus `weft plugin cache stats|clear [target]`.
- **Environment `mounts`, `paths`, `namespace.vars_from` & ID-Mapped `.shared` Mounts**:
  - Moved `tune.io.mount` to `env.mounts` (on both `.environments` and `.pipelines`) with a new `.shared` mode using kernel `MOUNT_ATTR_IDMAP` bind mounts (`src/supervisor/mount.zig`) mapping on-disk `0:0` to each workspace's UID/GID.
  - Added `env.paths` and `Scope.Links.{vars_from, paths, mounts}` (`src/domain/Scope.zig`, `src/domain/Weft.zig`, `src/domain/Task.zig`) so environments and pipelines can merge plugin-supplied `PATH` entries, mounts, and bulk-imported plugin namespace variables (with explicit `.namespace.vars` taking precedence).
  - Added configurable `uid_start: u32 = 60000` to `DaemonInstall.Config` (`Workspace.initUidCounter` seeds `/var/lib/weft/workspace/uid` only when missing/empty).
- **Bidirectional Plugin IPC & Crash-Safe `AtomicDir` GC**:
  - Enabled plugins to call back into the daemon over their existing `Warp` session (`handler.serveWarp` in `src/daemon/handler.zig`, synthetic `@plugin.<name>` client identity in `src/daemon/ClientManager.zig`, and `plugin.Context.{connect, defaultWorkspace, taskSpawn, taskPoll, taskKill}` in `src/plugin.zig`).
  - Added `.atomic.lock` shared/exclusive GC in `util/race.zig` so `AtomicDir` creation opportunistically reaps orphaned `.*.tmp.*` and `.*.bak.*` staging directories without racing concurrent writers.

- **Plugin System (`Scope`, `Task.Plan`, `weft plugin`)**:
  - Added daemon-side plugin hosting (`src/daemon/PluginManager.zig`, `src/plugin.zig`) loading executables from `/var/lib/weft/plugin/<name>/run` (supporting dot-namespaced names like `builtin.port`) over multiplexed `Warp` stdio sessions, passing `<name>` and `<world_uuid>` so built-in plugins run against the daemon's active world binary and shut down gracefully on `SIGTERM` via `EventFd`.
  - Added `Scope` (`src/domain/Scope.zig`) with typed `Namespace` (`vars`, `pkgs`, `artifacts`), `Ref` (`"<ns>.<key>"` / `".<key>"`), and `Links` (`.namespace` bindings) for deterministic, interpolation-free plugin composition.
  - Added top-level `.calls` definitions (`<plugin>:<spec>`, `.vars`, `.artifacts`, and `.namespace.vars`) referenced explicitly via `.env.namespace` (`calls`, `vars`, `pkgs`) on `Weft.Env` and `Pipeline.env` (with `<mode>:` filtering and `.VAR = null` inheritance across `.environments`).
  - Split client-to-daemon `Task.Plan` from concrete on-disk/supervisor `Task.Spec`: the client flattens environments, deduplicates shared `.calls`, collapses `.<key>` and `.VAR = null` variable links, and validates cycles/call ordering/artifacts in `weft check`; the daemon evaluates `plan.calls` sequentially into `Scope` and materializes a concrete `Task.Spec` before `notify_task_spawn` and `writeSpec`.
  - Added built-in plugin CLI registration (`src/plugins.zig`) under `weft plugin <name> run|install` (dropping `uninstall` in favor of removing `/var/lib/weft/plugin/<name>`) while allowing plugins to declare custom `argz` subcommands.
- **Built-in Port Plugin (`builtin.port`)**:
  - Added `src/plugins/Port.zig` with a single unified call format `builtin.port[:[[<ws>].][@]<name>]` (`builtin.port` for ephemeral task-scoped ports, `<name>` for persistent private ports, `.<name>` for persistent exposed ports, `<ws>.<name>` for read-only cross-workspace lookups, and `@` prefix on any local name (`@<name>`, `.@<name>`) or fixed port (`@<port>`) for zero-downtime TCP proxying with optional `.vars.host` / `.vars.target_host` and `Task.pollStatus` swap watching).
  - Stores allocations, bindings, and proxies in `state/state.zoto` guarded by `.lock` and `domain.writeFileAtomic` (no in-memory state — arena-loaded per call), automatically reaping dead allocations and restoring/promoting live proxies on plugin or daemon restart; exposes `weft plugin port state` to inspect state.
  - Added `/etc/weft/plugin/builtin.port/config.zon` configuration (`ports`, `queue_size`, `port_min`, `port_max`, `default_host`, `grace_period_s`) and plugin reload RPC (`PluginManager.reload` / `reloadAll` invoked on `weft daemon reload`, handled via `reload` in `src/plugin.zig`).
  - Added `examples/port-test/` demonstrating ephemeral, named, and zero-downtime proxied rollouts.
- **Built-in Secrets Plugin (`builtin.secrets`)**:
  - Added `src/plugins/Secrets.zig` (registered in `src/plugins.zig`) for workspace-scoped secret storage under `/var/lib/weft/plugin/builtin.secrets/state/<workspace>/<name>` (atomic `0600` files, max 32 KiB) and `/etc/weft/plugin/builtin.secrets/config.zon`.
  - Exposes `builtin.secrets:get:<name>[,<name>...]` for injecting workspace secrets into task environments and `weft plugin secrets get|set|list` CLI commands (reading stdin when `value` is omitted).
- **Descriptive Wire Errors (`proto.Rm` & `ErrorMessage`)**:
  - Replaced bare `proto.R(T)` error-union wire replies with `proto.Rm(T)` (`ok: T` / `err: ErrorMessage { name, desc }`) across daemon handlers (`task`, `artifact`, `cache`), plugins (`call`, `reload`), supervisor RPC (`weft supervised`), and clients (`runner`, `cmd_task`, `cmd_env`, `Fetcher`, `transfer`, `cmd_zoto`), logging descriptive errors on both ends and displaying them directly in client output and TUI failure messages.
- **Task Logs, Target Resolution & Remote Monitoring**:
  - Added build-stamped `weft version` output (`v<version>.<mode>+<commit> from <build_time>`).
  - Compacted `wgraph` timestamps from `YYYY-MM-DD HH:MM:SS` to `MMDD-HH:MM:SS`, included daemon version and world UUID in `weft remote monitor` and `weft task monitor`, added persistent `proto.task.poll.Info` (`include_info`), and expanded `weft remote monitor` active tasks to a two-line view showing mode, uptime, timeout, world, RAM, PIDs, and CPU time.
  - Fixed `weft task logs` hanging indefinitely on `.not_found` (now exits immediately with `TaskNotFound` and logs the resolved `remote.pipeline`, `workspace`, and `deployment`).
  - Added `-follow` (default `true`; pass `--no-follow` to drain existing logs and exit) and lowered live-follow polling to `250ms`; replaced legacy `{ remote.pipeline` stdout wrappers with clean raw log bytes when piped and a styled header/footer on interactive TTYs.
  - Improved `weft task` (`logs`, `kill`, `monitor`) target resolution: omitting `-deployment` now scans `weft/do/` newest-first for the latest deployment containing the requested pipeline, and remote inference also checks `targets` and `failed`.
  - Changed `weft remote monitor -from` default from `earliest` to `now`.
- **Multiplexed Transport (`Warp.zig`) & Layered Encryption (`Crypt.Reader` / `Crypt.Writer`)**:
  - Added `util/Warp.zig`, a raw multiplexed stream transport (`Warp` + `Zocket`) with packed 64-bit headers, generation-tagged port reuse, credit-based per-port flow control (`.credit` frames preventing reader-loop head-of-line deadlocks), and clean disconnect/EOF propagation (`shutdown`).
  - Added `Crypt.Reader` and `Crypt.Writer` (`std.Io.Reader` / `std.Io.Writer` adapters in `src/wire/Crypt.zig`) encrypting XChaCha20-Poly1305 chunks underneath `Warp`, keeping `Warp` encryption-agnostic while authenticating and encrypting all multiplexed streams with a single handshake per remote.
  - Migrated `src/wire/Connection.zig` to wrap `Warp.Zocket`, and updated `src/client/Client.zig` (`Client.Manager`) to persist one multiplexed `Warp` session per remote (for both `.ip` and `.stdio` transports) and evict dead sessions on transport errors so monitor and poll streams cleanly reconnect.
  - Migrated `src/daemon/handler.zig`, `src/daemon/Daemon.zig`, `src/daemon/StatsServer.zig`, and `src/client/cmd_remote.zig` so each client connection multiplexes concurrent request zockets and streams `weft remote monitor` (`system_stats`) encrypted over a `Zocket` instead of hijacking raw TCP streams.
  - Added `max_clients`, `queue_size`, and `max_nix_downloads` to `DaemonInstall.Scale` (negotiated during `ServerChallenge` and passed to task supervisors), separated client connection permits from active worker permits, switched release builds (`ReleaseSafe`/`ReleaseFast`/`ReleaseSmall`) to `std.heap.smp_allocator` (keeping `SafeAllocator` for `Debug`), and lowered `std.Io.Threaded` stack size from 10 MiB to 2 MiB.
- **Daemon, Supervisor & Runner Reliability**:
  - Added `allow_public_bind` to `builtin.port` configuration (`config.zon`) and preserved the configured daemon port across `weft daemon install` reinstalls.
  - Refactored Nix provisioning into a 2-phase topological closure resolver (`resolveClosure`) with a fixed worker pool and streaming SHA-256 / size NAR verification before atomic rename.
  - Hardened the wire protocol and `zoto` serialization: transcript-bound Ed25519 + X25519 handshake with HKDF-SHA256 directional XChaCha20-Poly1305 keys, authenticated chunk AAD and EOF framing, strict `Nonce.fromBytes` counter validation, compile-time rejection of `anyerror` in `zoto`, removal of unsafe zero-copy non-`u8` slice casts, and `proto.task.poll.Logs.more` widened to `u64`.
  - Added `flock`-based supervisor liveness detection, clean task directory wipe on `task_spawn`, `task_spawn` confirmation before polling in `runner.zig`, and active/completed task reconciliation in `weft resume`.
  - Added graceful daemon signal handling via `EventFd`, mounted the active world binary directly into task sandboxes instead of resolving `/proc/self/exe`, skipped `PR_SET_PDEATHSIG` for `daemon` and `supervisor supervise`, enabled `scp -C` in `weft remote install`, and improved OpenRC service logging (`/var/log/weft.log`) and pidfile-based stop.
  - Improved `zoto` type safety by deriving error return unions from `zotoFrom` and `zotoTo`.

## v0.3.0

- **Converted weft to camel case.**

- **`weft key` Subcommands**:
  - Turned `weft key` into a subcommand group: `weft key pub [path]` (public key, formerly plain `weft key`), `weft key priv [path]` (private key), and `weft key gen` (generate a new Ed25519 seed). `path` may be a seed key file or `-` for `stdin`.
  - Added `Identity.private_key()` and `private_length` in `src/wire/Identity.zig`, and an optional `-Dllvm` build flag in `build.zig`.
- **Directory-Based Capability Authorization (`/etc/weft/clients/`)**:
  - Replaced `/etc/weft/keys` (and `/etc/weft/clients.zoto`) with a filesystem-backed client store under `/etc/weft/clients/<name>/` (`key`, `daemon/<perm>`, and `<workspace_pattern>/<perm>` empty marker files), managed by `ClientManager` (`src/daemon/ClientManager.zig`).
  - Added `Compermit` (`src/util/compermit.zig`) bitpack permission sets with directory serialization (`read_dir` / `write_dir`), built-in templates, and `+`/`-` spec modifiers (`read+task_spawn`, `sudo-task_kill`, `+monitor`, `-cache_push`):
    - **Workspace permissions (`Workspace.Permissions`)**: `task_spawn`, `task_kill` (also enforced for `sibling.then = .kill`), `task_logs`, `task_monitor`, `task_restart` (enforced for `restart = true`), `artifact_push`, `artifact_pull`, `cache_push`, `cache_pull`, `create` (templates: `none`, `all`, `read`, `deploy`, `monitor`, `sudo`).
    - **Daemon permissions (`Daemon.Permissions`)**: `monitor` (re-checked live on open `StatsServer` streams), `workspace`, `workspace_system`, `host_mount` (enforced for absolute host paths in `tune.io.mount`) (templates: `none`, `all`, `monitor`, `sudo`).
  - Moved `retention` (`artifacts`, `archive`) from project `weft/weft.zon` into daemon `/etc/weft/weft.zon` (`DaemonInstall.Config`), and switched `weft env` Nix provisioning tasks to the `@weft` system workspace.
  - Added dot-separated workspace pattern matching (`Workspace.pattern_matches` with `_` single-segment wildcard, trailing `.` prefix match, and `@`-prefixed system workspace isolation).
  - Added `RwLock`-guarded live per-request permission checks on `Daemon` (so reloads take effect immediately on open connections) and atomic arena-swapped reload of `/etc/weft/weft.zon` and `/etc/weft/clients/`.
  - Added strict identifier and relative-path validation across daemon handlers (`task`, `artifact`, `cache`) and `spec.tune.io.mount` / `spec.keep` to prevent path traversal and mount escapes.
- **Source Artifact Prefix (`@`)**:
  - Changed source artifact references from `-<source>` to `@<source>` (`@src`, `@backend`, etc.) in `weft.zon` and `/in/@<source>` inside task sandboxes.
- **Daemon Client CLI, GitHub Action & Install**:
  - Replaced `weft daemon register` with `weft daemon client` subcommands: `add`, `update`, and `path` (mutating commands automatically signal `weft daemon reload`; clients and individual permissions can also be removed or toggled directly via `rm -r "$(weft daemon client path ...)"`, `rm`, or `touch`, followed by `weft daemon reload`).
  - Removed `weft remote register` (and the automatic registration step in `weft remote install`) in favor of `ssh root@<remote> weft daemon client add ...`.
  - Updated `action.yml` for v0.3.0 (`client.zon`, idempotent `weft daemon client add`/`update`, glob-safe `authorized-keys` parsing, `version: latest`, `@`-prefixed workspace support in `cache-keep`/`cache-home`) and silenced unnecessary systemd `stop`/`disable` error logs on fresh `weft daemon install`.
  - Improved CLI `--help` documentation in `src/main.zig` (full daemon/workspace permission docs, multiline command help, fixing non-`pub` `weft cache` docstrings) and reorganized `README.md` (dedicated deployment/barrier, pipeline script, `weft supervised`, and separated `weft remote`/`weft daemon` sections, plus ZOTON schemas).
- **Unified ZOTO/ZOTON Proxy Representation & `argz` Time Types**:
  - Replaced `zoton_serialize`/`zoton_deserialize_leaky`/`json_serialize` hooks on user types with a unified `Zoto` proxy type (`.Zoto`, `.zoto_from` and `.zoto_to`) handled consistently by `zoto.zig` and `zoton.zig` (including JSON), and added `zoto_no_hash` on `proto.Request` so per-request tag hashes work without outer enum hash mismatches.
  - Added reusable `argz.Duration` (`500ms`, `1h30m`, `-15m`, etc.) and `argz.Timestamp` (`earliest`, `now`, `-<duration>`, `@<unix>`, ISO-8601) in `src/util/argz.zig`, replacing `cmd_remote.MonitorFrom` and upgrading `weft task monitor -interval`.
- **Service Lifecycle (`.service` / `.serving`), Supervisor Socket & Task CLI**:
  - Added `.service` pipeline configuration (`ready: union(enum) { after: u32, within: u32 }`, `siblings: enum { start, ready } = .start`) and `Task.Status.serving` so long-running services unblock `weft do` and `weft task spawn` once ready unless `--follow` is passed.
  - Added a per-task Unix domain socket (`$WEFT_SUPERVISOR_SOCK` / `/run/weft/supervisor.sock`), `weft supervised ready`, and read-only bind-mounting of `/proc/self/exe` at `/usr/local/bin/weft` inside isolated tasks.
  - Consolidated `weft task` subcommands (`spawn`, `kill`, `logs`, `monitor`) into `src/client/cmd_task.zig` and added `-workspace <name>` support for interacting with remote-only deployments.
- **Nix Downloads & Transfer Reliability**:
  - Added semaphore-bounded parallel Nix downloads (`max_parallel_downloads = 6`) and automatic retries on transient NAR/HTTP failures (`max_nix_install_retries = 5`) in `src/nix/nix.zig`, and switched `src/wire/transfer.zig` to use the `.awake` clock.
- **World Age Binary Snapshots (`src/daemon/World.zig`, `src/util/UUIDv7.zig`)**:
  - Added per-startup binary snapshots ("world ages") under `/var/lib/weft/worlds/weft.<uuid>` (UUIDv7, guarded by `/var/lib/weft/worlds/.lock`) so upgrading or rebuilding `weft` never breaks in-flight supervisors or running tasks.
  - On startup, `weft daemon run` garbage-collects unreferenced world binaries (`World.gc`), snapshots its executable (hardlink with copy fallback), and `execve`s into the world binary; tasks record their world UUID in `world`, and `recover_active_tasks` respawns `restart = true` tasks using their recorded world.
- **Domain & Daemon Encapsulation**:
  - Replaced `Daemon` client-permission wrapper methods with direct `ClientManager.lock` / `release` calls across handlers and `StatsServer`.
  - Consolidated active-task iteration and symlink lifecycle in `Task` (`Task.iterate`, `create_active_link`, `delete_active_link`), added `Workspace.exists`, `domain.createDirAtomic` for atomic directory staging/replacement in artifact and cache pushes, and a `reply` helper in `src/daemon/handler.zig`.

## v0.2.0

- **Host Binary Isolation (`isolate.bin` & `tune.io.isolate_host_bin`)** (#29, #20):
  - Added `isolate.bin` (`bool`, default `true`) to daemon isolation profiles in `/etc/weft/weft.zon` and `tune.io.isolate_host_bin` (`bool`, default `false`) to pipeline configuration in `weft/weft.zon`.
  - When either is enabled, the supervisor skips bind-mounting `/var/lib/weft/bin`, host library directories (`/lib`, `/lib64`, `/usr/lib`, `/usr/lib64`), and `/etc/ld.so.cache` into the task sandbox.
- **Task Monitoring, Raw Streams & Streaming ZOTO/JSON** (#28, #22, #23):
  - Added `weft task monitor {[remote.]pipeline} [deployment] [-workspace <name>] [-samples <n>] [-interval <ms>] [--raw]` to monitor a single task's CPU, memory, and status with live terminal graphs or raw `zoto` output.
  - Added `--raw`, `-samples <n>`, and `-from <timestamp>` (`earliest`, `now`, `-<N><s|m|h|d>`, or `YYYY-MM-DDTHH:MM:SS`) to `weft remote monitor`, backed by a reusable graph widget (`src/util/wgraph.zig`).
  - Updated `weft zoto decode` and `weft zoto encode` to stream multiple consecutive `zoto` objects, and added `--json` to `weft zoto decode` for newline-delimited JSON (NDJSON) output (e.g. `weft task monitor site_build --raw | weft zoto decode --json`).
- **Source Glob Patterns** (#27):
  - `.sources` entries now accept multiline strings where the first line is the base directory and subsequent lines are include/exclude glob patterns (`!`-prefixed to exclude, `/` or `./`-prefixed to anchor to the root).
- **Native Linux Task Supervisor & Three-Stage Isolation** (#25, #16):
  - Replaced `systemd-run` task execution with native Linux namespaces (`CLONE_NEWNS`, `NEWUTS`, `NEWIPC`, `NEWPID`, `NEWNET`, `NEWCGROUP`) and cgroups v2 (`CGroup2.zig`), with `kvm`, `lxc`, and `vz` isolation profiles and `atomic`/`tiny`/`small`/`large` scale profiles.
  - Refactored task supervision into a three-stage `supervise` → `init` → `spawn` process hierarchy (`weft supervisor supervise`, `init`, `spawn`) so `init` stays outside the task cgroup, reaps descendants as PID 1, and passes an inherited `cgroup.procs` fd to `spawn` before privilege drop and `execve`.
  - Added `systemd`, `runit`, `openrc`, and detached (`none`) init system support in `weft daemon install`, loopback (`lo`) bring-up for `tune.net.private`, custom `.tune.io.mount` mounts, and automatic deployment retention (`retention.archive`, `retention.artifacts`).
- **Scoped Builtin Logger** (#24):
  - Replaced `std.log` with a custom scoped logger (`src/domain/log.zig`) supporting expanded log levels across client, daemon, supervisor, and runner subsystems; interactive TTY `View` automatically caps runtime logging at `.info`.
- **Workspace Initialization, Execution Barriers & Local Environment Shell**:
  - Added `weft init` to scaffold `weft/weft.zon`, `weft/.gitignore`, `weft/do/`, and `weft/cache/`.
  - Added standalone `-` execution barrier in `weft do` to chain sequential stages while running targets within a stage concurrently.
  - Added `weft env [mode:]name[,name...] [-- cmds...]` to resolve packages and variables across comma-separated pipelines or environments, install missing Nix packages through the local daemon, and run commands or `$SHELL` in the current working directory.
  - Added `--` end-of-options passthrough in CLI argument parsing (`argz.zig`).
- **Nix & Package Provisioning (`src/nix/`)**:
  - Added `weft nix search <query>` to search packages via the Devbox API.
  - Added `weft nix query <name>` to inspect available versions, platforms, and output store paths.
  - Added `weft nix info <pkg>` to fetch `.narinfo` metadata from `cache.nixos.org` and display it as YAML.
  - Custom streaming NAR unpacker (`NarUnpacker.zig`) supporting zstd/xz decompression directly into `/var/lib/weft/nix/store/` with atomic locking and resumable downloads with retries.
- **ZOTON & `weft zoto` CLI**:
  - Replaced `weft decode` with `weft zoto` (`decode`, `encode`, `edit`, including `weft zoto edit -` for stdin-to-stdout interactive editing via a temporary `.zon` file and `/dev/tty`).
  - Introduced standalone `src/util/zoton.zig` (re-exported as `zoto.n`) built on `std.zig.Ast`/`Zoir`, adding support for closed `error_set`, `error_union`, `zoton.Map(V)`, `zoton.NamedMap(key, V)`, `__`-prefixed hidden fields, custom `zoton_serialize`/`zoton_deserialize_leaky` hooks, and `line:col` error logging.
- **Configuration Schema Migration to ZOTON**:
  - Migrated `weft/weft.zon`, `client.zon`, `/etc/weft/weft.zon`, and `deployment.zon` from `std.zon` to `zoton`.
  - Converted `.pipelines`, `.environments`, and `.remotes` (with named `address`/`groups` fields) to `zoton.NamedMap`, and `.sources`, `.keep`, `.vars`, and client `.remotes` to `zoton.Map`.
  - Changed the default `.sources` entry to `.src = "."` (referenced as `"-src"`).
  - Serialized `Deployment.Id` as an 8-character Crockford Base32 string in ZOTON, narrowed `Deployment.Failed.status` to a closed error union, and renamed `DaemonInstall.Isolate._pad` to `__pad` so it is omitted from config output.
- **ZOTO & Wire Protocol Improvements**:
  - Fixed closed `error_set` serialization in `zoto.zig` to encode/decode by error name rather than build-local error IDs, fixed full-width enum tag hashing, fixed `serializeAlloc` slice ownership, and added scoped `.zoto` deserialization error logging.
  - Replaced global protocol hash check with per-request type-hash verification and upgraded `Task.Status.failed` to carry `TaskError!u16`.
  - Unified artifact push/pull into the wire transfer layer (`src/wire/transfer.zig`) with `zstd` compression negotiation.
- **Artifact, Cache & Task CLI Operations**:
  - Added `weft artifact push`, `pull`, `register`, and `path`.
  - Added `weft cache` (`push`, `pull`, `path`) to manage shared workspace caches across remotes.
  - Added `weft task spawn`, `weft task kill`, `weft task logs`, and `weft task monitor`.
- **Client, Transports & Site**:
  - Added stdio proxy remotes (`!<script> [args...]`) and dynamic address-provider remotes (`~<script> [args...]`).
  - Deduped runner polling and deployment step rendering into a unified `View.zig` / `DeploymentView.zig`, and improved error propagation on resumed deployments and config loading.
  - Added multi-architecture Linux releases (`x86_64` and `aarch64`) with SHA-256 `checksums.txt`, expanded GitHub Action (`ken-morel/weft`), and static SvelteKit landing page with GitHub Pages workflow (#14).

## v0.1.1-dev

- `weft artifact push/pull`: pull/push artifacts from local project to a remote.
- `weft task spawn`: Manually spawn a task, without artifact resolution.
- `weft artifact register`: Simply register the artifact in the deployment config.
- `weft artifact path`: Prints the expected path for an artifact.
- `weft monitor` moved to `weft remote monitor`.

## v0.1.0

- Weft daemon, running pipelines on remotes using systemd.
- Weft client, in the same binary and querying the remote.
- Initial weft.zon schema version, firuging remotes, pipelines, environments, sources.
- Wire protocol usinz zoto, Ed2519 for ssh-like authentication and XChaCha20Poly1305.
- Remote installations via `weft remote`.
- Lightweight nix client for provisioning environments. And better isolating the running pipelines from
  the rest of the system with isolated bin and environment.
- AI-Generated tui monitors and monitoring of remotes.
- Github actions integration, also generated.
